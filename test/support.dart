import 'dart:async';
import 'dart:typed_data';

import 'package:modesty/modesty.dart';

/// Scores by the first byte of the "encoded" image: byte b scores b / 100.
class FakeRuntime implements ModestyRuntime {
  int runs = 0;
  Completer<void>? gate;

  /// Given with every score.
  ModestyArea? area;

  @override
  Future<ModestyScore> run(Uint8List input) async {
    runs++;
    if (gate != null) await gate!.future;
    if (input.first == 255) throw const ModestyModelException('inference_failed', 'boom');
    return ModestyScore(input.first / 100, 1000, area: area);
  }

  @override
  Future<void> close() async {}
}

/// Bytes that the fake runtime scores as [score] (0..1, two decimals).
Uint8List image(double score) => Uint8List.fromList([(score * 100).round(), 1, 2, 3]);

/// A filter over a fake model; [images] answers the loader by URL.
ModestyFilter fakeFilter({
  FakeRuntime? runtime,
  Map<String, Uint8List> images = const {},
  ModestyFailurePolicy onFailure = ModestyFailurePolicy.obscure,
  Future<ModestyRuntime> Function()? start,
  String? Function(String)? variantKeyOf,
  List<ModestyEvent>? events,
  ModestyCache? cache,
  Future<Uint8List> Function(String url)? loader,
}) {
  final rt = runtime ?? FakeRuntime();
  return ModestyFilter(
    runtime: start ?? () async => rt,
    preprocess: (bytes) async {
      if (bytes.isEmpty) throw const FormatException('empty');
      return bytes;
    },
    loader: loader ??
        (url) async {
          final b = images[url];
          if (b == null) throw StateError('404 $url');
          return b;
        },
    onFailure: onFailure,
    variantKeyOf: variantKeyOf ?? (_) => null,
    onEvent: events?.add,
    cache: cache,
  );
}

/// An area of the points for which [inside] is true.
ModestyArea areaOf(bool Function(int x, int y) inside) => ModestyArea.fromMap([
      for (var y = 0; y < ModestyArea.size; y++)
        for (var x = 0; x < ModestyArea.size; x++) inside(x, y) ? 1.0 : 0.0,
    ])!;
