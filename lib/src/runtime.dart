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

/// One model answer with the time the interpreter took.
class ModestyScore {
  const ModestyScore(this.score, this.inferenceMicros, {this.area, this.early = false});
  final double score;
  final int inferenceMicros;

  /// The parts to obscure, when the back found some.
  final ModestyArea? area;

  /// The front alone was sure that the picture is harmless.
  final bool early;
}
