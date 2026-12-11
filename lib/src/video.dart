import 'dart:async';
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

  /// Opening the stream and checking the cover frame. The cover stays.
  loading,

  /// The cover frame passed (or the filter is off): the video plays. The
  /// other frames are checked while it plays.
  ready,

  /// A frame was flagged (or could not be checked under
  /// [ModestyFailurePolicy.obscure]): the video is not played, or stops.
  obscured,

  /// The video could not be opened. [ModestVideoController.play] tries again.
  failed,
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

/// One video's state: the verdict on its frames and the player. Owned by the
/// caller (create it in `initState`, dispose it in `dispose`) so the same
/// playback can be shown inline and full screen, and paused from outside
/// (for example when a gallery page scrolls away).
///
/// Nothing is fetched until [play] is called. Then the video is streamed:
/// the player opens while the cover frame is taken from the URL and checked
/// with [filter], and only when the cover is safe does the video show and
/// play. The other [frames] (shares of the duration) are checked while it
/// plays; a flagged one stops it and shows the obscured cover. Verdicts are
/// cached by the filter under [frameKey], so a video with a flagged frame
/// seen before is decided without opening it, and a safe one without taking
/// frames again.
class ModestVideoController extends ChangeNotifier {
  ModestVideoController({
    required this.url,
    Map<String, String>? httpHeaders,
    ModestyFilter? filter,
    this.frames = const [0, 0.25, 0.5, 0.75],
    bool muted = true,
    this.looping = false,
    this.onResult,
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
        _newPlayer = playerFactory ?? VideoPlayerModestPlayer.new;

  final String url;

  /// Sent with every request. A browser-like User-Agent is added when none
  /// is given.
  final Map<String, String> httpHeaders;

  /// Frames to check, as shares of the duration. The smallest is the cover
  /// frame, checked before anything shows; 0 means [coverAt] (a little after
  /// the start, so it is not a black fade-in).
  final List<double> frames;

  /// Plays again from the start at the end. When false (the default) the
  /// video returns to its cover at the end ([started] turns false).
  final bool looping;

  /// Called with the cover frame's verdict, and again with a later frame's
  /// when that one is flagged.
  final ValueChanged<ModestyResult>? onResult;

  /// Where share 0 is taken.
  static const coverAt = Duration(milliseconds: 400);

  final ModestyFilter? _filter;
  final ModestFrameSampler _sampler;
  final ModestVideoPlayerFactory _newPlayer;

  ModestyFilter get filter => _filter ?? ModestyFilter.shared;

  ModestVideoPhase _phase = ModestVideoPhase.idle;
  ModestVideoPhase get phase => _phase;

  ModestyResult? _result;

  /// The verdict so far: the first flagged frame's result, else the cover
  /// frame's.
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

  /// Playing or paused part-way: the picture shows instead of the cover.
  /// False before the first play, after [stop] and after the end.
  bool get started => _started && _player != null;
  bool get playing => _player?.isPlaying ?? false;
  bool get buffering => _player?.isBuffering ?? false;
  Duration get position => _player?.position ?? Duration.zero;
  Duration get duration => _player?.duration ?? Duration.zero;
  double get aspectRatio => _player?.aspectRatio ?? 1;

  /// Shown obscured: flagged, unless the filter's debug reveal is on.
  bool get obscured => _phase == ModestVideoPhase.obscured;

  bool _disposed = false;
  Completer<void>? _cancel;
  Future<void>? _loading;

  /// The cache key of frame [share] (see [frames]).
  String frameKey(double share) => '$url#frame=${(share * 100).round()}';

  /// Plays: the first call opens and checks the video, later calls resume
  /// (from the start after the end or [stop]).
  Future<void> play() async {
    switch (_phase) {
      case ModestVideoPhase.ready:
        _started = true;
        _notify();
        await _player?.play();
      case ModestVideoPhase.obscured:
        return;
      case ModestVideoPhase.loading:
        await _loading;
      case ModestVideoPhase.idle:
      case ModestVideoPhase.failed:
        await (_loading = _load());
    }
  }

  Future<void> pause() async => _player?.pause();

  Future<void> togglePlay() => playing ? pause() : play();

  /// Pauses and goes back to the cover; the next [play] starts from the
  /// beginning.
  Future<void> stop() async {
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

  Future<void> seekTo(Duration position) async => _player?.seekTo(position);

  Duration _at(double share, Duration dur) =>
      share == 0 ? coverAt : Duration(microseconds: (dur.inMicroseconds * share).round());

  /// Takes frame [share] and checks it. Throws when the frame cannot be
  /// taken (slow or broken network): that is not a verdict. A frame that is
  /// taken but cannot be decoded gets the filter's failure policy.
  Future<ModestyResult?> _check(double share, Duration at, Future<void> cancel) async {
    final bytes = await _sampler.frameAt(url, httpHeaders, at);
    if (_disposed) return null;
    return filter.check(frameKey(share), bytes: bytes, cancel: cancel);
  }

  Future<void> _load() async {
    _error = null;
    _set(ModestVideoPhase.loading);
    final cancel = _cancel = Completer<void>();
    final f = filter;
    final shares = frames.toSet().toList()..sort();
    final known = <double, ModestyResult>{};
    for (final s in shares) {
      final r = f.peek(frameKey(s));
      if (r != null) known[s] = r;
    }
    // A flagged frame seen before: decided without opening the video.
    final flagged = known.values.where((r) => r.obscured).firstOrNull;
    if (flagged != null && !f.revealObscured.value) {
      _decide(flagged);
      return;
    }
    final cover = shares.first;
    final player = _newPlayer(url, httpHeaders);
    // The stream opens while the cover frame is taken and checked.
    final opened = player.initialize();
    Future<ModestyResult?> coverCheck() async {
      final k = known[cover];
      if (k != null) return k;
      if (cover > 0) await opened;
      return _check(cover, _at(cover, player.duration), cancel.future);
    }

    Object? coverError;
    final checked = coverCheck().catchError((Object e) {
      coverError = e;
      return null;
    });
    ModestyResult? r;
    try {
      await opened;
      r = await checked;
      // A cover frame that cannot be taken fails like the video itself:
      // nothing shows, and play tries again.
      if (coverError != null) throw coverError!;
    } catch (e) {
      await player.dispose();
      if (_disposed) return;
      _error = e;
      _set(ModestVideoPhase.failed);
      return;
    }
    if (_disposed || r == null) {
      await player.dispose();
      return;
    }
    if (r.obscured && !f.revealObscured.value) {
      await player.dispose();
      _decide(r);
      return;
    }
    _player = player..addListener(_onPlayer);
    await player.setLooping(looping);
    await player.setVolume(_muted ? 0 : 1);
    _started = true;
    _decide(r);
    if (_disposed) return;
    await player.play();
    unawaited(_checkRest(shares.skip(1), known, player.duration, cancel.future));
  }

  /// The frames after the cover, while the video plays.
  Future<void> _checkRest(Iterable<double> shares, Map<double, ModestyResult> known, Duration dur,
      Future<void> cancel) async {
    for (final s in shares) {
      ModestyResult? r;
      try {
        r = known[s] ?? await _check(s, _at(s, dur), cancel);
      } catch (_) {
        // Could not be taken (network): the next one may.
        continue;
      }
      if (r == null || _disposed) return;
      if (!r.obscured) continue;
      _result = r;
      onResult?.call(r);
      if (filter.revealObscured.value) {
        _notify();
        return;
      }
      final p = _player;
      _player = null;
      _started = false;
      p?.removeListener(_onPlayer);
      _set(ModestVideoPhase.obscured);
      await p?.pause();
      await p?.dispose();
      return;
    }
  }

  /// The player was playing at its last change: the end is the moment it
  /// stops near the end, not any later look at a stale position.
  bool _wasPlaying = false;

  void _onPlayer() {
    final p = _player;
    if (p != null) {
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

  void _decide(ModestyResult r) {
    _result = r;
    onResult?.call(r);
    _set(r.obscured && _player == null ? ModestVideoPhase.obscured : ModestVideoPhase.ready);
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
    _disposed = true;
    final c = _cancel;
    if (c != null && !c.isCompleted) c.complete();
    final p = _player;
    _player = null;
    p?.removeListener(_onPlayer);
    unawaited(p?.dispose());
    super.dispose();
  }
}

