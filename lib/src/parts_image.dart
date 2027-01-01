import 'dart:async';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';
import 'package:flutter/painting.dart';

import 'area.dart';

/// Another picture with the parts in [area] heavily blurred.
///
/// The parts are blurred in the decoded picture itself, so it can be used
/// like any [ImageProvider]: cropped, zoomed, in a hero animation. The
/// picture without blur is never handed out.
///
/// ```dart
/// Image(image: ModestPartsImage(NetworkImage(url), result.area!))
/// ```
///
/// Put a [ResizeImage] inside, not around it. Of an animated picture the
/// first frame is shown.
@immutable
class ModestPartsImage extends ImageProvider<ModestPartsKey> {
  const ModestPartsImage(this.image, this.area, {this.strength = defaultStrength});

  final ImageProvider image;
  final ModestyArea area;

  /// Blur sigma as a share of the longer side.
  final double strength;
  static const defaultStrength = 1 / 28;

  @override
  Future<ModestPartsKey> obtainKey(ImageConfiguration configuration) {
    // Without a wait when the inner key is there at once: a picture in memory
    // then shows in the first frame.
    final key = image.obtainKey(configuration);
    ModestPartsKey mine(Object k) => ModestPartsKey._(k, area, strength);
    return key is SynchronousFuture<Object> ? SynchronousFuture(_now(key, mine)) : key.then(mine);
  }

  static ModestPartsKey _now(SynchronousFuture<Object> key, ModestPartsKey Function(Object) mine) {
    late ModestPartsKey r;
    key.then<void>((k) => r = mine(k));
    return r;
  }

  @override
  ImageStreamCompleter loadImage(ModestPartsKey key, ImageDecoderCallback decode) =>
      OneFrameImageStreamCompleter(_load(image.loadImage(key._inner, decode)));

  Future<ImageInfo> _load(ImageStreamCompleter source) {
    final done = Completer<ImageInfo>();
    late final ImageStreamListener listener;
    listener = ImageStreamListener((info, _) async {
      if (done.isCompleted) return info.dispose();
      source.removeListener(listener);
      try {
        done.complete(ImageInfo(image: await blurParts(info.image, area, strength: strength), scale: info.scale));
      } catch (e, s) {
        done.completeError(e, s);
      } finally {
        info.dispose();
      }
    }, onError: (e, s) {
      if (!done.isCompleted) done.completeError(e, s);
    });
    source.addListener(listener);
    return done.future;
  }

  @override
  bool operator ==(Object other) =>
      other is ModestPartsImage && other.image == image && other.area == area && other.strength == strength;

  @override
  int get hashCode => Object.hash(image, area, strength);
}

/// The key of a [ModestPartsImage] in the image cache.
@immutable
class ModestPartsKey {
  const ModestPartsKey._(this._inner, this._area, this._strength);
  final Object _inner;
  final ModestyArea _area;
  final double _strength;

  @override
  bool operator ==(Object other) =>
      other is ModestPartsKey && other._inner == _inner && other._area == _area && other._strength == _strength;

  @override
  int get hashCode => Object.hash(_inner, _area, _strength);
}

/// A copy of [picture] with the parts in [area] blurred.
Future<ui.Image> blurParts(ui.Image picture, ModestyArea area, {double strength = ModestPartsImage.defaultStrength}) async {
  const scale = 4, n = ModestyArea.size * scale;
  final soft = area.soft(scale: scale);
  final rgba = Uint8List(n * n * 4);
  for (var i = 0; i < soft.length; i++) {
    rgba.fillRange(i * 4, i * 4 + 4, soft[i]); // white, premultiplied
  }
  final ready = Completer<ui.Image>();
  ui.decodeImageFromPixels(rgba, n, n, ui.PixelFormat.rgba8888, ready.complete);
  final cover = await ready.future;
  final w = picture.width, h = picture.height;
  final all = Rect.fromLTWH(0, 0, w.toDouble(), h.toDouble());
  final sigma = math.max(1.0, math.max(w, h) * strength);
  final recorder = ui.PictureRecorder();
  Canvas(recorder)
    ..drawImage(picture, Offset.zero, Paint())
    ..saveLayer(all, Paint())
    // The blur is a layer of its own: as a filter of the paint it would end at the picture's edge.
    ..saveLayer(all, Paint()..imageFilter = ui.ImageFilter.blur(sigmaX: sigma, sigmaY: sigma, tileMode: TileMode.clamp))
    ..drawImage(picture, Offset.zero, Paint())
    ..restore()
    ..drawImageRect(
      cover,
      Rect.fromLTWH(0, 0, n.toDouble(), n.toDouble()),
      all,
      Paint()
        ..blendMode = BlendMode.dstIn
        ..filterQuality = FilterQuality.low,
    )
    ..restore();
  final drawn = recorder.endRecording();
  try {
    return await drawn.toImage(w, h);
  } finally {
    drawn.dispose();
    cover.dispose();
  }
}
