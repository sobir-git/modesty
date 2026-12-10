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

void main() {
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
