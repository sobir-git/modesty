import 'dart:async';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:tflite_flutter/tflite_flutter.dart';

import 'area.dart';
import 'model.dart';
import 'preprocess.dart';
import 'runtime.dart';

/// TensorFlow Lite on its own isolate: the UI thread never waits for it.
///
/// The worker checks both files against their SHA-256 and the tensor shapes
/// before it accepts work, so a wrong or damaged file never scores.
class IsolateRuntime implements ModestyFrameRuntime {
  IsolateRuntime._(this._isolate, this._port);

  final Isolate _isolate;
  final SendPort _port;
  bool _closed = false;

  /// Starts the worker with the bytes of the two model files. Throws
  /// [ModestyModelException] if one does not match its pin or cannot be loaded.
  static Future<IsolateRuntime> start(
    Uint8List front,
    Uint8List back, {
    String frontPin = ModestyModel.frontSha256,
    String backPin = ModestyModel.backSha256,
    int threads = 2,
  }) async {
    final replies = ReceivePort();
    final errors = ReceivePort();
    final isolate = await Isolate.spawn(
      _worker,
      _Init(replies.sendPort, TransferableTypedData.fromList([front]), TransferableTypedData.fromList([back]), frontPin,
          backPin, threads),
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
  Future<ModestyScore> run(Uint8List input) => runFrame(input, whole: false);

  @override
  Future<ModestyScore> runFrame(Uint8List input, {required bool whole}) async {
    if (_closed) throw const ModestyModelException('closed', 'Runtime is closed');
    final reply = ReceivePort();
    _port.send(_Run(reply.sendPort, TransferableTypedData.fromList([input]), whole));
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
  const _Init(this.reply, this.front, this.back, this.frontPin, this.backPin, this.threads);
  final SendPort reply;
  final TransferableTypedData front, back;
  final String frontPin, backPin;
  final int threads;
}

class _Run {
  const _Run(this.reply, this.input, this.whole);
  final SendPort reply;
  final TransferableTypedData input;
  final bool whole;
}

class _Failure {
  const _Failure(this.reason, this.message);
  final String reason, message;
}

Future<void> _worker(_Init init) async {
  final inbox = ReceivePort();
  _Net? net;
  try {
    final front = init.front.materialize().asUint8List(), back = init.back.materialize().asUint8List();
    if (!ModestyModel.matchesPin(front, init.frontPin) || !ModestyModel.matchesPin(back, init.backPin)) {
      init.reply.send(const _Failure('pin_mismatch', 'A model file does not match its SHA-256 pin'));
      inbox.close();
      return;
    }
    net = _Net(front, back, init.threads);
    final wrong = net.wrongShape();
    if (wrong != null) {
      net.close();
      init.reply.send(_Failure('bad_signature', wrong));
      inbox.close();
      return;
    }
  } catch (e) {
    net?.close();
    init.reply.send(_Failure('load_failed', '$e'));
    inbox.close();
    return;
  }
  init.reply.send(inbox.sendPort);

  await for (final message in inbox) {
    if (message == null) {
      net.close();
      inbox.close();
      return;
    }
    if (message is! _Run) continue;
    try {
      message.reply.send(net.score(message.input.materialize().asUint8List(), message.whole));
    } catch (e) {
      message.reply.send(_Failure('inference_failed', '$e'));
    }
  }
}

/// The two interpreters and the tensors that connect them.
class _Net {
  _Net(Uint8List front, Uint8List back, int threads)
      : _front = Interpreter.fromBuffer(front, options: InterpreterOptions()..threads = threads) {
    try {
      _back = Interpreter.fromBuffer(back, options: InterpreterOptions()..threads = threads);
    } catch (_) {
      _front.close();
      rethrow;
    }
  }

  final Interpreter _front;
  late final Interpreter _back;

  static const _s = ModestyModel.inputSize, _f = ModestyModel.frontSize, _a = ModestyModel.areaSize;

  static int _length(Tensor t) => t.shape.fold(1, (a, b) => a * b);
  static Tensor _one(List<Tensor> all) => all.singleWhere((t) => _length(t) == 1);

  /// What is not as expected, or null. The files are matched by shape, not by
  /// the order of the tensors: an export may change the order.
  String? wrongShape() {
    final fi = _front.getInputTensors(), fo = _front.getOutputTensors();
    final bi = _back.getInputTensors(), bo = _back.getOutputTensors();
    bool picture(Tensor t, int side) => t.type == TensorType.uint8 && _same(t.shape, [1, side, side, 4]);
    bool real(Tensor t) => t.type == TensorType.float32;
    final features = fo.where((t) => _length(t) > 1).toList();
    final ok = fi.length == 1 &&
        picture(fi.single, _f) &&
        fo.every(real) &&
        fo.where((t) => _length(t) == 1).length == 1 &&
        bi.where((t) => picture(t, _s)).length == 1 &&
        bi.length == features.length + 1 &&
        features.every((t) => bi.where((b) => real(b) && _same(b.shape, t.shape)).length == 1) &&
        bo.length == 2 &&
        bo.every(real) &&
        bo.where((t) => _length(t) == 1).length == 1 &&
        bo.where((t) => _length(t) == _a * _a).length == 1;
    if (ok) return null;
    String say(List<Tensor> l) => l.map((t) => '${t.type} ${t.shape}').join(', ');
    return 'front ${say(fi)} -> ${say(fo)}; back ${say(bi)} -> ${say(bo)}';
  }

  ModestyScore score(Uint8List input, bool whole) {
    if (input.length != ModestyModel.inputLength) throw ArgumentError('Input has ${input.length} bytes');
    final watch = Stopwatch()..start();
    _front.getInputTensor(0).setTo(frontInput(input));
    _front.invoke();
    final fo = _front.getOutputTensors();
    final early = _number(_one(fo));
    if (!whole && early < ModestyModel.earlyLine) return ModestyScore(early, watch.elapsedMicroseconds, early: true);
    for (final t in _back.getInputTensors()) {
      if (t.type == TensorType.uint8) {
        t.setTo(input);
      } else {
        t.data = fo.firstWhere((o) => _length(o) > 1 && _same(o.shape, t.shape)).data;
      }
    }
    _back.invoke();
    final bo = _back.getOutputTensors();
    final score = _number(_one(bo));
    final bytes = Uint8List.fromList(bo.firstWhere((t) => _length(t) > 1).data);
    final map = bytes.buffer.asFloat32List();
    return ModestyScore(score, watch.elapsedMicroseconds, area: ModestyArea.fromMap(map), map: map);
  }

  static double _number(Tensor t) {
    final v = Uint8List.fromList(t.data).buffer.asFloat32List()[0];
    if (!v.isFinite || v < 0 || v > 1) throw StateError('Score out of range: $v');
    return v;
  }

  void close() {
    _front.close();
    _back.close();
  }
}

bool _same(List<int> a, List<int> b) {
  if (a.length != b.length) return false;
  for (var i = 0; i < a.length; i++) {
    if (a[i] != b[i]) return false;
  }
  return true;
}
