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
    listener = ImageStreamListener((info, _) {
      if (done.isCompleted) return info.dispose();
      source.removeListener(listener);
      try {
        done.complete(ImageInfo(image: blurParts(info.image, area, strength: strength), scale: info.scale));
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
///
/// It is drawn on the GPU and stays there: nothing waits for it, and no
/// pixels are copied back, which took most of the time for a large picture.
/// A heavy blur has no fine detail, so it is made small ([_patch] pixels a
/// side) and laid over the parts.
ui.Image blurParts(ui.Image picture, ModestyArea area, {double strength = ModestPartsImage.defaultStrength}) {
  final w = picture.width, h = picture.height;
  final all = Rect.fromLTWH(0, 0, w.toDouble(), h.toDouble());
  final small = Rect.fromLTWH(0, 0, _patch.toDouble(), _patch.toDouble());
  final sigma = math.max(1.0, math.max(w, h) * strength);
  final points = Path();
  area.runs((x, y, length) => points.addRect(Rect.fromLTWH(x.toDouble(), y.toDouble(), length.toDouble(), 1)));

  const n = ModestyArea.size;
  final white = Paint()..color = const Color(0xFFFFFFFF);
  final flat = Paint()
    ..color = const Color(0xFFFFFFFF)
    ..isAntiAlias = false;
  final grid = _draw(n, n, (c) => c.drawPath(points, flat));
  ui.Image? patch;
  try {
    patch = _draw(_patch, _patch, (c) {
      c
        // The blur is a layer of its own: as a filter of the paint it would end at the picture's edge.
        ..saveLayer(
          small,
          Paint()
            ..imageFilter = ui.ImageFilter.blur(
              sigmaX: sigma * _patch / w,
              sigmaY: sigma * _patch / h,
              tileMode: TileMode.clamp,
            ),
        )
        ..drawImageRect(picture, all, small, Paint()..filterQuality = FilterQuality.medium)
        ..restore()
        // What stays: the points themselves, and a soft edge in the half point around them. The grid drawn larger is
        // 1/2 at a point's edge and 0 in the middle of the next, so twice that fades from 1 to 0.
        ..saveLayer(small, Paint()..blendMode = BlendMode.dstIn)
        ..drawImageRect(
          grid,
          Rect.fromLTWH(0, 0, n.toDouble(), n.toDouble()),
          small,
          Paint()
            ..filterQuality = FilterQuality.low
            ..colorFilter = const ColorFilter.matrix([0, 0, 0, 0, 255, 0, 0, 0, 0, 255, 0, 0, 0, 0, 255, 0, 0, 0, 2, 0]),
        )
        ..scale(_patch / n)
        ..drawPath(points, flat)
        ..restore();
    });
    return _draw(w, h, (c) {
      c
        ..drawImage(picture, Offset.zero, white)
        ..drawImageRect(patch!, small, all, Paint()..filterQuality = FilterQuality.low);
    });
  } finally {
    grid.dispose();
    patch?.dispose();
  }
}

const _patch = ModestyArea.size * 4;

ui.Image _draw(int width, int height, void Function(Canvas) paint) {
  final recorder = ui.PictureRecorder();
  paint(Canvas(recorder));
  final drawn = recorder.endRecording();
  try {
    return drawn.toImageSync(width, height);
  } finally {
    drawn.dispose();
  }
}
