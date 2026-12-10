import 'dart:async';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:tflite_flutter/tflite_flutter.dart';

import 'model.dart';

/// Why the model cannot run.
class ModestyModelException implements Exception {
  const ModestyModelException(this.reason, this.message);

  /// Short, stable code for logs and analytics: `pin_mismatch`,
  /// `bad_signature`, `load_failed`, `timeout`, `inference_failed`, `closed`.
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
  const ModestyScore(this.score, this.inferenceMicros);
  final double score;
  final int inferenceMicros;
}

/// TensorFlow Lite on its own isolate: the UI thread never waits for it.
///
/// The worker checks the model bytes against the SHA-256 pin and the tensor
/// shapes before it accepts work, so a wrong or damaged file never scores.
class IsolateRuntime implements ModestyRuntime {
  IsolateRuntime._(this._isolate, this._port);

  final Isolate _isolate;
  final SendPort _port;
  bool _closed = false;

  /// Starts the worker with [model] (the bytes of the model file).
  /// Throws [ModestyModelException] if the file does not match [pin] or the
  /// interpreter cannot be created.
  static Future<IsolateRuntime> start(
    Uint8List model, {
    String pin = ModestyModel.sha256,
    int threads = 2,
  }) async {
    final replies = ReceivePort();
    final errors = ReceivePort();
    final isolate = await Isolate.spawn(
      _worker,
      _Init(replies.sendPort, TransferableTypedData.fromList([model]), pin, threads),
      onError: errors.sendPort,
      errorsAreFatal: true,
      debugName: 'modesty',
    );
    try {
      final first = await Future.any([replies.first, errors.first]).timeout(const Duration(seconds: 20));
      if (first is _Failure) throw ModestyModelException(first.reason, first.message);
      if (first is! SendPort) throw ModestyModelException('load_failed', '$first');
      return IsolateRuntime._(isolate, first);
    } on TimeoutException {
      isolate.kill(priority: Isolate.immediate);
      throw const ModestyModelException('timeout', 'Model did not load in 20 s');
    } catch (_) {
      isolate.kill(priority: Isolate.immediate);
      rethrow;
    } finally {
      replies.close();
      errors.close();
    }
  }

  @override
  Future<ModestyScore> run(Uint8List input) async {
    if (_closed) throw const ModestyModelException('closed', 'Runtime is closed');
    final reply = ReceivePort();
    _port.send(_Run(reply.sendPort, TransferableTypedData.fromList([input])));
    try {
      final answer = await reply.first.timeout(const Duration(seconds: 10));
      if (answer is _Failure) throw ModestyModelException(answer.reason, answer.message);
      return answer as ModestyScore;
    } on TimeoutException {
      await close();
      throw const ModestyModelException('timeout', 'Inference took over 10 s');
    } finally {
      reply.close();
    }
  }

  @override
  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    _port.send(null);
    _isolate.kill(priority: Isolate.beforeNextEvent);
  }
}

class _Init {
  const _Init(this.reply, this.model, this.pin, this.threads);
  final SendPort reply;
  final TransferableTypedData model;
  final String pin;
  final int threads;
}

class _Run {
  const _Run(this.reply, this.input);
  final SendPort reply;
  final TransferableTypedData input;
}

class _Failure {
  const _Failure(this.reason, this.message);
  final String reason, message;
}

Future<void> _worker(_Init init) async {
  final inbox = ReceivePort();
  Interpreter? interpreter;
  try {
    final bytes = init.model.materialize().asUint8List();
    if (!ModestyModel.matchesPin(bytes, pin: init.pin)) {
      init.reply.send(_Failure('pin_mismatch', 'Model file does not match its SHA-256 pin'));
      inbox.close();
      return;
    }
    final options = InterpreterOptions()..threads = init.threads;
    interpreter = Interpreter.fromBuffer(bytes, options: options);
    final input = interpreter.getInputTensor(0);
    final output = interpreter.getOutputTensor(0);
    final inShape = input.shape, outShape = output.shape;
    const s = ModestyModel.inputSize;
    final okIn = input.type == TensorType.uint8 && _same(inShape, const [1, s, s, 4]);
    final okOut = output.type == TensorType.float32 && outShape.fold<int>(1, (a, b) => a * b) == 1;
    if (!okIn || !okOut) {
      interpreter.close();
      init.reply.send(_Failure('bad_signature', 'in ${input.type} $inShape, out ${output.type} $outShape'));
      inbox.close();
      return;
    }
  } catch (e) {
    interpreter?.close();
    init.reply.send(_Failure('load_failed', '$e'));
    inbox.close();
    return;
  }
  init.reply.send(inbox.sendPort);

  final out = Float32List(1);
  await for (final message in inbox) {
    if (message == null) {
      interpreter.close();
      inbox.close();
      return;
    }
    if (message is! _Run) continue;
    try {
      final watch = Stopwatch()..start();
      interpreter.getInputTensor(0).setTo(message.input.materialize().asUint8List());
      interpreter.invoke();
      interpreter.getOutputTensor(0).copyTo(out);
      watch.stop();
      final score = out[0];
      if (!score.isFinite || score < 0 || score > 1) throw StateError('Score out of range: $score');
      message.reply.send(ModestyScore(score, watch.elapsedMicroseconds));
    } catch (e) {
      message.reply.send(_Failure('inference_failed', '$e'));
    }
  }
}

bool _same(List<int> a, List<int> b) {
  if (a.length != b.length) return false;
  for (var i = 0; i < a.length; i++) {
    if (a[i] != b[i]) return false;
  }
  return true;
}
