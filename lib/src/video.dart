import 'dart:async';

import 'package:flutter/foundation.dart';

import 'area.dart';
import 'filter.dart';
import 'video_feed.dart';
import 'video_player.dart';

/// Where a [ModestVideoController] is.
enum ModestVideoPhase {
  /// Not played yet: the cover is shown with a play affordance.
  idle,

  /// Opening the video and checking its first picture. The cover stays.
  loading,

  /// The video can play. Parts of it may be blurred
  /// ([ModestVideoController.obscured]).
  ready,

  /// The video could not be opened, or broke. [ModestVideoController.play]
  /// tries again.
  failed,
}

/// How long one start took, from [ModestVideoController.play] until the
/// picture moved.
@immutable
class ModestVideoStart {
  const ModestVideoStart({
    required this.total,
    required this.opened,
    required this.checked,
    required this.prepared,
    this.frame,
  });

  /// From play until the picture moved (to about 0.1 s: the player reports
  /// its position that often).
  final Duration total;

  /// Until the player had opened the stream.
  final Duration opened;

  /// Until the first picture was there to check; null when that was before
  /// play.
  final Duration? frame;

  /// Until it was known whether the first picture may show.
  final Duration checked;

  /// [ModestVideoController.prepare] had the first picture ready before play.
  final bool prepared;
}

/// How checking a video went so far ([ModestVideoController.checks]).
@immutable
class ModestVideoChecks {
  const ModestVideoChecks({required this.frames, required this.flagged, required this.late, this.partly = 0});

  /// Frames checked, and how many of them are sensitive.
  final int frames, flagged;

  /// The sensitive ones that showed with only their revealing parts blurred.
  final int partly;

  /// How long the picture stood still for the model: the part of every check
  /// (after the first one) that took longer than [ModestVideoController.quick].
  final Duration late;
}

/// Why a start did not happen.
enum ModestVideoFailReason {
  /// The player could not open the video.
  open,

  /// The video opened, but no picture of it could be checked.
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

/// Asked about each newly checked frame of a video, to keep some of them (for
/// example to improve the model). Answer with a function to get this frame as a
/// JPEG, or null for no copy.
typedef ModestVideoSampler = ValueChanged<Uint8List>? Function(Duration at, ModestyResult result);

/// One video's state: which parts of it to blur, and the player. Owned by the
/// caller (create it in `initState`, dispose it in `dispose`) so the same
/// playback can be shown inline and full screen, and paused from outside
/// (for example when a gallery page scrolls away).
///
/// Every picture is approved before it shows: eight times in a second of video
/// (four on a phone where a check takes long) the player holds one frame back,
/// and [filter] checks it on the phone. The picture moves as soon as the first
/// one is checked.
///
/// In a sensitive picture only the revealing parts are blurred ([partly]), by
/// the player itself, so the blur never comes later than the picture. When
/// nobody knows which parts, or with [parts] off, the cover hides the picture
/// until it is safe again ([obscured]). Playback and sound go on.
/// On a phone that is slow to check, the last approved picture stands still
/// for that moment.
class ModestVideoController extends ChangeNotifier {
  ModestVideoController({
    required this.url,
    Map<String, String>? httpHeaders,
    ModestyFilter? filter,
    bool muted = true,
    this.looping = false,
    this.shareDownload = false,
    this.parts = true,
    this.openTimeout = const Duration(seconds: 30),
    this.onResult,
    this.onStart,
    this.onFailure,
    this.sampler,
    ModestVideoPlayerFactory? playerFactory,
  })  : httpHeaders = {
          if (!(httpHeaders?.keys.any((k) => k.toLowerCase() == 'user-agent') ?? false))
            'User-Agent': modestVideoUserAgent,
          ...?httpHeaders,
        },
        _filter = filter,
        _muted = muted,
        _newPlayer = playerFactory;

  final String url;

  /// Sent with every request. A browser-like User-Agent is added when none
  /// is given.
  final Map<String, String> httpHeaders;

  /// Plays again from the start at the end. When false (the default) the
  /// video returns to its cover at the end ([started] turns false).
  final bool looping;

  /// The package downloads the video and hands it to the player at
  /// `http://127.0.0.1`: then a second play needs no second download, and
  /// [prepare] can download the start of it. When false the player downloads
  /// it. The app must allow cleartext traffic to 127.0.0.1 (README).
  final bool shareDownload;

  /// Blur only the revealing parts of a sensitive picture. When false, the
  /// whole picture is hidden.
  final bool parts;

  /// An opening or a first check that takes longer counts as failed.
  final Duration openTimeout;

  /// Called with the first frame's verdict, and with that of the first
  /// sensitive frame after it.
  final ValueChanged<ModestyResult>? onResult;

  /// The picture moves for the first time (again after a failure).
  final ValueChanged<ModestVideoStart>? onStart;

  /// A start ended before the picture moved.
  final ValueChanged<ModestVideoFailure>? onFailure;

  /// Chooses frames to copy. Only frames that the model scored are offered,
  /// and never the same place twice.
  final ModestVideoSampler? sampler;

  /// The player works a little ahead of the screen, so a check up to about
  /// this long is not seen.
  static const quick = Duration(milliseconds: 100);

  /// After a sensitive frame the blur stays this long: otherwise it would
  /// flash between two sensitive moments.
  static const _calm = Duration(milliseconds: 500);

  /// The parts found by the check before still count, when it was this short
  /// before: a person moves between two checks.
  static const _memory = Duration(milliseconds: 300);

  final ModestyFilter? _filter;
  final ModestVideoPlayerFactory? _newPlayer;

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
  ModestVideoPlayer? get player => _phase == ModestVideoPhase.ready ? _player : null;

  bool _muted;
  bool get muted => _muted;

  bool _started = false;

  /// Playing or paused part-way: the picture (blurred or not) shows instead
  /// of the cover. False before the first play, after [stop] and after the
  /// end.
  bool get started => _started && player != null;
  bool get playing => player?.isPlaying ?? false;
  bool get buffering => player?.isBuffering ?? false;
  Duration get position => player?.position ?? Duration.zero;
  Duration get duration => player?.duration ?? Duration.zero;
  double get aspectRatio => player?.aspectRatio ?? 1;

  bool _obscured = false;

  /// The whole picture is sensitive, or nobody knows which part: the cover
  /// hides it. With the filter's debug reveal on, [ModestVideo] shows it
  /// marked instead.
  bool get obscured => _obscured;

  /// What the player blurs now, and what the last check found by itself.
  ModestyArea? _blur, _found;

  /// The last sensitive frame; null when the blur is over.
  Duration? _flaggedAt;

  /// The picture shows with its revealing parts blurred.
  bool get partly => _blur != null;

  int _frames = 0, _flagged = 0, _partly = 0, _jumps = 0;
  Duration _late = Duration.zero;
  ModestVideoChecks get checks => ModestVideoChecks(frames: _frames, flagged: _flagged, late: _late, partly: _partly);

  /// Verdicts by place, for a part that plays again.
  final _seen = <Duration, ModestyResult>{};

  bool _disposed = false;
  final _gone = Completer<void>();
  VideoFeed? _feed;

  /// The video opens (for play, or in [prepare]); done when its first picture
  /// is there.
  Future<void>? _opening;
  Completer<void>? _first;

  /// Somebody still wants it to play: a pause while it opens keeps it from
  /// starting.
  bool _wanted = false;

  // The start being measured, from play until the picture moves.
  Stopwatch? _wait;
  Future<void>? _loading;
  Duration? _openedAt, _frameAt, _checkedAt;
  bool _prepared = false;

  Duration get _now => _wait?.elapsed ?? Duration.zero;

  /// How much [prepare] downloads: the first second of most product videos.
  static const aheadBytes = 384 << 10;

  /// The one video that [prepare] keeps open: each holds one of the phone's
  /// few decoders.
  static ModestVideoController? _ahead;

  /// Call it when the page with the video opens. It tells the video's server
  /// that it may be played soon (a HEAD request), so that it can get ready,
  /// and keeps the connection for [shareDownload].
  ///
  /// With [download] (and [shareDownload]) it also downloads the start of the
  /// video ([aheadBytes]) once the server has answered 200, and opens the
  /// player on it: play then waits for almost nothing. This costs the person
  /// data for a video they may not play. Only the video prepared last stays
  /// open.
  Future<void> prepare({bool download = false}) async {
    if (_newPlayer == null) PlatformModestPlayer.warmUp();
    for (var i = 0;; i++) {
      final there = await VideoFeed.prepare(Uri.parse(url), httpHeaders);
      if (_disposed || _phase != ModestVideoPhase.idle || !download || !shareDownload) return;
      if (there) break;
      if (i == 2) return;
      await Future.any([_gone.future, Future<void>.delayed(const Duration(milliseconds: 1500))]);
      if (_disposed || _phase != ModestVideoPhase.idle) return;
    }
    final before = _ahead;
    _ahead = this;
    if (before != null && before != this) before._forget();
    try {
      await (_opening ??= _open(limit: aheadBytes));
    } catch (_) {
      // Play does it again, unless it is waiting for this one: then it tells.
      if (_phase == ModestVideoPhase.idle && !_disposed) await _close();
    }
  }

  /// Another video was prepared after this one.
  void _forget() {
    if (_phase == ModestVideoPhase.idle) unawaited(_close());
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
        unawaited(_player?.play());
        await _loading;
      case ModestVideoPhase.idle:
      case ModestVideoPhase.failed:
        await (_loading = _load());
    }
  }

  Future<void> pause() async {
    _leave();
    await _player?.pause();
  }

  Future<void> togglePlay() => playing ? pause() : play();

  /// Pauses and goes back to the cover; the next [play] starts from the
  /// beginning.
  Future<void> stop() async {
    _leave();
    final p = _player;
    _started = false;
    _notify();
    await p?.pause();
    if (_phase == ModestVideoPhase.ready) {
      _jumped();
      await p?.seekTo(Duration.zero);
    }
  }

  Future<void> setMuted(bool muted) async {
    _muted = muted;
    _notify();
    await _player?.setVolume(muted ? 0 : 1);
  }

  Future<void> toggleMute() => setMuted(!_muted);

  /// What shows now stays until the picture at [position] is checked.
  Future<void> seekTo(Duration position) async {
    _jumped();
    await player?.seekTo(position);
  }

  /// A verdict that is still on its way is about the old place, and one safe
  /// frame at the new one is enough.
  void _jumped() {
    _jumps++;
    _flaggedAt = null;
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
    // Opened in [prepare], but broken since: a server does not wait for ever.
    if (_player?.error != null) await _close();
    if (_disposed) return;
    _prepared = _first?.isCompleted ?? false;
    _feed?.open();
    unawaited(_player?.play());
    try {
      await (_opening ??= _open()).timeout(openTimeout);
    } catch (e) {
      if (!_disposed) await _broke(e);
      return;
    }
    if (_disposed) return;
    _started = _wanted;
    _set(ModestVideoPhase.ready);
    if (_result != null) onResult?.call(_result!);
    _onPlayer();
  }

  Future<void> _broke(Object e) async {
    _error = e;
    _fail(_openedAt == null ? ModestVideoFailReason.open : ModestVideoFailReason.check, e);
    _started = false;
    await _close();
    if (!_disposed) _set(ModestVideoPhase.failed);
  }

  /// Opens the video and waits for the first verdict (and the picture, when it
  /// is safe).
  Future<void> _open({int? limit, bool? shared}) async {
    _openedAt = _frameAt = _checkedAt = null;
    shared ??= shareDownload;
    final first = _first = Completer<void>();
    first.future.ignore();
    VideoFeed? feed;
    try {
      var source = url;
      if (shared) {
        feed = _feed = VideoFeed(Uri.parse(url), httpHeaders, limit: limit);
        source = await feed.start();
        if (_disposed || _first != first) throw StateError('closed');
        if (_phase != ModestVideoPhase.idle) feed.open();
      }
      final p = _player = _playerFor(source, shared ? const {} : httpHeaders);
      p.onFrame = (f) => _check(p, f);
      p.addListener(_onPlayer);
      unawaited(p.setLooping(looping));
      unawaited(p.setVolume(_muted ? 0 : 1));
      // Asked for now, so no time is lost between ready and playing.
      if (_wanted) unawaited(p.play());
      await p.initialize();
      _openedAt = _now;
      _onPlayer();
      await first.future;
    } catch (e) {
      // The video arrives, but not from this phone's own address (a proxy, or
      // cleartext traffic is not allowed): without it then.
      if ((feed?.arrived ?? false) && _openedAt == null && !_disposed && _first == first) {
        final opening = _opening;
        await _close();
        _opening = opening;
        if (!_disposed) return _open(shared: false);
      }
      rethrow;
    }
  }

  ModestVideoPlayer _playerFor(String source, Map<String, String> headers) {
    final make = _newPlayer;
    if (make != null) return make(source, headers);
    if (PlatformModestPlayer.supported) return PlatformModestPlayer(source, headers);
    if (filter.enabled) throw UnsupportedError('Videos cannot be checked on this platform');
    return VideoPlayerModestPlayer(source, headers);
  }

  /// Gives the player and the download back; [play] opens them again.
  Future<void> _close() async {
    if (_ahead == this) _ahead = null;
    final p = _player, f = _feed, first = _first;
    _player = _feed = _first = _opening = null;
    if (first != null && !first.isCompleted) first.completeError(StateError('closed'));
    _obscured = false;
    _blur = _found = _flaggedAt = null;
    p?.removeListener(_onPlayer);
    p?.onFrame = null;
    await p?.dispose();
    await f?.close();
  }

  /// One frame that the player holds back.
  Future<void> _check(ModestVideoPlayer p, ModestVideoFrame f) async {
    final first = _frames == 0 && _seen.isEmpty;
    if (first && _phase != ModestVideoPhase.idle) _frameAt = _now;
    final watch = Stopwatch()..start();
    final jumps = _jumps;
    final known = _seen[f.at];
    final r = known ?? await filter.checkPixels(f.rgba);
    if (_disposed || _player != p) return;
    _seen[f.at] = r;
    if (known == null) {
      _frames++;
      if (r.obscured) _flagged++;
      if (r.obscured && parts && r.area != null) _partly++;
      if (!first && watch.elapsed > quick) _late += watch.elapsed - quick;
      if (_jumps == jumps && r.source == ModestySource.model) _sample(f, r);
    }
    if (_jumps != jumps) return;
    _checkedAt ??= _now;
    _judge(f.at, r);
    // Approved before the cover goes, so there is something to see then.
    if (filter.revealObscured.value) {
      f.decide(true);
    } else {
      f.decide(!r.obscured || _blur != null, _blur);
    }
    if (_result == null || (r.obscured && !_result!.obscured)) {
      _result = r;
      // What was found before play is told when it is played.
      if (_phase == ModestVideoPhase.ready) onResult?.call(r);
    }
    _onPlayer();
  }

  /// What to hide from the frame at [at] until the next check.
  void _judge(Duration at, ModestyResult r) {
    final before = _flaggedAt;
    final since = before == null || at < before ? null : at - before;
    if (r.obscured) {
      final area = parts ? r.area : null;
      final moved = since != null && since <= _memory ? _found : null;
      _blur = area == null ? null : (moved == null ? area : area | moved).grown;
      _found = area;
      _obscured = area == null;
      _flaggedAt = at;
    } else if (since == null || since >= _calm) {
      _blur = _found = _flaggedAt = null;
      _obscured = false;
    }
  }

  void _sample(ModestVideoFrame f, ModestyResult r) {
    final copy = f.copy;
    final take = copy == null ? null : sampler?.call(f.at, r);
    if (take == null) return;
    unawaited(copy!().then((jpeg) {
      if (jpeg != null) take(jpeg);
    }));
  }

  /// The player was playing at its last change: the end is the moment it
  /// stops near the end, not any later look at a stale position.
  bool _wasPlaying = false;

  void _onPlayer() {
    final p = _player;
    if (p == null || _disposed) return;
    final first = _first;
    if (first != null && !first.isCompleted) {
      if (p.error != null) {
        first.completeError(p.error!);
      } else if (_openedAt != null && (p.shown || _obscured)) {
        first.complete();
      }
    }
    if (_phase == ModestVideoPhase.ready) {
      if (p.error != null) {
        // Not now: the player is telling its listeners.
        scheduleMicrotask(() {
          if (_player == p && !_disposed) _broke(p.error!);
        });
        return;
      }
      if (_wait != null && _started && p.isPlaying && p.position > Duration.zero) _moved();
      final stopped = _wasPlaying && !p.isPlaying;
      final d = p.duration;
      if (stopped && !looping && _started && d > Duration.zero && p.position >= d - const Duration(milliseconds: 250)) {
        // The end: back to the cover, ready to play from the start.
        _started = false;
        _wasPlaying = false;
        _jumped();
        unawaited(p.seekTo(Duration.zero));
      }
    }
    _wasPlaying = p.isPlaying;
    _notify();
  }

  void _moved() {
    final total = _now;
    _wait = null;
    onStart?.call(ModestVideoStart(
      total: total,
      opened: _prepared ? Duration.zero : _openedAt ?? total,
      checked: _prepared ? Duration.zero : _checkedAt ?? total,
      frame: _prepared ? null : _frameAt,
      prepared: _prepared,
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
    unawaited(_close());
    super.dispose();
  }
}
