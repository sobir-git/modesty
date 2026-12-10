import 'dart:typed_data';
import 'dart:ui' as ui;

import 'model.dart';

/// Largest source image accepted, in pixels (width × height). The decoder
/// samples down while decoding, but a hostile header should not get that far.
const maxSourcePixels = 60 * 1000 * 1000;

/// Turns an encoded image (JPEG, PNG, WebP, GIF first frame, ...) into the
/// model input: the whole picture squashed to 160×160, straight RGBA.
///
/// This must stay exactly what Flutter's own decoder produces: the model was
/// trained and its threshold chosen on these pixels, not on another
/// library's resize. Runs on the root isolate (dart:ui); the decode itself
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

/// Copies decoder output into an owned buffer after checking its shape.
Uint8List modelInputFromRgba(ByteData data, int width, int height) {
  const size = ModestyModel.inputSize;
  if (width != size || height != size || data.lengthInBytes != ModestyModel.inputLength) {
    throw StateError('Decoder returned ${width}x$height, expected ${size}x$size');
  }
  return Uint8List.fromList(data.buffer.asUint8List(data.offsetInBytes, ModestyModel.inputLength));
}
