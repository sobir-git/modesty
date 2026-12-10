import 'dart:async';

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
}
