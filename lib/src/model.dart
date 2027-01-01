import 'dart:typed_data';

import 'package:crypto/crypto.dart';

/// The bundled network and the contract it was trained with.
///
/// It comes in two files. The **front** sees the picture at 80 px and lets
/// pictures that are surely harmless stop there (most of them). The **back**
/// sees the others at 160 px, goes on from what the front found, and says
/// whether to obscure the picture and which parts of it.
///
/// Update the files only together with their SHA-256 and the lines
/// (see MODEL_CARD.md, "Updating the model").
abstract final class ModestyModel {
  /// Flutter asset keys of the two files (assets of a package are served
  /// under `packages/<name>/`).
  static const frontAsset = 'packages/modesty/assets/models/modesty_mnv4_front_80_int8.tflite';
  static const backAsset = 'packages/modesty/assets/models/modesty_mnv4_back_160_int8.tflite';

  /// SHA-256 of the bundled files. No other file is run.
  static const frontSha256 = '36764520394349ec50a102dbb4fbb1efc8796385b0413c3cfccf808cf6597230';
  static const backSha256 = '4504ba263f4d1e35753204a728062b4b57f3cd7fe35a8abfc123feac2b396228';

  /// Short id stored with cached verdicts: a new model never reuses them.
  static String get id => '${frontSha256.substring(0, 8)}${backSha256.substring(0, 8)}';

  /// Input side in pixels. The whole image is resized (squashed, not
  /// cropped) to [inputSize]×[inputSize].
  static const inputSize = 160;

  /// Input tensor length: straight (non-premultiplied) RGBA, one byte each.
  static const inputLength = inputSize * inputSize * 4;

  /// Side of the picture the front sees ([frontInput] makes it).
  static const frontSize = 80;

  /// An early answer below this is final: the picture is harmless. It is
  /// lower than [defaultThreshold], so an early answer is a score like any other.
  static const earlyLine = 0.108437;

  /// Score at or above which an image is obscured. Chosen on a held-out
  /// validation set to keep recall of revealing photos high (MODEL_CARD.md).
  static const defaultThreshold = 0.342302;

  /// Side of the map of parts, and the value from which a point belongs to
  /// the part to obscure.
  static const areaSize = 40;
  static const areaLine = 0.15;

  /// SHA-256 of [data] as lowercase hex.
  static String digest(Uint8List data) => sha256Of(data);

  /// True if [data] is exactly the file with the SHA-256 [pin].
  static bool matchesPin(Uint8List data, String pin) => digest(data) == pin;
}

/// SHA-256 of [data] as lowercase hex.
String sha256Of(Uint8List data) => sha256.convert(data).toString();
