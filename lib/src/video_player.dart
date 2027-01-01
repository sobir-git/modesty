import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:video_player/video_player.dart';

import 'area.dart';
import 'model.dart';

/// A frame that the player holds back (with those that follow, up to the next
/// one it gives) until [decide] is called.
class ModestVideoFrame {
  ModestVideoFrame(this.at, this.rgba, this.decide, {this.copy, this.view, this.small, this.due, this.checked});

  /// Its place in the video.
  final Duration at;

  /// A small copy as the model wants it ([ModestyModel.inputLength] bytes):
  /// the whole frame, or the part in [view], so that a small person is seen
  /// too.
  final Uint8List rgba;

  /// Left, top, width and height of what [rgba] shows, as shares of the frame.
  /// Null: all of it.
  final List<double>? view;

  /// The whole frame, [ModestyArea.size] pixels a side, RGBA. It may be left
  /// out when [view] is null.
  final Uint8List? small;

  /// Done when the player cannot wait any longer for the next frame to check:
  /// answer with what is known. Null: answer as soon as this frame is checked.
  /// Otherwise the answer waits for the next frame, and covers what is found
  /// at either end.
  final Future<void>? due;

  /// Call it when the model is done with this frame, also when the answer
  /// still waits: the player checks less often on a slow phone.
  final VoidCallback? checked;

  /// True: the player shows it, and what follows until the next frame that it
  /// holds back. With an area, that part of all these pictures is blurred.
  /// False: the last approved picture stays.
  final void Function(bool show, [ModestyArea? blur]) decide;

  /// The whole frame as a JPEG (its longer side at most 1280 px), or null when
  /// that did not work. Call it before [decide]; it does not hold up the
  /// video. Null when the player cannot do it.
  final Future<Uint8List?> Function()? copy;
}

/// The player a [ModestVideoController] drives; tests pass a fake.
///
/// It shows nothing that was not approved: eight times in a second of video
/// (four on a phone where a check takes long) it gives a frame to [onFrame] and
/// waits for the answer. It works a little ahead of the screen, so it gives the
/// next one too before it shows the first. Sound and time go on meanwhile.
///
/// [setLooping], [setVolume], [play] and [pause] may be called before
/// [initialize], and count from then on.
abstract class ModestVideoPlayer implements Listenable {
  /// Set before [initialize].
  set onFrame(ValueChanged<ModestVideoFrame>? onFrame);

  /// Opens the video. It throws when that fails.
  Future<void> initialize();
  Duration get duration;
  Duration get position;
  bool get isPlaying;
  bool get isBuffering;

  /// An approved picture is there.
  bool get shown;

  /// What broke the video after [initialize], or null.
  Object? get error;

  /// Width / height of the picture (1 when unknown).
  double get aspectRatio;
  Future<void> play();
  Future<void> pause();
  Future<void> seekTo(Duration position);
  Future<void> setVolume(double volume);
  Future<void> setLooping(bool looping);

  /// The picture. Several widgets may show it (inline and full screen).
  Widget buildView(BuildContext context);
  Future<void> dispose();
}

/// Opens a player on [url] (streamed, with [headers]).
typedef ModestVideoPlayerFactory = ModestVideoPlayer Function(String url, Map<String, String> headers);

/// A browser-like User-Agent: some video CDNs refuse requests without one.
const modestVideoUserAgent =
    'Mozilla/5.0 (Linux; Android 13; Mobile) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/124.0 Mobile Safari/537.36';

/// The package's own player on Android (ExoPlayer) and iOS (AVPlayer). The
/// frames for the model come from the player itself: the video is downloaded
/// and decoded once. [url] may be a local path.
class PlatformModestPlayer extends ChangeNotifier implements ModestVideoPlayer {
  PlatformModestPlayer(this.url, this.headers);

  final String url;
  final Map<String, String> headers;

  static bool get supported => !kIsWeb && (Platform.isAndroid || Platform.isIOS);

  static const _channel = MethodChannel('modesty/player');
  static final _players = <int, PlatformModestPlayer>{};
  static int _last = 0;
  static bool _listening = false;

  static void _listen() {
    if (_listening) return;
    _listening = true;
    // Players from before a hot restart.
    _channel.invokeMethod<void>('reset').ignore();
    _channel.setMethodCallHandler((call) async {
      final values = call.arguments as Map;
      _players[values['id']]?._on(call.method, values);
    });
  }

  /// Looks up the phone's decoders, so that the first video does not wait for
  /// it.
  static void warmUp() {
    if (!supported) return;
    _listen();
    _channel.invokeMethod<void>('warm').ignore();
  }

  late final int _id = ++_last;
  final _ready = Completer<void>();
  int? _texture;
  bool _open = false, _closed = false;
  bool _playing = false, _buffering = false, _shown = false, _looping = false;
  double _volume = 1, _aspectRatio = 1;
  Duration _duration = Duration.zero, _position = Duration.zero;
  Object? _error;
  int _drawn = 0;
  int _jumps = 0;

  /// Frames whose answer may still wait for the next one.
  final _waiting = <int, Completer<void>>{};
  AppLifecycleListener? _life;
  bool _resume = false;

  @override
  ValueChanged<ModestVideoFrame>? onFrame;

  Future<void> _call(String method, [Map<String, Object?> values = const {}]) async {
    if (!_open || _closed) return;
    await _channel.invokeMethod<void>(method, {'id': _id, ...values});
  }

  @override
  Future<void> initialize() async {
    if (_closed) throw StateError('disposed');
    _listen();
    _players[_id] = this;
    _open = true;
    // Like a video anywhere: it stops when the person leaves the app.
    _life = AppLifecycleListener(
      onHide: () {
        _resume = _playing;
        if (_playing) pause();
      },
      onShow: () {
        if (_resume) play();
        _resume = false;
      },
    );
    _ready.future.ignore();
    _texture = await _channel.invokeMethod<int>('open', {
      'id': _id,
      'url': url.startsWith('file://') ? Uri.parse(url).toFilePath() : url,
      'headers': headers,
      'volume': _volume,
      'looping': _looping,
      'play': _playing,
    });
    await _ready.future;
  }

  void _on(String event, Map values) {
    if (_closed) return;
    switch (event) {
      case 'ready':
        _duration = Duration(milliseconds: values['duration'] as int);
        final w = values['width'] as int, h = values['height'] as int;
        _aspectRatio = w > 0 && h > 0 ? w / h : 1;
        if (!_ready.isCompleted) _ready.complete();
      case 'error':
        _error = PlatformException(code: 'video', message: '${values['message']}');
        _playing = false;
        if (!_ready.isCompleted) _ready.completeError(_error!);
      case 'state':
        // Sent before the player heard of the jump: an old place.
        if (_jumps == 0) _position = Duration(milliseconds: values['position'] as int);
        _playing = values['playing'] as bool;
        _buffering = values['buffering'] as bool;
        _shown = values['shown'] as bool;
        _drawn = values['drawn'] as int;
      case 'frame':
        final token = values['token'] as int;
        void decide(bool show, [ModestyArea? blur]) {
          _waiting.remove(token);
          _call('decide', {'token': token, 'safe': show, if (show && blur != null) 'blur': blur.bytes}).ignore();
        }

        final onFrame = this.onFrame;
        if (onFrame == null) return decide(false);
        onFrame(ModestVideoFrame(Duration(microseconds: values['at'] as int), values['rgba'] as Uint8List, decide,
            copy: () => _copy(token),
            view: (values['view'] as List?)?.cast<double>(),
            small: values['small'] as Uint8List?,
            due: (_waiting[token] = Completer<void>()).future,
            checked: () => _call('checked', {'token': token}).ignore()));
        _waiting.removeWhere((t, _) => t < token - 50); // left behind by a jump
        return;
      case 'due':
        _waiting.remove(values['token'])?.complete();
        return;
    }
    notifyListeners();
  }

  Future<Uint8List?> _copy(int token) async {
    if (!_open || _closed) return null;
    try {
      // Without an answer nobody waits for ever: a frame may be left behind.
      return await _channel
          .invokeMethod<Uint8List>('copy', {'id': _id, 'token': token}).timeout(const Duration(seconds: 15));
    } catch (_) {
      return null;
    }
  }

  /// Pictures drawn so far.
  int get drawn => _drawn;

  @override
  Duration get duration => _duration;
  @override
  Duration get position => _position;
  @override
  bool get isPlaying => _playing;
  @override
  bool get isBuffering => _buffering;
  @override
  bool get shown => _shown;
  @override
  Object? get error => _error;
  @override
  double get aspectRatio => _aspectRatio;

  @override
  Future<void> play() async {
    _playing = true;
    await _call('play');
  }

  @override
  Future<void> pause() async {
    _playing = _resume = false;
    await _call('pause');
  }

  @override
  Future<void> seekTo(Duration position) async {
    _position = position;
    if (!_closed) notifyListeners();
    _jumps++;
    try {
      await _call('seek', {'position': position.inMilliseconds});
    } finally {
      _jumps--;
    }
  }

  @override
  Future<void> setVolume(double volume) async {
    _volume = volume;
    await _call('volume', {'volume': volume});
  }

  @override
  Future<void> setLooping(bool looping) async {
    _looping = looping;
    await _call('looping', {'looping': looping});
  }

  @override
  Widget buildView(BuildContext context) {
    final id = _texture;
    return id == null ? const SizedBox() : Texture(textureId: id);
  }

  @override
  Future<void> dispose() async {
    if (_closed) return;
    final done = _call('close');
    _closed = true;
    _players.remove(_id);
    _life?.dispose();
    if (!_ready.isCompleted) _ready.completeError(StateError('disposed'));
    super.dispose();
    await done;
  }
}

/// `video_player`, for platforms where the model cannot run (the web): it
/// holds no frames back, so it plays only with a filter that is switched off.
class VideoPlayerModestPlayer implements ModestVideoPlayer {
  VideoPlayerModestPlayer(String url, Map<String, String> headers)
      : _c = url.startsWith('/') || url.startsWith('file://')
            ? VideoPlayerController.file(File(url.startsWith('file://') ? Uri.parse(url).toFilePath() : url))
            : VideoPlayerController.networkUrl(Uri.parse(url), httpHeaders: headers);
  final VideoPlayerController _c;

  @override
  set onFrame(ValueChanged<ModestVideoFrame>? onFrame) {}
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
  bool get shown => _c.value.isInitialized;
  @override
  Object? get error => _c.value.errorDescription;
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
