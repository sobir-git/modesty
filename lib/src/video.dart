import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart';
import 'package:get_thumbnail_video/index.dart';
import 'package:get_thumbnail_video/video_thumbnail.dart';
import 'package:path_provider/path_provider.dart';
import 'package:video_player/video_player.dart';

import 'filter.dart';

/// Where a [ModestVideoController] is.
enum ModestVideoPhase {
  /// Nothing fetched yet: the cover is shown with a play affordance.
  idle,

  /// Fetching the video and checking its frames. The cover stays.
  loading,

  /// Checked (or the filter is off): the video can play.
  ready,

  /// A frame was flagged (or could not be checked under
  /// [ModestyFailurePolicy.obscure]): the video is never played.
  obscured,

  /// The video could not be fetched or opened. [ModestVideoController.play]
  /// tries again.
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

/// Opens a player on a local video file.
typedef ModestVideoPlayerFactory = ModestVideoPlayer Function(String path);

/// Downloads [url] (with [headers]) and returns the local file path.
typedef ModestVideoFetcher = Future<String> Function(String url, Map<String, String> headers);

/// Takes one frame of a local video as encoded image bytes (JPEG or PNG).
abstract class ModestFrameSampler {
  Future<Uint8List> frameAt(String path, Duration at);
}

/// Frames through `get_thumbnail_video` (Android MediaMetadataRetriever, iOS
/// AVAssetImageGenerator), scaled down to [maxWidth]: the model looks at
/// 160 px anyway.
class PlatformFrameSampler implements ModestFrameSampler {
  const PlatformFrameSampler({this.maxWidth = 320});
  final int maxWidth;

  @override
  Future<Uint8List> frameAt(String path, Duration at) => VideoThumbnail.thumbnailData(
        video: path,
        imageFormat: ImageFormat.JPEG,
        maxWidth: maxWidth,
        timeMs: at.inMilliseconds,
        quality: 80,
      );
}

/// A browser-like User-Agent: some video CDNs refuse requests without one.
const modestVideoUserAgent =
    'Mozilla/5.0 (Linux; Android 13; Mobile) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/124.0 Mobile Safari/537.36';

/// Downloads a video once into the app's temporary folder and reuses the file
/// (keyed by the URL). Redirects are followed. Videos over [maxBytes] fail.
Future<String> cachedVideoFetcher(String url, Map<String, String> headers, {int maxBytes = 64 << 20}) async {
  final uri = Uri.parse(url);
  if (uri.scheme != 'http' && uri.scheme != 'https') throw ArgumentError('Not an http(s) URL: $url');
  final dir = Directory('${(await getTemporaryDirectory()).path}/modesty_video');
  await dir.create(recursive: true);
  final name = sha1.convert(utf8.encode(url)).toString();
  final file = File('${dir.path}/$name.mp4');
  if (await file.exists() && await file.length() > 0) return file.path;
  final part = File('${file.path}.part');
  final client = HttpClient()..connectionTimeout = const Duration(seconds: 15);
  try {
    final req = await client.getUrl(uri);
    headers.forEach(req.headers.set);
    final res = await req.close().timeout(const Duration(seconds: 20));
    if (res.statusCode != 200) {
      await res.drain<void>();
      throw HttpException('HTTP ${res.statusCode}', uri: uri);
    }
    if (res.contentLength > maxBytes) {
      await res.drain<void>();
      throw HttpException('Video too large (${res.contentLength} bytes)', uri: uri);
    }
    final sink = part.openWrite();
    var n = 0;
    try {
      await for (final chunk in res.timeout(const Duration(seconds: 20))) {
        n += chunk.length;
        if (n > maxBytes) throw HttpException('Video too large', uri: uri);
        sink.add(chunk);
      }
    } finally {
      await sink.close();
    }
    await part.rename(file.path);
    return file.path;
  } catch (_) {
    if (await part.exists()) await part.delete();
    rethrow;
  } finally {
    client.close(force: true);
  }
}

/// `video_player` on a local file.
class VideoPlayerModestPlayer implements ModestVideoPlayer {
  VideoPlayerModestPlayer(String path) : _c = VideoPlayerController.file(File(path));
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
/// Nothing is downloaded until [play] is called. Then the video is fetched
/// once, a few frames ([frames], as shares of the duration; 0 is the cover
/// frame) are checked with [filter], and only when every one is safe can the
/// video play. Verdicts are cached by the filter under [frameKey], so a video
/// seen before is decided without fetching when one of its frames was
/// flagged, and without sampling when all were safe.
class ModestVideoController extends ChangeNotifier {
  ModestVideoController({
    required this.url,
    Map<String, String>? httpHeaders,
    ModestyFilter? filter,
    this.frames = const [0, 0.25, 0.5, 0.75],
    bool muted = true,
    this.looping = true,
    this.onResult,
    ModestVideoFetcher? fetcher,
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
        _fetch = fetcher ?? cachedVideoFetcher,
        _sampler = sampler ?? const PlatformFrameSampler(),
        _newPlayer = playerFactory ?? VideoPlayerModestPlayer.new;

  final String url;

  /// Sent with the download. A browser-like User-Agent is added when none is
  /// given.
  final Map<String, String> httpHeaders;

  /// Frames to check, as shares of the duration (0 = the cover frame, taken
  /// a little after the start so it is not a black fade-in).
  final List<double> frames;
  final bool looping;

  /// Called once per verdict: the first flagged frame's result, else the
  /// cover frame's.
  final ValueChanged<ModestyResult>? onResult;

  final ModestyFilter? _filter;
  final ModestVideoFetcher _fetch;
  final ModestFrameSampler _sampler;
  final ModestVideoPlayerFactory _newPlayer;

  ModestyFilter get filter => _filter ?? ModestyFilter.shared;

  ModestVideoPhase _phase = ModestVideoPhase.idle;
  ModestVideoPhase get phase => _phase;

  ModestyResult? _result;

  /// The verdict, once known.
  ModestyResult? get result => _result;

  Object? _error;

  /// Why the video could not be fetched or opened ([ModestVideoPhase.failed]).
  Object? get error => _error;

  ModestVideoPlayer? _player;

  /// The player, while [phase] is [ModestVideoPhase.ready].
  ModestVideoPlayer? get player => _player;

  bool _muted;
  bool get muted => _muted;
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

  /// Plays: the first call fetches and checks the video, later calls resume.
  Future<void> play() async {
    switch (_phase) {
      case ModestVideoPhase.ready:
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

  Future<void> setMuted(bool muted) async {
    _muted = muted;
    _notify();
    await _player?.setVolume(muted ? 0 : 1);
  }

  Future<void> toggleMute() => setMuted(!_muted);

  Future<void> seekTo(Duration position) async => _player?.seekTo(position);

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
    // A flagged frame seen before: decided without any download.
    final flagged = known.values.where((r) => r.obscured).firstOrNull;
    if (flagged != null && !f.revealObscured.value) {
      _decide(flagged);
      return;
    }
    ModestVideoPlayer? player;
    final String path;
    try {
      path = await _fetch(url, httpHeaders);
      if (_disposed) return;
      player = _newPlayer(path);
      await player.initialize();
    } catch (e) {
      await player?.dispose();
      if (_disposed) return;
      _error = e;
      _set(ModestVideoPhase.failed);
      return;
    }
    if (_disposed) {
      await player.dispose();
      return;
    }
    final results = <ModestyResult>[];
    final dur = player.duration;
    for (final s in shares) {
      var r = known[s];
      if (r == null) {
        var at = Duration(microseconds: (dur.inMicroseconds * s).round());
        if (s == 0) at = Duration(milliseconds: dur.inMilliseconds ~/ 10).clamp(Duration.zero, const Duration(milliseconds: 500));
        Uint8List bytes;
        try {
          bytes = await _sampler.frameAt(path, at);
        } catch (_) {
          // An empty image fails to decode: the filter's failure policy
          // answers, and the failure is reported like any other.
          bytes = Uint8List(0);
        }
        if (_disposed) break;
        r = await f.check(frameKey(s), bytes: bytes, cancel: cancel.future);
      }
      if (r == null || _disposed) break;
      results.add(r);
      // One flagged frame is enough.
      if (r.obscured) break;
    }
    if (_disposed || results.isEmpty) {
      await player.dispose();
      return;
    }
    final verdict = results.where((r) => r.obscured).firstOrNull ?? results.first;
    if (verdict.obscured && !f.revealObscured.value) {
      await player.dispose();
      _decide(verdict);
      return;
    }
    _player = player..addListener(_notify);
    await player.setLooping(looping);
    await player.setVolume(_muted ? 0 : 1);
    _decide(verdict);
    if (!_disposed) await player.play();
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
    p?.removeListener(_notify);
    unawaited(p?.dispose());
    super.dispose();
  }
}

extension on Duration {
  Duration clamp(Duration lo, Duration hi) => this < lo ? lo : (this > hi ? hi : this);
}
