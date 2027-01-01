import 'dart:async';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:modesty/modesty.dart';

import 'support.dart';

const _photo = Key('photo');
const _wait = Key('wait');

Widget _app(Widget child) => MaterialApp(home: Center(child: SizedBox(width: 200, height: 200, child: child)));

ModestImage _image(ModestyFilter f, String url, {String? derivedFrom, ValueChanged<ModestyResult>? onResult}) =>
    ModestImage(
      url: url,
      filter: f,
      derivedFrom: derivedFrom,
      onResult: onResult,
      builder: (_) => const ColoredBox(key: _photo, color: Colors.green),
      placeholderBuilder: (_) => const SizedBox(key: _wait),
    );

void main() {
  testWidgets('unchecked shows the placeholder, never the photo', (t) async {
    final rt = FakeRuntime()..gate = Completer();
    final f = fakeFilter(runtime: rt, images: {'a': image(0.1)});
    await t.pumpWidget(_app(_image(f, 'a')));
    await t.pump();
    expect(find.byKey(_wait), findsOneWidget);
    expect(find.byKey(_photo), findsNothing);
    rt.gate!.complete();
    await t.pumpAndSettle();
    expect(find.byKey(_photo), findsOneWidget);
    expect(find.byType(ModestBlur), findsNothing);
  });

  testWidgets('safe photo shows as is; known verdict shows in the first frame', (t) async {
    final f = fakeFilter(images: {'a': image(0.1)});
    await f.check('a');
    await t.pumpWidget(_app(_image(f, 'a')));
    expect(find.byKey(_photo), findsOneWidget);
    expect(find.byKey(_wait), findsNothing);
    expect(find.byType(ImageFiltered), findsNothing);
  });

  testWidgets('unsafe photo is blurred with a mark, and stays tappable', (t) async {
    final f = fakeFilter(images: {'bad': image(0.9)});
    var taps = 0;
    ModestyResult? got;
    await t.pumpWidget(_app(GestureDetector(onTap: () => taps++, child: _image(f, 'bad', onResult: (r) => got = r))));
    await t.pumpAndSettle();
    expect(find.byType(ModestBlur), findsOneWidget);
    expect(find.byType(ImageFiltered), findsOneWidget);
    expect(find.byIcon(Icons.visibility_off_rounded), findsOneWidget);
    // The mark keeps its own small size inside the full-size stack.
    expect(t.getSize(find.byType(ModestMark)), const Size(28, 28));
    expect(find.bySemanticsLabel('Hidden image'), findsOneWidget);
    expect(got!.obscured, isTrue);
    await t.tap(find.byType(ModestImage));
    expect(taps, 1);
  });

  testWidgets('error obscures under the default policy, shows under "show"', (t) async {
    final f = fakeFilter(images: {});
    await t.pumpWidget(_app(_image(f, 'missing')));
    await t.pumpAndSettle();
    expect(find.byType(ModestBlur), findsOneWidget);

    final open = fakeFilter(images: {}, onFailure: ModestyFailurePolicy.show);
    await t.pumpWidget(_app(_image(open, 'missing2')));
    await t.pumpAndSettle();
    expect(find.byType(ModestBlur), findsNothing);
    expect(find.byKey(_photo), findsOneWidget);
  });

  testWidgets('debug reveal shows the photo with its score, then hides it again', (t) async {
    final f = fakeFilter(images: {'bad': image(0.9)});
    await t.pumpWidget(_app(_image(f, 'bad')));
    await t.pumpAndSettle();
    f.revealObscured.value = true;
    await t.pump();
    expect(find.byType(ModestBlur), findsNothing);
    expect(find.text('0.90'), findsOneWidget);
    f.revealObscured.value = false;
    await t.pump();
    expect(find.byType(ModestBlur), findsOneWidget);
    expect(f.peek('bad')!.obscured, isTrue, reason: 'reveal never changes a verdict');
  });

  testWidgets('a copy made from an obscured image is obscured too', (t) async {
    final f = fakeFilter(images: {'orig': image(0.9)});
    await t.pumpWidget(_app(ModestImage(
      url: 'orig#ru',
      bytes: image(0.1), // the copy alone looks safe
      derivedFrom: 'orig',
      filter: f,
      builder: (_) => const ColoredBox(key: _photo, color: Colors.green),
    )));
    await t.pumpAndSettle();
    expect(find.byType(ModestBlur), findsOneWidget);
  });

  testWidgets('a copy is checked itself even when the original is safe', (t) async {
    final f = fakeFilter(images: {'orig': image(0.1)});
    await t.pumpWidget(_app(ModestImage(
      url: 'orig#ru',
      bytes: image(0.8),
      derivedFrom: 'orig',
      filter: f,
      builder: (_) => const ColoredBox(key: _photo, color: Colors.green),
    )));
    await t.pumpAndSettle();
    expect(find.byType(ModestBlur), findsOneWidget);
  });

  testWidgets('changing the URL goes back to the placeholder', (t) async {
    final rt = FakeRuntime();
    final f = fakeFilter(runtime: rt, images: {'a': image(0.1), 'b': image(0.2)});
    await t.pumpWidget(_app(_image(f, 'a')));
    await t.pumpAndSettle();
    rt.gate = Completer();
    await t.pumpWidget(_app(_image(f, 'b')));
    await t.pump();
    expect(find.byKey(_wait), findsOneWidget);
    rt.gate!.complete();
    await t.pumpAndSettle();
    expect(find.byKey(_photo), findsOneWidget);
  });

  testWidgets('a disposed image gives up its queued check', (t) async {
    final rt = FakeRuntime()..gate = Completer();
    final f = ModestyFilter(
      runtime: () async => rt,
      preprocess: (b) async => b,
      loader: (url) async => image(0.1),
      maxDecodes: 1,
    );
    await t.pumpWidget(_app(Column(children: [
      SizedBox(height: 50, child: _image(f, 'first')),
      SizedBox(height: 50, child: _image(f, 'second')),
    ])));
    await t.pump();
    await t.pumpWidget(_app(const SizedBox()));
    rt.gate!.complete();
    await t.pumpAndSettle();
    // The running one finishes; the queued one is skipped.
    expect(rt.runs, 1);
  });

  group('parts', () {
    const partly = Key('partly');
    final top = areaOf((x, y) => y < 20), left = areaOf((x, y) => x < 20);
    Widget parts(ModestyFilter f, String url, {String? derivedFrom, ValueChanged<ModestyArea>? got}) => _app(ModestImage(
          url: url,
          derivedFrom: derivedFrom,
          filter: f,
          builder: (_) => const ColoredBox(key: _photo, color: Colors.green),
          partlyBuilder: (_, r) {
            got?.call(r.area!);
            return const SizedBox(key: partly);
          },
        ));

    testWidgets('with an area the parts are obscured, without one the whole picture', (t) async {
      final rt = FakeRuntime()..area = top;
      final f = fakeFilter(runtime: rt, images: {'a': image(0.9), 'b': image(0.9)});
      await t.pumpWidget(parts(f, 'a'));
      await t.pumpAndSettle();
      expect(find.byKey(partly), findsOneWidget);
      expect(find.byKey(_photo), findsNothing);
      rt.area = null;
      await t.pumpWidget(parts(f, 'b'));
      await t.pumpAndSettle();
      expect(find.byKey(partly), findsNothing);
      expect(find.byType(ModestBlur), findsOneWidget);
    });

    testWidgets('without a builder for parts the whole picture is obscured', (t) async {
      final f = fakeFilter(runtime: FakeRuntime()..area = top, images: {'a': image(0.9)});
      await t.pumpWidget(_app(_image(f, 'a')));
      await t.pumpAndSettle();
      expect(find.byType(ModestBlur), findsOneWidget);
    });

    testWidgets('a copy gets the parts of both; all of it when one has none', (t) async {
      final rt = FakeRuntime()..area = top;
      final f = fakeFilter(runtime: rt, images: {'original': image(0.9), 'copy': image(0.9), 'copy2': image(0.9)});
      await f.check('original');
      rt.area = left;
      await f.check('copy');
      rt.area = null;
      await f.check('copy2');
      ModestyArea? got;
      await t.pumpWidget(parts(f, 'copy', derivedFrom: 'original', got: (a) => got = a));
      expect(got, top | left);
      await t.pumpWidget(parts(f, 'copy2', derivedFrom: 'original'));
      expect(find.byType(ModestBlur), findsOneWidget);
    });

    test('the outline is round, and no part gets lost', () {
      int at(Uint8List b, int x, int y) => b[y * ModestyArea.size + x];
      ModestyArea where(bool Function(int x, int y) f) => ModestyArea.fromMap([
            for (var y = 0; y < ModestyArea.size; y++)
              for (var x = 0; x < ModestyArea.size; x++) f(x, y) ? 1.0 : 0.0,
          ])!;
      final square = where((x, y) => x >= 10 && x < 20 && y < 10).bytes;
      expect([at(square, 15, 5), at(square, 15, 0)], everyElement(greaterThan(200))); // also at the picture's edge
      expect(at(square, 19, 5), greaterThan(127));
      expect(at(square, 19, 9), lessThan(127)); // the corner
      expect([at(square, 23, 5), at(square, 30, 30)], [0, 0]);
      final dot = where((x, y) => x == 30 && y == 30).bytes;
      expect(at(dot, 30, 30), 102); // most of the blur, also for a single point
    });

    testWidgets('the picture itself is blurred there and untouched elsewhere', (t) async {
      await t.runAsync(() async {
        // Fine black and white stripes: blurred they are grey.
        final rec = ui.PictureRecorder();
        final c = ui.Canvas(rec);
        for (var x = 0; x < 200; x++) {
          c.drawRect(Rect.fromLTWH(x * 2.0, 0, 2, 200), Paint()..color = x.isEven ? Colors.black : Colors.white);
        }
        final stripes = await rec.endRecording().toImage(400, 200);
        final png = (await stripes.toByteData(format: ui.ImageByteFormat.png))!.buffer.asUint8List();
        final done = Completer<ui.Image>();
        ModestPartsImage(MemoryImage(png), left)
            .resolve(ImageConfiguration.empty)
            .addListener(ImageStreamListener((i, _) => done.complete(i.image), onError: done.completeError));
        final made = await done.future;
        expect((made.width, made.height), (400, 200));
        final px = (await made.toByteData())!;
        int at(int x, int y) => px.getUint8((y * 400 + x) * 4);
        for (var x = 20; x < 195; x++) {
          expect(at(x, 100), inInclusiveRange(90, 165), reason: 'blurred at $x');
        }
        // A soft edge around the end of the area at 200; a point is 10 pixels wide.
        int change(int x) => (at(x, 100) - 255 * (x ~/ 2 % 2)).abs();
        expect(change(198), greaterThan(change(204)));
        expect(change(204), greaterThan(change(212)));
        for (var x = 216; x < 400; x++) {
          expect(at(x, 100), x ~/ 2 % 2 == 0 ? 0 : 255, reason: 'untouched at $x');
        }
      });
    });
  });
}
