import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter_test/flutter_test.dart';
import 'package:modesty/modesty.dart';

Future<Uint8List> _png(int w, int h, ui.Color color) async {
  final rec = ui.PictureRecorder();
  ui.Canvas(rec).drawRect(ui.Rect.fromLTWH(0, 0, w.toDouble(), h.toDouble()), ui.Paint()..color = color);
  final img = await rec.endRecording().toImage(w, h);
  final data = await img.toByteData(format: ui.ImageByteFormat.png);
  img.dispose();
  return data!.buffer.asUint8List();
}

/// A made picture that is the same in the script that gave the SHA-256 below.
Uint8List pattern(int seed) {
  final p = Uint8List(ModestyModel.inputLength);
  for (var y = 0; y < 160; y++) {
    for (var x = 0; x < 160; x++) {
      final i = (y * 160 + x) * 4;
      p[i] = x * 3 + y * seed;
      p[i + 1] = x * y + seed * 7;
      p[i + 2] = (x ^ y) * 5 + seed;
      p[i + 3] = 255;
    }
  }
  return p;
}

void main() {
  test('the small picture has the numbers of PyTorch, with which the model was trained', () {
    // torch 2: interpolate(size=80, mode="bilinear", antialias=True), then round().
    // Without the outermost pixels: there torch's rounding of a half is not exact (differs by 1 in a few).
    Uint8List inner(Uint8List p) => Uint8List.fromList([
          for (var y = 1; y < 79; y++) ...p.sublist((y * 80 + 1) * 4, (y * 80 + 79) * 4),
        ]);
    expect(sha256Of(inner(frontInput(pattern(3)))), '51984c3324618f896e118b4eef3224ff9fd1584fdca019a8bc08079e4a3a7fc1');
    expect(sha256Of(inner(frontInput(pattern(11)))), 'ede2698e8a2ad4b1712ff60d05e4bc85648432bff69b04d8d23b338e5fe0aae2');
    final white = frontInput(Uint8List(ModestyModel.inputLength)..fillRange(0, ModestyModel.inputLength, 255));
    expect(white.every((v) => v == 255), isTrue, reason: 'the edges too');
  });

  TestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('whole image becomes 160x160 RGBA', (t) async {
    await t.runAsync(() async {
      final input = await modelInputFromEncoded(await _png(300, 90, const ui.Color(0xFFFF0000)));
      expect(input.length, ModestyModel.inputLength);
      // Squashed, not cropped: every pixel is the source colour.
      expect(input.sublist(0, 4), [255, 0, 0, 255]);
      expect(input.sublist(input.length - 4), [255, 0, 0, 255]);
    });
  });

  testWidgets('colours are straight, not premultiplied by alpha', (t) async {
    await t.runAsync(() async {
      final input = await modelInputFromEncoded(await _png(40, 40, const ui.Color(0x80FF0000)));
      expect(input[0], greaterThan(250), reason: 'premultiplied would give about 128');
      expect(input[3], closeTo(128, 2));
    });
  });

  testWidgets('garbage is a format error', (t) async {
    await t.runAsync(() async {
      await expectLater(modelInputFromEncoded(Uint8List.fromList([1, 2, 3])), throwsA(anything));
    });
  });

  test('decoder output of the wrong size is refused', () {
    expect(() => modelInputFromRgba(ByteData(100), 5, 5), throwsStateError);
  });
}
