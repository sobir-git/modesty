import 'dart:async';
import 'dart:collection';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart';
import 'package:get_thumbnail_video/index.dart';
import 'package:get_thumbnail_video/video_thumbnail.dart';
import 'package:video_player/video_player.dart';

import 'filter.dart';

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

/// A part of a video that stays blurred.
@immutable
class ModestVideoSection {
  const ModestVideoSection(this.from, this.to);
  final Duration from, to;

  @override
  bool operator ==(Object other) => other is ModestVideoSection && other.from == from && other.to == to;
  @override
  int get hashCode => Object.hash(from, to);
  @override
  String toString() => 'ModestVideoSection($from, $to)';
}

/// What is known from outside about the parts of a video to blur, worked out
/// for example on your server with the same model. It may grow while the video
/// is being checked there.
@immutable
class ModestVideoChecked {
  /// Asked, no answer yet.
  const ModestVideoChecked.waiting() : this._(const [], Duration.zero, false);

  /// The video is checked up to [until]. What comes after it stays blurred
  /// until it is known.
  const ModestVideoChecked.upTo(Duration until, List<ModestVideoSection> sections) : this._(sections, until, false);

  /// The whole video is checked; no [sections] blurs nothing.
  const ModestVideoChecked.all(List<ModestVideoSection> sections) : this._(sections, null, false);

  /// No answer, or no more of it: the phone checks frames itself.
  const ModestVideoChecked.unknown() : this._(const [], Duration.zero, true);

  const ModestVideoChecked._(this.sections, this.until, this.gaveUp);

  final List<ModestVideoSection> sections;

  /// Null: to the end.
  final Duration? until;
  final bool gaveUp;
}

/// Who said that the first picture may show (or must be blurred).
enum ModestVideoCheckedBy {
  /// [ModestVideoController.checked] knew it.
  outside,

  /// A frame taken and checked on the phone.
  device,

  /// A frame checked on the phone before.
  cache,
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
    this.blurred,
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

  /// Share of the video that is blurred, 0..1; null while only frames were
  /// checked.
  final double? blurred;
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

/// Takes one frame of a video as encoded image bytes (JPEG or PNG).
abstract class ModestFrameSampler {
  Future<Uint8List> frameAt(String url, Map<String, String> headers, Duration at);
}

/// Frames through `get_thumbnail_video` (Android MediaMetadataRetriever, iOS
/// AVAssetImageGenerator), read straight from the URL with range requests and
/// scaled down to [maxWidth]: the model looks at 160 px anyway.
class PlatformFrameSampler implements ModestFrameSampler {
  const PlatformFrameSampler({this.maxWidth = 320, this.timeout = const Duration(seconds: 30)});
  final int maxWidth;

  /// A frame that takes longer counts as one that could not be taken.
  final Duration timeout;

  @override
  Future<Uint8List> frameAt(String url, Map<String, String> headers, Duration at) => VideoThumbnail.thumbnailData(
        video: url,
        headers: headers,
        imageFormat: ImageFormat.JPEG,
        maxWidth: maxWidth,
        timeMs: at.inMilliseconds,
        quality: 80,
      ).timeout(timeout);
}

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
/// The video is not fetched until [play] is called. Then the player opens the
/// stream, and nothing shows before it is known whether the first picture may.
/// That comes from [checked] when it knows. Otherwise the phone takes the
/// cover frame from the URL and checks it with [filter], and checks the other
/// [frames] (shares of the duration) while the video plays.
///
/// Only the sensitive parts are blurred ([obscured]): playback and sound go
/// on, and the picture comes back after them. Around a frame the phone
/// flagged, the part from the safe frame before it to the safe frame after it
/// is blurred. Verdicts are cached by the filter under [frameKey].
class ModestVideoController extends ChangeNotifier {
  ModestVideoController({
    required this.url,
    Map<String, String>? httpHeaders,
    ModestyFilter? filter,
    this.checked,
    this.frames = const [0, 0.25, 0.5, 0.75],
    bool muted = true,
    this.looping = false,
    this.openTimeout = const Duration(seconds: 30),
    this.onResult,
    this.onStart,
    this.onFailure,
    ModestFrameSampler? sampler,
    ModestVideoPlayerFactory? playerFactory,
  })  : assert(frames.isNotEmpty && frames.every((f) => f >= 0 && f < 1)),
        httpHeaders = {
          if (!(httpHeaders?.keys.any((k) => k.toLowerCase() == 'user-agent') ?? false))
            'User-Agent': modestVideoUserAgent,
          ...?httpHeaders,
        },
        _filter = filter,
        _muted = muted,
        _sampler = sampler ?? const PlatformFrameSampler(),
        _newPlayer = playerFactory ?? VideoPlayerModestPlayer.new {
    checked?.addListener(_onChecked);
    _onChecked();
  }

  final String url;

  /// Sent with every request. A browser-like User-Agent is added when none
  /// is given.
  final Map<String, String> httpHeaders;

  /// What is known from outside; null when nobody else checks. An answer that
  /// comes late still counts: it replaces what the phone found. The caller
  /// owns it, and must end with `all` or `unknown`.
  final ValueListenable<ModestVideoChecked>? checked;

  /// Frames the phone checks, as shares of the duration. The smallest is the
  /// cover frame, checked before anything shows; 0 means [coverAt] (a little
  /// after the start, so it is not a black fade-in).
  final List<double> frames;

  /// Plays again from the start at the end. When false (the default) the
  /// video returns to its cover at the end ([started] turns false).
  final bool looping;

  /// An opening or a first check that takes longer counts as failed.
  final Duration openTimeout;

  /// Called with the cover frame's verdict, and with that of each later frame
  /// that is flagged. Not called for frames that [checked] made unnecessary.
  final ValueChanged<ModestyResult>? onResult;

  /// The picture moves for the first time (again after a failure).
  final ValueChanged<ModestVideoStart>? onStart;

  /// A start ended before the picture moved.
  final ValueChanged<ModestVideoFailure>? onFailure;

  /// Where share 0 is taken.
  static const coverAt = Duration(milliseconds: 400);

  /// How long [checked] is waited for before the phone takes a frame itself:
  /// that opens the video a second time.
  static const checkedGrace = Duration(milliseconds: 300);

  /// A blurred part starts this much early: the player reports its position
  /// only about ten times a second.
  static const _lead = Duration(milliseconds: 250);

  /// This much of the video must be checked from outside to start.
  static const _startMargin = Duration(seconds: 2);

  final ModestyFilter? _filter;
  final ModestFrameSampler _sampler;
  final ModestVideoPlayerFactory _newPlayer;

  ModestyFilter get filter => _filter ?? ModestyFilter.shared;

  ModestVideoPhase _phase = ModestVideoPhase.idle;
  ModestVideoPhase get phase => _phase;

  ModestyResult? _result;

  /// The phone's verdict so far: the first flagged frame's result, else the
  /// cover frame's. Null when [checked] answered first.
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

  /// The last answer from outside; it stays when no more of it comes.
  ModestVideoChecked? _known;
  final _seen = SplayTreeMap<Duration, bool>();
  List<ModestVideoSection> _found = const [];
  Duration? _seeking;

  bool get _knownAll => _known != null && _known!.until == null;
  bool get _knownStart => _knownAll || (_known != null && _known!.until! >= _startMargin);

  /// More may still come from outside.
  bool get _asking => checked != null && !checked!.value.gaveUp && !_knownAll;

  /// The parts that are blurred, as far as known.
  List<ModestVideoSection> get blurredSections => _knownAll ? _known!.sections : [...?_known?.sections, ..._found];

  /// The picture at the current position is blurred. With the filter's debug
  /// reveal on, [ModestVideo] shows it marked instead.
  bool get obscured => _hides(position) || (_seeking != null && _hides(_seeking!));

  bool _hides(Duration p) {
    bool within(List<ModestVideoSection> parts) => parts.any((s) => p >= s.from - _lead && p < s.to);
    final k = _known;
    if (k != null && (k.until == null || p < k.until! - _lead)) return within(k.sections);
    // Beyond it: what the phone saw; when it has not looked, nothing is known.
    return _seen.isEmpty ? k != null : within(_found);
  }

  bool _disposed = false;
  Completer<void>? _cancel;
  Future<void>? _loading;

  /// Done when the first picture may show (or is known to be blurred).
  Completer<void>? _first;
  Completer<void>? _grace;
  Object? _deviceError;
  bool _checkingRest = false;

  /// Somebody still wants it to play: a pause while it opens keeps it from
  /// starting.
  bool _wanted = false;

  // The start being measured, from play until the picture moves.
  Stopwatch? _wait;
  Duration? _openedAt, _frameAt, _checkedAt;
  ModestVideoCheckedBy _by = ModestVideoCheckedBy.device;

  Duration get _now => _wait?.elapsed ?? Duration.zero;

  /// The cache key of frame [share] (see [frames]).
  String frameKey(double share) => '$url#frame=${(share * 100).round()}';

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
    if (p == null) return;
    await p.pause();
    await p.seekTo(Duration.zero);
  }

  Future<void> setMuted(bool muted) async {
    _muted = muted;
    _notify();
    await _player?.setVolume(muted ? 0 : 1);
  }

  Future<void> toggleMute() => setMuted(!_muted);

  Future<void> seekTo(Duration position) async {
    // Blurred from the moment of the jump, not from the player's next report.
    _seeking = position;
    _notify();
    try {
      await _player?.seekTo(position);
    } finally {
      if (_seeking == position) _seeking = null;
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

  Duration _at(double share, Duration dur) =>
      share == 0 ? coverAt : Duration(microseconds: (dur.inMicroseconds * share).round());

  /// Takes frame [share] and checks it. Throws when the frame cannot be
  /// taken (slow or broken network): that is not a verdict. A frame that is
  /// taken but cannot be decoded gets the filter's failure policy.
  Future<ModestyResult?> _check(double share, Duration at, Future<void> cancel) async {
    final bytes = await _sampler.frameAt(url, httpHeaders, at);
    if (_disposed) return null;
    _frameAt ??= _now;
    return filter.check(frameKey(share), bytes: bytes, cancel: cancel);
  }

  Future<void> _load() async {
    _error = null;
    _wait = Stopwatch()..start();
    _openedAt = _frameAt = _checkedAt = null;
    _deviceError = null;
    _set(ModestVideoPhase.loading);
    final cancel = _cancel = Completer<void>();
    final shares = frames.toSet().toList()..sort();
    final player = _newPlayer(url, httpHeaders);
    final opened = player.initialize().timeout(openTimeout).then((_) => _openedAt = _now);
    try {
      // Together: the stream opens while the first picture is decided.
      await Future.wait([opened, _checkFirst(shares.first, opened, player, cancel.future)], eagerError: true);
    } catch (e) {
      await player.dispose();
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
    await player.setLooping(looping);
    await player.setVolume(_muted ? 0 : 1);
    if (_disposed) return;
    _started = _wanted;
    _set(ModestVideoPhase.ready);
    if (_wanted) await player.play();
    if (!_knownAll && !(_knownStart && _asking)) unawaited(_checkRest());
  }

  /// Done once it is known whether the first picture may show: from [checked],
  /// or from the cover frame, whichever answers first.
  Future<void> _checkFirst(double cover, Future<void> opened, ModestVideoPlayer player, Future<void> cancel) {
    final done = _first = Completer<void>();
    if (_knownStart) {
      _firstBy(ModestVideoCheckedBy.outside);
      return done.future;
    }
    Future<void> onDevice() async {
      final cached = filter.peek(frameKey(cover));
      if (cached == null && _asking) {
        final grace = _grace = Completer<void>();
        final timer = Timer(checkedGrace, () => grace.isCompleted ? null : grace.complete());
        await Future.any([done.future, grace.future, cancel]);
        timer.cancel();
        if (done.isCompleted || _disposed) return;
      }
      if (cover > 0) await opened;
      final at = _at(cover, player.duration);
      final r = cached ?? await _check(cover, at, cancel);
      if (r == null || _disposed || _knownAll) return;
      _saw(at, r, first: true);
      _firstBy(cached == null ? ModestVideoCheckedBy.device : ModestVideoCheckedBy.cache);
    }

    onDevice().then((_) {
      // Left half-way: nothing waits for the answer any more.
      if (_disposed && !done.isCompleted) done.complete();
    }, onError: (Object e) {
      // The answer from outside may still come.
      if (_asking && !_disposed) {
        _deviceError = e;
      } else if (!done.isCompleted) {
        done.completeError(e);
      }
    });
    return done.future.timeout(openTimeout);
  }

  void _firstBy(ModestVideoCheckedBy by) {
    final f = _first;
    if (f == null || f.isCompleted) return;
    _by = by;
    _checkedAt = _now;
    f.complete();
  }

  void _onChecked() {
    final v = checked?.value;
    if (v == null) return;
    if (v.gaveUp) {
      final g = _grace, f = _first, e = _deviceError;
      if (g != null && !g.isCompleted) g.complete();
      if (e != null && f != null && !f.isCompleted) f.completeError(e);
      if (_phase == ModestVideoPhase.ready) unawaited(_checkRest());
    } else if (v.until != Duration.zero) {
      _known = v;
      if (_knownStart) _firstBy(ModestVideoCheckedBy.outside);
    }
    _notify();
  }

  /// The frames the phone has not looked at, while the video plays.
  Future<void> _checkRest() async {
    if (_checkingRest) return;
    _checkingRest = true;
    final dur = duration, cancel = _cancel!.future;
    final rest = <double>[];
    for (final s in frames.toSet().toList()..sort()) {
      if (_seen.containsKey(_at(s, dur))) continue;
      // What an earlier play found counts at once.
      final r = filter.peek(frameKey(s));
      r == null ? rest.add(s) : _saw(_at(s, dur), r);
    }
    for (final s in rest) {
      if (_knownAll || _disposed) break;
      final at = _at(s, dur);
      try {
        final r = await _check(s, at, cancel);
        if (r != null && !_disposed && !_knownAll) _saw(at, r);
      } catch (_) {
        // Could not be taken (network): the next one may.
      }
    }
    _checkingRest = false;
  }

  /// Remembers a checked frame and works out the blurred parts again.
  void _saw(Duration at, ModestyResult r, {bool first = false}) {
    _seen[at] = r.obscured;
    if (_result == null || (r.obscured && !_result!.obscured)) _result = r;
    final parts = <ModestVideoSection>[];
    var safe = Duration.zero;
    Duration? open;
    for (final e in _seen.entries) {
      if (e.value) {
        open ??= safe;
      } else {
        if (open != null) parts.add(ModestVideoSection(open, e.key));
        open = null;
        safe = e.key;
      }
    }
    // No safe frame after it yet: blurred to the end.
    if (open != null) parts.add(ModestVideoSection(open, const Duration(days: 1)));
    _found = parts;
    if (first || r.obscured) onResult?.call(r);
    _notify();
  }

  /// The player was playing at its last change: the end is the moment it
  /// stops near the end, not any later look at a stale position.
  bool _wasPlaying = false;

  void _onPlayer() {
    final p = _player;
    if (p != null) {
      if (_wait != null && _started && p.isPlaying && p.position > Duration.zero) _moved();
      final stopped = _wasPlaying && !p.isPlaying;
      _wasPlaying = p.isPlaying;
      final d = p.duration;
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
    double? blurred;
    if (_knownAll && duration > Duration.zero) {
      final us = _known!.sections.fold<int>(0, (n, s) {
        final to = s.to < duration ? s.to : duration;
        return n + (to > s.from ? (to - s.from).inMicroseconds : 0);
      });
      blurred = (us / duration.inMicroseconds).clamp(0.0, 1.0);
    }
    onStart?.call(ModestVideoStart(
      total: total,
      opened: _openedAt ?? total,
      checked: _checkedAt ?? total,
      frame: _frameAt,
      by: _by,
      blurred: blurred,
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
    checked?.removeListener(_onChecked);
    final c = _cancel;
    if (c != null && !c.isCompleted) c.complete();
    final p = _player;
    _player = null;
    p?.removeListener(_onPlayer);
    unawaited(p?.dispose());
    super.dispose();
  }
}
