// The player on a real phone, emulator or simulator:
//   cd example && flutter create --platforms android,ios . && flutter test integration_test
// One test reads from 127.0.0.1: on Android give <application> android:usesCleartextTraffic="true" first.
// The test videos are red (0-2 s), green (2-3 s) and blue (3-6 s) with a white square at the top left.
import 'dart:async';
import 'dart:io';
import 'dart:ui' show instantiateImageCodec;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:modesty/modesty.dart';

/// Green is sensitive. It looks at the middle, and remembers what it saw.
class Eyes implements ModestyRuntime {
  final seen = <Uint8List>[];
  Completer<void>? gate;

  /// Red is sensitive then, in this part.
  ModestyArea? inRed;

  static String colour(Uint8List rgba, int x, int y) {
    final i = (y * 160 + x) * 4;
    final [r, g, b, _] = rgba.sublist(i, i + 4);
    if (r > 200 && g > 200 && b > 200) return 'white';
    if (r > 180 && g < 90 && b < 90) return 'red';
    if (g > 180 && r < 120 && b < 120) return 'green';
    if (b > 180 && r < 90 && g < 90) return 'blue';
    return '$r,$g,$b';
  }

  List<String> get middles => [for (final s in seen) colour(s, 80, 80)];

  @override
  Future<ModestyScore> run(Uint8List input) async {
    seen.add(input);
    await gate?.future;
    final middle = colour(input, 80, 80);
    if (inRed != null && middle == 'red') {
      // It may see an enlarged part of the frame: the white square tells which. A quarter of a whole frame is white.
      int white(bool across) => Iterable<int>.generate(160)
          .takeWhile((i) => colour(input, across ? i : 5, across ? 5 : i) == 'white')
          .length;
      final w = white(true) / 40, h = white(false) / 40;
      if (w == 0 || h == 0) return const ModestyScore(0.1, 1000);
      return ModestyScore(0.9, 1000,
          area: ModestyArea.fromMap([
            for (var y = 0; y < 40; y++)
              for (var x = 0; x < 40; x++)
                x / w < 40 && y / h < 40 && inRed!.at(x ~/ w, y ~/ h) ? 1.0 : 0.0,
          ]));
    }
    return ModestyScore(middle == 'green' ? 0.9 : 0.1, 1000);
  }

  @override
  Future<void> close() async {}
}

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  late Eyes eyes;
  late ModestyFilter filter;
  setUp(() {
    eyes = Eyes();
    filter = ModestyFilter(runtime: () async => eyes);
  });

  Future<String> file(String name) async {
    final f = File('${Directory.systemTemp.path}/$name');
    await f.writeAsBytes((await rootBundle.load('test_videos/$name')).buffer.asUint8List(), flush: true);
    return f.path;
  }

  const view = Key('view');
  Future<void> show(WidgetTester t, ModestVideoController c) => t.pumpWidget(
        MaterialApp(
          home: Center(
            child: RepaintBoundary(
              key: view,
              child: SizedBox(
                width: 200,
                height: 200,
                child: ModestVideo(
                  controller: c,
                  fit: BoxFit.fill,
                  coverBuilder: (_) => const ColoredBox(color: Color(0xFFFFFFFF)),
                  loadingBuilder: (_) => const SizedBox(),
                  controlsBuilder: (_, _) => const SizedBox(),
                ),
              ),
            ),
          ),
        ),
      );

  Future<void> until(WidgetTester t, String what, bool Function() ok, {int seconds = 15}) async {
    final w = Stopwatch()..start();
    while (!ok()) {
      if (w.elapsed.inSeconds >= seconds) fail('Not within $seconds s: $what');
      await t.pump(const Duration(milliseconds: 20));
    }
  }

  PlatformModestPlayer player(ModestVideoController c) => c.player! as PlatformModestPlayer;

  /// What is on the screen at some places of its 200 x 200.
  Future<List<String>> screenAt(WidgetTester t, List<(int, int)> places) async {
    await t.pump(const Duration(milliseconds: 100));
    final box = t.renderObject<RenderRepaintBoundary>(find.byKey(view));
    final picture = await box.toImage();
    final data = (await picture.toByteData())!.buffer.asUint8List();
    String at(int x, int y) {
      final i = (y * picture.width + x) * 4;
      final px = Uint8List(160 * 160 * 4)..setRange(0, 4, data, i);
      return Eyes.colour(px, 0, 0);
    }

    return [for (final (x, y) in places) at(x, y)];
  }

  /// What is on the screen in the middle of the video, and at its top left.
  Future<(String, String)> screen(WidgetTester t) async {
    final at = await screenAt(t, [(100, 100), (12, 12)]);
    return (at[0], at[1]);
  }

  testWidgets('from start to end: 8 checks a second, green never shows', (t) async {
    final starts = <ModestVideoStart>[];
    final c = ModestVideoController(url: await file('plain.mp4'), filter: filter, muted: false, onStart: starts.add);
    addTearDown(c.dispose);
    await show(t, c);
    unawaited(c.play());
    await until(t, 'starts', () => starts.isNotEmpty);
    debugPrint('start ${starts.single.total.inMilliseconds} ms');
    expect(c.aspectRatio, closeTo(320 / 240, 0.01));
    expect(await screen(t), ('red', 'white'));
    await until(t, 'blurred at green', () => c.obscured);
    expect(c.position.inMilliseconds, inInclusiveRange(1400, 2700));
    final drawn = player(c).drawn;
    debugPrint('$drawn pictures in two seconds');
    expect((await screen(t)).$1, 'white'); // the cover
    await until(t, 'back after green', () => !c.obscured);
    expect(player(c).drawn, greaterThanOrEqualTo(drawn));
    await until(t, 'blue', () => c.position.inMilliseconds > 4500);
    expect((await screen(t)).$1, 'blue');
    await until(t, 'the end', () => !c.started);
    expect((c.playing, c.position), (false, Duration.zero));
    expect((await screen(t)).$1, 'white'); // the cover
    expect(eyes.middles.where((m) => !const ['red', 'green', 'blue'].contains(m)), isEmpty);
    expect(eyes.middles.where((m) => m == 'green').length, inInclusiveRange(3, 9));
    expect(c.checks.frames, inInclusiveRange(20, 52)); // 4 a second where a check is slow
    unawaited(c.play());
    await until(t, 'plays again', () => c.playing && c.position.inMilliseconds > 300);
    expect((await screen(t)).$1, 'red');
  });

  // The white square ends at 50, 50 on the screen.
  const rightEdge = [(47, 12), (52, 12)], rest = [(12, 45), (12, 57), (100, 100), (150, 190)];
  for (final name in ['plain.mp4', 'turned.mp4']) {
    testWidgets('only the given part is blurred, at its place: $name', (t) async {
      bool there(int x, int y) => x >= 7 && x <= 13 && y <= 6;
      eyes.inRed = ModestyArea.fromMap([
        for (var y = 0; y < 40; y++)
          for (var x = 0; x < 40; x++) there(x, y) ? 1.0 : 0.0,
      ]);
      final c = ModestVideoController(url: await file(name), filter: filter);
      addTearDown(c.dispose);
      await show(t, c);
      await c.play();
      await until(t, 'plays', () => c.playing && c.position.inMilliseconds > 300);
      expect((c.partly, c.obscured), (true, false));
      final seen = await screenAt(t, [...rightEdge, ...rest]); // one picture: the video goes on
      debugPrint('$name: $seen');
      expect(seen.take(2), everyElement(isNot(anyOf('white', 'red'))));
      expect(seen.skip(2), ['white', 'red', 'red', 'red']);
      await until(t, 'nobody knows where: the cover', () => c.obscured);
      expect((await screen(t)).$1, 'white');
      // Once more: the first blurred picture takes an emulator seconds.
      final drawn = player(c).drawn;
      await c.seekTo(Duration.zero);
      await until(t, 'moves while blurred', () => c.partly && player(c).drawn > drawn + 20);
    });
  }

  testWidgets('a frame waits for its verdict: nothing shows before the first, then the last picture stays', (t) async {
    final gate = eyes.gate = Completer<void>();
    final c = ModestVideoController(url: await file('plain.mp4'), filter: filter);
    addTearDown(c.dispose);
    await show(t, c);
    unawaited(c.play());
    await until(t, 'the first frame', () => eyes.seen.isNotEmpty);
    await t.pump(const Duration(seconds: 1));
    expect(c.phase, ModestVideoPhase.loading);
    expect(eyes.seen, hasLength(1));
    eyes.gate = null;
    gate.complete();
    await until(t, 'plays', () => c.playing && c.started && player(c).drawn > 3);
    final again = eyes.gate = Completer<void>();
    final n = eyes.seen.length;
    await until(t, 'the next check', () => eyes.seen.length > n);
    await t.pump(const Duration(milliseconds: 700)); // what was approved ahead
    final drawn = player(c).drawn, at = c.position;
    await t.pump(const Duration(milliseconds: 600));
    expect(player(c).drawn, drawn);
    expect(c.position, greaterThan(at)); // sound and time go on
    eyes.gate = null;
    again.complete();
    await until(t, 'goes on', () => player(c).drawn > drawn + 3);
    expect(c.checks.late, greaterThan(const Duration(milliseconds: 500)));
  });

  testWidgets('pause, a jump while paused, and play', (t) async {
    final c = ModestVideoController(url: await file('plain.mp4'), filter: filter);
    addTearDown(c.dispose);
    await show(t, c);
    await c.play();
    await until(t, 'plays', () => c.playing && c.position > Duration.zero);
    await c.pause();
    await t.pump(const Duration(milliseconds: 400));
    final at = c.position;
    await t.pump(const Duration(milliseconds: 500));
    expect((c.playing, c.position), (false, at));
    await c.seekTo(const Duration(milliseconds: 4500));
    await until(t, 'blue is checked', () => eyes.middles.last == 'blue');
    await t.pump(const Duration(milliseconds: 300));
    expect((await screen(t)).$1, 'blue');
    expect(c.playing, isFalse);
    await c.seekTo(const Duration(milliseconds: 2500));
    await until(t, 'green is blurred', () => c.obscured);
    await c.seekTo(const Duration(milliseconds: 1000));
    await until(t, 'red again', () => !c.obscured);
    await t.pump(const Duration(milliseconds: 300));
    expect((await screen(t)).$1, 'red');
    await c.play();
    await until(t, 'plays from there', () => c.playing && c.position.inMilliseconds > 1200);
  });

  testWidgets('a looping video starts again by itself', (t) async {
    final c = ModestVideoController(url: await file('plain.mp4'), filter: filter, looping: true);
    addTearDown(c.dispose);
    await show(t, c);
    await c.play();
    await until(t, 'plays', () => c.playing && c.started);
    await c.seekTo(const Duration(milliseconds: 5000));
    await until(t, 'near the end', () => c.position.inMilliseconds > 5300);
    await until(t, 'from the start', () => c.position.inMilliseconds < 2000 && c.playing);
    await t.pump(const Duration(milliseconds: 500));
    expect(c.started, isTrue);
    expect((await screen(t)).$1, 'red');
  });

  testWidgets('a video stored on its side stands upright', (t) async {
    final c = ModestVideoController(url: await file('turned.mp4'), filter: filter);
    addTearDown(c.dispose);
    await show(t, c);
    await c.play();
    await until(t, 'plays', () => c.playing && c.position.inMilliseconds > 300);
    expect(c.aspectRatio, closeTo(240 / 320, 0.01));
    expect(await screen(t), ('red', 'white'));
    // The model sees it upright too.
    expect([
      for (final (x, y) in [(10, 10), (150, 10), (10, 150)]) Eyes.colour(eyes.seen.first, x, y)
    ], [
      'white',
      'red',
      'red'
    ]);
  });

  testWidgets('prepared from a server through 127.0.0.1: the first picture is there before play', (t) async {
    final bytes = (await rootBundle.load('test_videos/plain.mp4')).buffer.asUint8List();
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    server.listen((r) async {
      final range = RegExp(r'bytes=(\d+)-(\d*)').firstMatch(r.headers.value('range') ?? '');
      final from = int.parse(range?[1] ?? '0');
      final to = ((int.tryParse(range?[2] ?? '') ?? bytes.length - 1) + 1).clamp(0, bytes.length);
      r.response
        ..statusCode = range == null ? 200 : 206
        ..contentLength = to - from
        ..headers.set('content-type', 'video/mp4');
      if (range != null) r.response.headers.set('content-range', 'bytes $from-${to - 1}/${bytes.length}');
      if (r.method != 'HEAD') r.response.add(bytes.sublist(from, to));
      await r.response.close();
    });
    final starts = <ModestVideoStart>[];
    final c = ModestVideoController(
      url: 'http://127.0.0.1:${server.port}/v.mp4',
      filter: filter,
      shareDownload: true,
      onStart: starts.add,
    );
    addTearDown(c.dispose);
    await show(t, c);
    await c.prepare(download: true);
    expect(eyes.middles.toSet(), {'red'});
    await t.pump(const Duration(milliseconds: 700));
    final ahead = eyes.seen.length;
    expect(ahead, lessThan(6)); // a little ahead, and it does not play
    await t.pump(const Duration(milliseconds: 500));
    expect(eyes.seen, hasLength(ahead));
    unawaited(c.play());
    await until(t, 'starts', () => starts.isNotEmpty);
    debugPrint('prepared start ${starts.single.total.inMilliseconds} ms');
    expect(starts.single.prepared, isTrue);
    expect((await screen(t)).$1, 'red');
  });

  testWidgets('the sampler gets whole frames, upright', (t) async {
    for (final (name, w, h) in [('plain.mp4', 320, 240), ('turned.mp4', 240, 320)]) {
      final pictures = <Uint8List>[];
      final asked = <Duration>[]; // the first checked frame need not be the one at zero
      final c = ModestVideoController(
        url: await file(name),
        filter: filter,
        sampler: (at, _) {
          asked.add(at);
          return asked.length == 1 ? pictures.add : null;
        },
      );
      await show(t, c);
      unawaited(c.play());
      await until(t, 'the sampler is asked about $name', () => asked.isNotEmpty);
      await until(t, 'a picture of $name (frame at ${asked.first})', () => pictures.isNotEmpty);
      expect(pictures.first.take(2), [0xFF, 0xD8]);
      final codec = await instantiateImageCodec(pictures.first);
      final image = (await codec.getNextFrame()).image;
      expect((image.width, image.height), (w, h));
      final data = (await image.toByteData())!.buffer.asUint8List();
      String at(int x, int y) {
        final i = (y * w + x) * 4;
        return Eyes.colour(Uint8List(160 * 160 * 4)..setRange(0, 4, data, i), 0, 0);
      }

      expect([at(w ~/ 2, h ~/ 2), at(10, 10), at(w - 10, 10), at(10, h - 10)], ['red', 'white', 'red', 'red']);
      await until(t, 'plays on', () => c.playing && player(c).drawn > 5);
      await t.pumpWidget(const SizedBox());
      c.dispose();
    }
  });

  testWidgets('something that is no video fails', (t) async {
    final f = File('${Directory.systemTemp.path}/no.mp4')..writeAsStringSync('no video');
    final failures = <ModestVideoFailure>[];
    final c = ModestVideoController(url: f.path, filter: filter, onFailure: failures.add);
    addTearDown(c.dispose);
    await c.play();
    expect(c.phase, ModestVideoPhase.failed);
    expect(failures.single.reason, ModestVideoFailReason.open);
  });
}
