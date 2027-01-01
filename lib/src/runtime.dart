import 'dart:typed_data';

import 'area.dart';

// TensorFlow Lite needs dart:ffi; the web gets a runtime that says so.
export 'isolate_runtime_web.dart' if (dart.library.ffi) 'isolate_runtime_io.dart';

/// Why the model cannot run.
class ModestyModelException implements Exception {
  const ModestyModelException(this.reason, this.message);

  /// Short, stable code for logs and analytics: `pin_mismatch`,
  /// `bad_signature`, `load_failed`, `timeout`, `inference_failed`, `closed`,
  /// `unsupported` (no TensorFlow Lite on this platform: the web).
  final String reason;
  final String message;

  @override
  String toString() => 'ModestyModelException($reason): $message';
}

/// Runs a score on prepared input. Swapped out in tests.
abstract interface class ModestyRuntime {
  /// Unsafe score in [0, 1] for one model input (see [ModestyModel]).
  Future<ModestyScore> run(Uint8List input);
  Future<void> close();
}

/// A runtime that can be asked to look at a frame of a video with the whole
/// model, also when its small first part is sure already.
abstract interface class ModestyFrameRuntime implements ModestyRuntime {
  Future<ModestyScore> runFrame(Uint8List input, {required bool whole});
}

/// One model answer with the time the interpreter took.
class ModestyScore {
  const ModestyScore(this.score, this.inferenceMicros, {this.area, this.map, this.early = false});
  final double score;
  final int inferenceMicros;

  /// The parts to obscure, when the back found some.
  final ModestyArea? area;

  /// How sure the back is of each point ([ModestyArea.size]² values from 0 to
  /// 1), when it ran.
  final Float32List? map;

  /// The front alone was sure that the picture is harmless.
  final bool early;
}
