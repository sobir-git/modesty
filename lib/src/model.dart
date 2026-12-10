import 'dart:typed_data';

import 'package:crypto/crypto.dart';

/// The bundled classifier and the contract it was trained with.
///
/// Update the model only together with [sha256], [bytes] and, if it changed,
/// [defaultThreshold] (see MODEL_CARD.md, "Updating the model").
abstract final class ModestyModel {
  /// Flutter asset key of the bundled model (assets of a package are served
  /// under `packages/<name>/`).
  static const asset = 'packages/modesty/assets/models/modesty_mobileone_s0_160_int8.tflite';

  /// SHA-256 of the bundled model file. The classifier refuses to run any
  /// other file.
  static const sha256 = 'a24577edb523db589d6965ece8a342506f12cbca854c2a05c4b7a73ef91357c2';

  /// Size of the bundled model file in bytes.
  static const bytes = 1404232;

  /// Short id stored with cached verdicts: a new model never reuses them.
  static String get id => sha256.substring(0, 16);

  /// Input side in pixels. The whole image is resized (squashed, not
  /// cropped) to [inputSize]×[inputSize].
  static const inputSize = 160;

  /// Input tensor length: straight (non-premultiplied) RGBA, one byte each.
  static const inputLength = inputSize * inputSize * 4;

  /// Score at or above which an image is obscured. Chosen on a held-out
  /// validation set to keep recall of revealing photos high (MODEL_CARD.md).
  static const defaultThreshold = 0.455037385225296;

  /// SHA-256 of [data] as lowercase hex.
  static String digest(Uint8List data) => sha256Of(data);

  /// True if [data] is exactly the pinned model file.
  static bool matchesPin(Uint8List data, {String pin = sha256}) => digest(data) == pin;
}

/// SHA-256 of [data] as lowercase hex.
String sha256Of(Uint8List data) => sha256.convert(data).toString();
