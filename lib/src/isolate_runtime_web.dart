import 'dart:typed_data';

import 'model.dart';
import 'runtime.dart';

/// The web has no TensorFlow Lite: [start] always fails with `unsupported`,
/// so every image gets the filter's failure policy.
class IsolateRuntime implements ModestyRuntime {
  IsolateRuntime._();

  static Future<IsolateRuntime> start(
    Uint8List front,
    Uint8List back, {
    String frontPin = ModestyModel.frontSha256,
    String backPin = ModestyModel.backSha256,
    int threads = 2,
  }) async =>
      throw const ModestyModelException('unsupported', 'TensorFlow Lite does not run on the web');

  @override
  Future<ModestyScore> run(Uint8List input) => throw const ModestyModelException('closed', 'Runtime is closed');

  @override
  Future<void> close() async {}
}
