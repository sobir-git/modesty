import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:get_thumbnail_video/index.dart';
import 'package:get_thumbnail_video/video_thumbnail.dart';

/// One frame of a video: [bytes] is an encoded picture (BMP, JPEG or PNG).
class ModestVideoFrame {
  const ModestVideoFrame(this.at, this.bytes);
  final Duration at;
  final Uint8List bytes;
}

/// Takes frames of one video for the model, mostly one after another.
abstract class ModestFrameReader {
  /// The first frame at or after [at] (or close to it); null when the video
  /// ends before it.
  Future<ModestVideoFrame?> next(Duration at);

  /// Time between two checked frames that this reader is fast enough for.
  Duration get step;
  Future<void> close();
}

/// Opens a reader on [url].
typedef ModestFrameReaderFactory = ModestFrameReader Function(String url, Map<String, String> headers);

/// The phone's own decoder. Android: the video is decoded once, in order.
/// Elsewhere, and for a video that this cannot read: single frames through
/// `get_thumbnail_video`, which is slower.
class PlatformFrameReader implements ModestFrameReader {
  PlatformFrameReader(this.url, this.headers, {this.maxSide = 320, this.timeout = const Duration(seconds: 20)});

  final String url;
  final Map<String, String> headers;

  /// The frames are scaled down to this: the model looks at 160 px anyway.
  final int maxSide;

  /// A frame that takes longer counts as one that could not be taken.
  final Duration timeout;

  /// 4 frames a second: at 2, one sensitive moment in ten was missed in our
  /// test videos, at 1 one in six.
  static const decoderStep = Duration(milliseconds: 250);

  @override
  Duration get step => _decoder ? decoderStep : const Duration(seconds: 1);

  static const _channel = MethodChannel('modesty/frames');

  /// Looks up the phone's decoders, so that the first video does not wait for
  /// it.
  static Future<void> warmUp() async {
    if (kIsWeb || !Platform.isAndroid) return;
    try {
      await _channel.invokeMethod<void>('warm');
    } catch (_) {}
  }

  bool _decoder = !kIsWeb && Platform.isAndroid;
  Future<int?>? _id;
  bool _closed = false, _good = false;

  @override
  Future<ModestVideoFrame?> next(Duration at) async {
    if (_closed) throw StateError('closed');
    if (_decoder) {
      try {
        final id = await (_id ??= _channel.invokeMethod<int>('open', {'url': url, 'headers': headers, 'maxSide': maxSide}));
        final f = await _channel
            .invokeMapMethod<String, Object>('next', {'id': id, 'at': at.inMicroseconds}).timeout(timeout);
        _good = true;
        return f == null ? null : ModestVideoFrame(Duration(microseconds: f['at']! as int), f['bytes']! as Uint8List);
      } on PlatformException catch (e) {
        unawaited(_closeDecoder());
        if (_closed || e.code != 'decoder') rethrow;
        // One that worked was taken away (another app needed it): again.
        if (_good) {
          _good = false;
          rethrow;
        }
        if (kDebugMode) debugPrint('modesty: no decoder for this video, single frames instead: ${e.message}');
        _decoder = false;
      }
    }
    final bytes = await VideoThumbnail.thumbnailData(
      video: url,
      headers: headers,
      imageFormat: ImageFormat.JPEG,
      maxWidth: maxSide,
      timeMs: at.inMilliseconds,
      quality: 80,
    ).timeout(timeout);
    return ModestVideoFrame(at, bytes);
  }

  Future<void> _closeDecoder() async {
    final id = _id;
    _id = null;
    if (id == null) return;
    try {
      await _channel.invokeMethod<void>('close', {'id': await id});
    } catch (_) {}
  }

  @override
  Future<void> close() {
    _closed = true;
    return _closeDecoder();
  }
}
