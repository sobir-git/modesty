import 'dart:typed_data';
import 'dart:ui' as ui;

import 'model.dart';

/// Largest source image accepted, in pixels (width × height). The decoder
/// samples down while decoding, but a hostile header should not get that far.
const maxSourcePixels = 60 * 1000 * 1000;

/// Turns an encoded image (JPEG, PNG, WebP, GIF first frame, ...) into the
/// model input: the whole picture squashed to 160×160, straight RGBA.
///
/// The model was trained on pictures shrunk by Pillow. The pixels of Flutter's
/// decoder give practically the same results (MODEL_CARD.md); measure again
/// before you shrink in another way. Runs on the root isolate (dart:ui); the decode itself
/// happens on the engine's background threads.
Future<Uint8List> modelInputFromEncoded(Uint8List encoded) async {
  final buffer = await ui.ImmutableBuffer.fromUint8List(encoded);
  ui.ImageDescriptor? descriptor;
  ui.Codec? codec;
  ui.Image? image;
  try {
    descriptor = await ui.ImageDescriptor.encoded(buffer);
    final w = descriptor.width, h = descriptor.height;
    if (w <= 0 || h <= 0) throw const FormatException('Image has no size');
    if (w * h > maxSourcePixels) throw const FormatException('Image is too large');
    codec = await descriptor.instantiateCodec(
      targetWidth: ModestyModel.inputSize,
      targetHeight: ModestyModel.inputSize,
    );
    final frame = await codec.getNextFrame();
    image = frame.image;
    final data = await image.toByteData(format: ui.ImageByteFormat.rawStraightRgba);
    if (data == null) throw StateError('Decoder returned no pixels');
    return modelInputFromRgba(data, image.width, image.height);
  } finally {
    image?.dispose();
    codec?.dispose();
    descriptor?.dispose();
    buffer.dispose();
  }
}

/// The picture the front sees: [input] (160 px) made half as large.
///
/// The same numbers as in training (an antialiased bilinear resize): each new
/// pixel is the mean of 4×4 old ones with the weights 1, 3, 3, 1 on each
/// axis, and the missing ones at the edges are left out. A plain mean of 2×2
/// gives other scores.
Uint8List frontInput(Uint8List input) {
  const n = ModestyModel.inputSize, half = ModestyModel.frontSize;
  const weights = [1, 3, 3, 1];
  final rows = Uint16List(half * n * 3); // sums along x, at most 8 × 255
  final sumOf = Uint8List(half);
  for (var i = 0; i < half; i++) {
    sumOf[i] = i == 0 || i == half - 1 ? 7 : 8;
  }
  for (var y = 0; y < n; y++) {
    for (var x = 0; x < half; x++) {
      for (var c = 0; c < 3; c++) {
        var sum = 0;
        for (var k = 0; k < 4; k++) {
          final from = 2 * x - 1 + k;
          if (from >= 0 && from < n) sum += weights[k] * input[(y * n + from) * 4 + c];
        }
        rows[(y * half + x) * 3 + c] = sum;
      }
    }
  }
  final out = Uint8List(half * half * 4);
  for (var y = 0; y < half; y++) {
    for (var x = 0; x < half; x++) {
      final at = (y * half + x) * 4;
      for (var c = 0; c < 3; c++) {
        var sum = 0;
        for (var k = 0; k < 4; k++) {
          final from = 2 * y - 1 + k;
          if (from >= 0 && from < n) sum += weights[k] * rows[(from * half + x) * 3 + c];
        }
        final all = sumOf[x] * sumOf[y], down = sum ~/ all, rest = 2 * (sum - down * all);
        out[at + c] = rest > all || (rest == all && down.isOdd) ? down + 1 : down; // a half goes to the even number
      }
      out[at + 3] = 255;
    }
  }
  return out;
}

/// Copies decoder output into an owned buffer after checking its shape.
Uint8List modelInputFromRgba(ByteData data, int width, int height) {
  const size = ModestyModel.inputSize;
  if (width != size || height != size || data.lengthInBytes != ModestyModel.inputLength) {
    throw StateError('Decoder returned ${width}x$height, expected ${size}x$size');
  }
  return Uint8List.fromList(data.buffer.asUint8List(data.offsetInBytes, ModestyModel.inputLength));
}
