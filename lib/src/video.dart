import 'dart:async';
import 'dart:collection';
import 'dart:io';

import 'package:flutter/widgets.dart';
import 'package:video_player/video_player.dart';

import 'filter.dart';
import 'video_feed.dart';
import 'video_frames.dart';

/// Where a [ModestVideoController] is.
enum ModestVideoPhase {
  /// Nothing fetched yet: the cover is shown with a play affordance.
  idle,

  /// Opening the stream and learning whether the first picture may show. The
  /// cover stays.
  loading,

  /// The video can play. Parts of it may be blurred
  /// ([ModestVideoController.obscured]).
  ready,

  /// The video could not be opened. [ModestVideoController.play] tries again.
  failed,
}

/// Who said that the first picture may show (or must be blurred).
enum ModestVideoCheckedBy {
  /// A frame taken and checked on the phone.
  device,

  /// A frame checked on the phone in an earlier visit.
  cache,

  /// Its first frames were checked before play ([ModestVideoController.prepare]
  /// with `download`).
  ahead,
}

/// How long one start took, from [ModestVideoController.play] until the
/// picture moved. The parts overlap: opening and checking run together.
@immutable
class ModestVideoStart {
  const ModestVideoStart({
    required this.total,
    required this.opened,
    required this.checked,
    required this.by,
    this.frame,
  });

  /// From play until the picture moved (to about 0.1 s: the player reports
  /// its position that often).
  final Duration total;

  /// Until the player had opened the stream.
  final Duration opened;

  /// Until it was known whether the first picture may show.
  final Duration checked;

  /// Until the phone had taken its frame; null when it took none.
  final Duration? frame;
  final ModestVideoCheckedBy by;
}

/// How checking a video went so far ([ModestVideoController.checks]).
@immutable
class ModestVideoChecks {
  const ModestVideoChecks({required this.frames, required this.flagged, required this.late});

  /// Frames checked, and how many of them are sensitive.
  final int frames, flagged;

  /// How long the picture played on the verdict of an older frame, because
  /// the phone was too slow to check in time.
  final Duration late;
}

/// Why a start did not happen.
enum ModestVideoFailReason {
  /// The player could not open the video.
  open,

  /// The stream opened, but no frame could be taken to check.
  check,

  /// Paused, stopped or disposed before the picture moved.
  left,
}

/// A start that did not happen.
@immutable
class ModestVideoFailure {
  const ModestVideoFailure({required this.reason, required this.waited, required this.opened, this.error});
  final ModestVideoFailReason reason;

  /// From [ModestVideoController.play] until now.
  final Duration waited;

  /// The player had opened the stream by then.
  final bool opened;
  final Object? error;
}

/// The player a [ModestVideoController] drives. The default wraps
/// `video_player`; tests pass a fake.
///
/// [setLooping], [setVolume], [play] and [pause] may be called before
/// [initialize] is done, and count from then on: so no time is lost between
/// ready and playing.
abstract class ModestVideoPlayer implements Listenable {
  Future<void> initialize();
  Duration get duration;
  Duration get position;
  bool get isPlaying;
  bool get isBuffering;

  /// Width / height of the picture (1 when unknown).
  double get aspectRatio;
  Future<void> play();
  Future<void> pause();
  Future<void> seekTo(Duration position);
  Future<void> setVolume(double volume);
  Future<void> setLooping(bool looping);

  /// The picture. Several widgets may show it (inline and full screen), but
  /// only one at a time.
  Widget buildView(BuildContext context);
  Future<void> dispose();
}

/// Opens a player on [url] (streamed, with [headers]).
typedef ModestVideoPlayerFactory = ModestVideoPlayer Function(String url, Map<String, String> headers);

/// A browser-like User-Agent: some video CDNs refuse requests without one.
const modestVideoUserAgent =
    'Mozilla/5.0 (Linux; Android 13; Mobile) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/124.0 Mobile Safari/537.36';

/// `video_player`, streaming [url] (a local path or `file://` URL plays the
/// file).
class VideoPlayerModestPlayer implements ModestVideoPlayer {
  VideoPlayerModestPlayer(String url, Map<String, String> headers)
      : _c = url.startsWith('/') || url.startsWith('file://')
            ? VideoPlayerController.file(File(url.startsWith('file://') ? Uri.parse(url).toFilePath() : url))
            : VideoPlayerController.networkUrl(Uri.parse(url), httpHeaders: headers);
  final VideoPlayerController _c;

  @override
  void addListener(VoidCallback listener) => _c.addListener(listener);
  @override
  void removeListener(VoidCallback listener) => _c.removeListener(listener);
  @override
  Future<void> initialize() => _c.initialize();
  @override
  Duration get duration => _c.value.duration;
  @override
  Duration get position => _c.value.position;
  @override
  bool get isPlaying => _c.value.isPlaying;
  @override
  bool get isBuffering => _c.value.isBuffering;
  @override
  double get aspectRatio => _c.value.isInitialized ? _c.value.aspectRatio : 1;
  @override
  Future<void> play() => _c.play();
  @override
  Future<void> pause() => _c.pause();
  @override
  Future<void> seekTo(Duration position) => _c.seekTo(position);
  @override
  Future<void> setVolume(double volume) => _c.setVolume(volume);
  @override
  Future<void> setLooping(bool looping) => _c.setLooping(looping);
  @override
  Widget buildView(BuildContext context) => VideoPlayer(_c);
  @override
  Future<void> dispose() => _c.dispose();
}

/// One video's state: which parts of it to blur, and the player. Owned by the
/// caller (create it in `initState`, dispose it in `dispose`) so the same
/// playback can be shown inline and full screen, and paused from outside
/// (for example when a gallery page scrolls away).
///
/// Everything is checked on the phone with [filter]. [play] opens the video
/// and checks its first frame; the picture moves as soon as that is done. The
/// rest is checked while it plays, about 4 frames a second and up to
/// [checkAhead] ahead of the picture.
///
/// Only the sensitive parts are blurred ([obscured]): playback and sound go
/// on, and the picture comes back after them. After a jump to a place that is
/// not checked yet, the picture is blurred until its frame is.
class ModestVideoController extends ChangeNotifier {
  ModestVideoController({
    required this.url,
    Map<String, String>? httpHeaders,
    ModestyFilter? filter,
    bool muted = true,
    this.looping = false,
    this.shareDownload = false,
    this.openTimeout = const Duration(seconds: 30),
    this.onResult,
    this.onStart,
    this.onFailure,
    ModestFrameReaderFactory? frameReader,
    ModestVideoPlayerFactory? playerFactory,
  })  : httpHeaders = {
          if (!(httpHeaders?.keys.any((k) => k.toLowerCase() == 'user-agent') ?? false))
            'User-Agent': modestVideoUserAgent,
          ...?httpHeaders,
        },
        _filter = filter,
        _muted = muted,
        _newReader = frameReader ?? PlatformFrameReader.new,
        _newPlayer = playerFactory ?? VideoPlayerModestPlayer.new;

  final String url;

  /// Sent with every request. A browser-like User-Agent is added when none
  /// is given.
  final Map<String, String> httpHeaders;

  /// Plays again from the start at the end. When false (the default) the
  /// video returns to its cover at the end ([started] turns false).
  final bool looping;

  /// Downloads the video once, for the player and for the check, and hands it
  /// to both at `http://127.0.0.1`. When false each of them downloads it. On
  /// Android the app must allow cleartext traffic to 127.0.0.1 (README).
  final bool shareDownload;

  /// An opening or a first check that takes longer counts as failed.
  final Duration openTimeout;

  /// Called with the first frame's verdict, and with that of the first
  /// sensitive frame after it.
  final ValueChanged<ModestyResult>? onResult;

  /// The picture moves for the first time (again after a failure).
  final ValueChanged<ModestVideoStart>? onStart;

  /// A start ended before the picture moved.
  final ValueChanged<ModestVideoFailure>? onFailure;

  /// How far ahead of the picture frames are checked.
  static const checkAhead = Duration(seconds: 10);

  /// A blurred part starts this much early: the player reports its position
  /// only about ten times a second.
  static const _lead = Duration(milliseconds: 250);

  /// Between two sensitive frames this close, the picture does not come back.
  static const _join = Duration(milliseconds: 1250);

  /// A verdict from before a jump still counts for this long after its frame.
  static const _hold = Duration(milliseconds: 1100);

  final ModestyFilter? _filter;
  final ModestFrameReaderFactory _newReader;
  final ModestVideoPlayerFactory _newPlayer;

  ModestyFilter get filter => _filter ?? ModestyFilter.shared;

  ModestVideoPhase _phase = ModestVideoPhase.idle;
  ModestVideoPhase get phase => _phase;

  ModestyResult? _result;

  /// The first sensitive frame's result, else the first frame's.
  ModestyResult? get result => _result;

  Object? _error;

  /// Why the video could not be opened ([ModestVideoPhase.failed]).
  Object? get error => _error;

  ModestVideoPlayer? _player;

  /// The player, while [phase] is [ModestVideoPhase.ready].
  ModestVideoPlayer? get player => _player;

  bool _muted;
  bool get muted => _muted;

  bool _started = false;

  /// Playing or paused part-way: the picture (blurred or not) shows instead
  /// of the cover. False before the first play, after [stop] and after the
  /// end.
  bool get started => _started && _player != null;
  bool get playing => _player?.isPlaying ?? false;
  bool get buffering => _player?.isBuffering ?? false;
  Duration get position => _player?.position ?? Duration.zero;
  Duration get duration => _player?.duration ?? Duration.zero;
  double get aspectRatio => _player?.aspectRatio ?? 1;

  /// The checked frames: sensitive or not, by their time.
  final _seen = SplayTreeMap<Duration, bool>();

  /// Checked without a gap from here on (since the last jump).
  Duration _from = Duration.zero;
  Duration? _seeking;
  Duration _late = Duration.zero;

  ModestVideoChecks get checks =>
      ModestVideoChecks(frames: _seen.length, flagged: _seen.values.where((v) => v).length, late: _late);

  /// The picture at the current position is blurred. With the filter's debug
  /// reveal on, [ModestVideo] shows it marked instead.
  bool get obscured => _hides(position) || (_seeking != null && _hides(_seeking!));

  Duration? _before(Duration p) => _seen.containsKey(p) ? p : _seen.lastKeyBefore(p);

  /// The frame whose verdict counts at [p]; null when that place is not
  /// checked yet.
  Duration? _frameFor(Duration p) {
    final at = _before(p);
    return at != null && (at >= _from || p - at <= _hold) ? at : null;
  }

  bool _hides(Duration p) {
    final at = _frameFor(p);
    if (at == null || _seen[at]!) return true;
    Duration? next = _seen.firstKeyAfter(p);
    while (next != null && !_seen[next]! && next - p <= _join) {
      next = _seen.firstKeyAfter(next);
    }
    if (next == null || !_seen[next]!) return false;
    if (next - p <= _lead) return true;
    Duration? last = at;
    while (last != null && !_seen[last]! && next - last <= _join) {
      last = _seen.lastKeyBefore(last);
    }
    return last != null && _seen[last]! && next - last <= _join;
  }

  /// The player while it opens.
  ModestVideoPlayer? _opening;

  /// The check of the first frame, from [prepare] or from play.
  Future<void>? _first;

  bool _disposed = false;
  final _gone = Completer<void>();
  Future<void>? _loading;
  VideoFeed? _feed;
  ModestFrameReader? _reader;
  String _source = '';
  Map<String, String> _sourceHeaders = const {};
  bool _checking = false;
  Completer<void> _poke = Completer<void>();

  /// Somebody still wants it to play: a pause while it opens keeps it from
  /// starting.
  bool _wanted = false;

  // The start being measured, from play until the picture moves.
  Stopwatch? _wait;
  Duration? _openedAt, _frameAt, _checkedAt;
  ModestVideoCheckedBy _by = ModestVideoCheckedBy.device;

  Duration get _now => _wait?.elapsed ?? Duration.zero;

  /// The cache key of the first frame. The verdicts of the others are kept
  /// only while this controller lives.
  String get frameKey => '$url#frame=first';

  /// How much [prepare] downloads: the first second of most product videos.
  static const aheadBytes = 384 << 10;

  /// Call it when the page with the video opens. It tells the video's server
  /// that it may be played soon (a HEAD request), so that it can get ready,
  /// and keeps the connection for [shareDownload].
  ///
  /// With [download] (and [shareDownload]) it also downloads the start of the
  /// video ([aheadBytes]) and checks its first second, once the server has
  /// answered 200: play then waits for almost nothing. This costs the person
  /// data for a video they may not play.
  Future<void> prepare({bool download = false}) async {
    unawaited(PlatformFrameReader.warmUp());
    for (var i = 0;; i++) {
      final ready = await VideoFeed.prepare(Uri.parse(url), httpHeaders);
      if (_disposed || _phase != ModestVideoPhase.idle || !download || !shareDownload) return;
      if (ready) break;
      if (i == 2) return;
      await Future.any([_gone.future, Future<void>.delayed(const Duration(milliseconds: 1500))]);
      if (_disposed || _phase != ModestVideoPhase.idle) return;
    }
    final feed = _feed = VideoFeed(Uri.parse(url), httpHeaders, limit: aheadBytes);
    try {
      _source = await feed.start();
      _sourceHeaders = const {};
      await (_first ??= _checkFirst());
      for (var at = PlatformFrameReader.decoderStep;
          at <= const Duration(seconds: 1) && _phase == ModestVideoPhase.idle && !_disposed;
          at += PlatformFrameReader.decoderStep) {
        if (!await _checkFrame(at)) break;
      }
      // The decoder is free until play.
      if (_phase == ModestVideoPhase.idle) await _closeReader();
    } catch (_) {
      // Play does it again.
      if (_phase == ModestVideoPhase.idle && !_disposed) {
        _first = null;
        await _closeSource();
      }
    }
  }

  /// Plays: the first call opens and checks the video, later calls resume
  /// (from the start after the end or [stop]).
  Future<void> play() async {
    _wanted = true;
    switch (_phase) {
      case ModestVideoPhase.ready:
        _started = true;
        _notify();
        await _player?.play();
      case ModestVideoPhase.loading:
        _wait ??= Stopwatch()..start();
        await _loading;
      case ModestVideoPhase.idle:
      case ModestVideoPhase.failed:
        await (_loading = _load());
    }
  }

  Future<void> pause() async {
    _leave();
    await (_player ?? _opening)?.pause();
  }

  Future<void> togglePlay() => playing ? pause() : play();

  /// Pauses and goes back to the cover; the next [play] starts from the
  /// beginning.
  Future<void> stop() async {
    _leave();
    await _opening?.pause();
    final p = _player;
    _started = false;
    _notify();
    if (p == null) return;
    await p.pause();
    await p.seekTo(Duration.zero);
  }

  Future<void> setMuted(bool muted) async {
    _muted = muted;
    _notify();
    await (_player ?? _opening)?.setVolume(muted ? 0 : 1);
  }

  Future<void> toggleMute() => setMuted(!_muted);

  Future<void> seekTo(Duration position) async {
    // Blurred from the moment of the jump, not from the player's next report.
    _seeking = position;
    _from = position;
    _wake();
    _notify();
    try {
      await _player?.seekTo(position);
    } finally {
      if (_seeking == position) _seeking = null;
      _wake();
      _notify();
    }
  }

  void _leave() {
    _wanted = false;
    _fail(ModestVideoFailReason.left);
  }

  /// Ends the measured start, if one is on, without a picture.
  void _fail(ModestVideoFailReason reason, [Object? error]) {
    final w = _wait;
    if (w == null) return;
    _wait = null;
    onFailure?.call(ModestVideoFailure(reason: reason, waited: w.elapsed, opened: _openedAt != null, error: error));
  }

  Future<void> _load() async {
    _error = null;
    _wait = Stopwatch()..start();
    _set(ModestVideoPhase.loading);
    ModestVideoPlayer? player;
    try {
      player = await _open(shared: shareDownload);
    } catch (e) {
      if (_disposed) return;
      _error = e;
      _fail(_openedAt == null ? ModestVideoFailReason.open : ModestVideoFailReason.check, e);
      _set(ModestVideoPhase.failed);
      return;
    }
    if (_disposed) {
      await player.dispose();
      return;
    }
    _player = player..addListener(_onPlayer);
    _wasPlaying = player.isPlaying;
    _opening = null;
    _started = _wanted;
    _set(ModestVideoPhase.ready);
    if (!_told) _tell(_result!);
    unawaited(_checkOn());
    if (_wanted && !player.isPlaying) await player.play();
  }

  /// Opens the stream and checks the first frame, both at the same time.
  Future<ModestVideoPlayer> _open({required bool shared}) async {
    _openedAt = _frameAt = _checkedAt = null;
    if (_seen.isNotEmpty) {
      _checkedAt = Duration.zero;
      _by = ModestVideoCheckedBy.ahead;
    }
    var feed = _feed;
    ModestVideoPlayer? player;
    try {
      if (shared) {
        feed ??= _feed = VideoFeed(Uri.parse(url), httpHeaders);
        feed.open();
        _source = await feed.start();
        _sourceHeaders = const {};
      } else {
        _source = url;
        _sourceHeaders = httpHeaders;
      }
      if (_disposed) throw StateError('disposed');
      final p = player = _opening = _newPlayer(_source, _sourceHeaders);
      unawaited(p.setLooping(looping));
      unawaited(p.setVolume(_muted ? 0 : 1));
      await Future.wait([
        p.initialize().then((_) => _openedAt = _now),
        // Play is asked for as soon as the picture may show, ready or not.
        (_first ??= _checkFirst()).then((_) {
          if (_wanted && !_disposed && identical(_opening, p)) unawaited(p.play());
        }),
      ], eagerError: true)
          .timeout(openTimeout);
      return p;
    } catch (e) {
      final arrived = feed?.arrived ?? false;
      _opening = _first = null;
      await player?.dispose();
      await _closeSource();
      // The video arrives, but not from this phone's own address (a proxy, or
      // cleartext traffic is not allowed): without it then.
      if (arrived && !_disposed && e is! TimeoutException && _frameAt == null) return _open(shared: false);
      rethrow;
    }
  }

  Future<void> _closeSource() async {
    final f = _feed;
    _feed = null;
    await _closeReader();
    await f?.close();
  }

  Future<void> _closeReader() async {
    final r = _reader;
    _reader = null;
    await r?.close();
  }

  Future<ModestVideoFrame?> _frame(Duration at) => (_reader ??= _newReader(_source, _sourceHeaders)).next(at);

  /// Throws when no frame can be taken (slow or broken network): that is not
  /// a verdict. A frame that is taken but cannot be decoded gets the filter's
  /// failure policy.
  Future<void> _checkFirst() async {
    var r = filter.peek(frameKey);
    _by = r == null ? ModestVideoCheckedBy.device : ModestVideoCheckedBy.cache;
    if (r == null) {
      final frame = await _frame(Duration.zero);
      if (frame == null) throw StateError('no frame');
      if (_disposed) return;
      _frameAt = _now;
      r = await filter.check(frameKey, bytes: frame.bytes, cancel: _gone.future);
      if (r == null || _disposed) return;
    }
    _checkedAt = _now;
    _saw(Duration.zero, r);
  }

  /// Checks the frames ahead of the picture until the controller is gone.
  Future<void> _checkOn() async {
    if (_checking) return;
    _checking = true;
    final watch = Stopwatch();
    var failed = 0;
    Duration? end;
    while (!_disposed) {
      final step = _reader?.step ?? PlatformFrameReader.decoderStep;
      final at = _nextAt(step, watch.elapsed);
      if (at >= (end ?? duration)) {
        // All of it is checked: the decoder is free for others.
        await _closeReader();
        if (_disposed) break;
        await _poke.future;
        continue;
      }
      if (at > (_seeking ?? position) + checkAhead) {
        await _poke.future;
        continue;
      }
      watch
        ..reset()
        ..start();
      try {
        if (!await _checkFrame(at)) end = at;
        failed = 0;
      } catch (_) {
        // The network, probably: the player waits for it too.
        if (_disposed) break;
        failed++;
        await Future.any([_gone.future, Future<void>.delayed(Duration(milliseconds: 300 * failed.clamp(1, 10)))]);
      }
      watch.stop();
    }
    _checking = false;
    await _closeReader();
  }

  /// Checks one frame; false when the video ends before it.
  Future<bool> _checkFrame(Duration at) async {
    final frame = await _frame(at);
    if (frame == null) return false;
    if (_disposed) return true;
    final r =
        await filter.check('$url#frame=${at.inMilliseconds}', bytes: frame.bytes, cancel: _gone.future, remember: false);
    if (r != null && !_disposed) _saw(at, r);
    return true;
  }

  /// The next frame to check: the first one after the picture that is not
  /// checked. When the phone is too slow, one that it can still check in time
  /// ([took]: how long the last one took).
  Duration _nextAt(Duration step, Duration took) {
    final p = _seeking ?? position;
    Duration grid(Duration d) => step * (d.inMicroseconds ~/ step.inMicroseconds);
    var at = grid(p);
    final has = _frameFor(p);
    if (has != null && p - has >= step) at = grid(p + took) + step;
    while (_seen.containsKey(at)) {
      at += step;
    }
    return at;
  }

  void _wake() {
    final p = _poke;
    _poke = Completer<void>();
    p.complete();
  }

  void _saw(Duration at, ModestyResult r) {
    final first = _result == null;
    // A frame at the grid before a jump's place stands for that place.
    if (at < _from && _from - at < const Duration(seconds: 1)) _from = at;
    _seen[at] = r.obscured;
    if (first || (r.obscured && !_result!.obscured)) {
      _result = r;
      // What [prepare] found is told when it is played.
      if (_phase != ModestVideoPhase.idle) _tell(r);
    }
    _notify();
  }

  bool _told = false;
  void _tell(ModestyResult r) {
    _told = true;
    onResult?.call(r);
  }

  /// The player was playing at its last change: the end is the moment it
  /// stops near the end, not any later look at a stale position.
  bool _wasPlaying = false;
  Duration _lastPosition = Duration.zero;

  void _onPlayer() {
    final p = _player;
    if (p != null) {
      if (_wait != null && _started && p.isPlaying && p.position > Duration.zero) _moved();
      final stopped = _wasPlaying && !p.isPlaying;
      _wasPlaying = p.isPlaying;
      final d = p.duration, moved = p.position - _lastPosition;
      if (moved < Duration.zero) _from = p.position;
      final frame = _frameFor(p.position);
      if (p.isPlaying &&
          frame != null &&
          moved > Duration.zero &&
          moved < const Duration(seconds: 1) &&
          p.position - frame > (_reader?.step ?? Duration.zero) + _lead &&
          _reader != null) {
        _late += moved;
      }
      if (moved != Duration.zero) _wake();
      _lastPosition = p.position;
      if (stopped && !looping && _started && d > Duration.zero && p.position >= d - const Duration(milliseconds: 250)) {
        // The end: back to the cover, ready to play from the start.
        _started = false;
        unawaited(p.seekTo(Duration.zero));
      }
    }
    _notify();
  }

  void _moved() {
    final total = _now;
    _wait = null;
    onStart?.call(ModestVideoStart(
      total: total,
      opened: _openedAt ?? total,
      checked: _checkedAt ?? total,
      frame: _frameAt,
      by: _by,
    ));
  }

  void _set(ModestVideoPhase p) {
    _phase = p;
    _notify();
  }

  void _notify() {
    if (!_disposed) notifyListeners();
  }

  @override
  void dispose() {
    _leave();
    _disposed = true;
    _gone.complete();
    _wake();
    final p = _player;
    _player = null;
    p?.removeListener(_onPlayer);
    unawaited(p?.dispose());
    unawaited(_closeSource());
    super.dispose();
  }
}
