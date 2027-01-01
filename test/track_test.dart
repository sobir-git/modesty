import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:modesty/modesty.dart';
import 'package:modesty/src/track.dart';

import 'support.dart';

/// A picture with a light square at [x]; another [scene] has other stripes.
Uint8List _grey({int x = 10, int scene = 0}) => Uint8List.fromList([
      for (var v = 0; v < 40; v++)
        for (var u = 0; u < 40; u++)
          (u - x).abs() < 4 && (v - 20).abs() < 4 ? 250 : (scene == 0 ? u * 4 : (v ~/ 4).isEven ? 220 : 10),
    ]);

Float32List _map(bool Function(int x, int y) inside) => areaOf(inside).values;
bool _square(int u, int v, int x) => (u - x).abs() < 4 && (v - 20).abs() < 4;

void main() {
  late VideoTrack t;
  var at = 0;
  setUp(() {
    t = VideoTrack();
    at = 0;
  });
  void add(double? score, {int? part, int x = 10, int scene = 0, List<double>? view, Float32List? map}) {
    t.add(VideoCheck(
      at: Duration(milliseconds: at),
      grey: _grey(x: x, scene: scene),
      score: score,
      view: view,
      map: map ?? (part == null ? null : _map((u, v) => _square(u, v, part))),
    ));
    at += 125;
  }

  test('between two checks both ends are covered, wherever the person is in between', () {
    add(0.9, part: 10);
    add(0.9, part: 16, x: 16);
    final a = t.cover().area!;
    expect([a.at(10, 20), a.at(13, 20), a.at(16, 20)], [true, true, true]);
    expect([a.at(6, 20), a.at(20, 20), a.at(13, 14)], [false, false, false]); // no margin
  });

  test('a harmless check before a sensitive one of the same scene is covered too; of another scene only up to the cut',
      () {
    add(0.02);
    add(0.02);
    expect(t.cover().hide, isFalse);
    add(0.9, part: 10);
    expect(t.cover().area!.at(10, 20), isTrue);
    t.clear();
    add(0.9, part: 10);
    add(0.02, scene: 1);
    expect(t.cover().area!.at(10, 20), isTrue); // the cut is somewhere in between
    add(0.02, scene: 1);
    expect(t.cover().hide, isFalse); // nothing stays from before the cut
    expect(t.on, isFalse);
  });

  test('two doubtful checks in a row count, one alone does not', () {
    // A single photo needs 0.34.
    add(0.02);
    add(0.32, part: 10);
    expect(t.cover().hide, isFalse);
    expect(t.looksCloser(_grey()), isTrue); // the small part of the model may not end it now
    expect(t.looksCloser(_grey(scene: 1)), isFalse);
    add(0.32, part: 10);
    expect(t.cover().hide, isTrue);
  });

  test('a blur ends after a clearly harmless second', () {
    add(0.9, part: 10);
    for (var i = 0; i < 8; i++) {
      add(0.05, map: Float32List(1600)); // the first one still counts as doubtful, right after a sure one
      expect(t.on, isTrue, reason: '$i');
    }
    add(0.05, map: Float32List(1600));
    expect(t.on, isFalse);
  });

  test('a still picture keeps its blur when the model hesitates; a moving one does not', () {
    Float32List doubt(double edge, int x) => Float32List.fromList([
          for (var v = 0; v < 40; v++)
            for (var u = 0; u < 40; u++) _square(u, v, x) ? 0.9 : (_square(u, v, x + 1) ? edge : 0.001),
        ]);
    final seen = <ModestyArea?>{};
    for (var i = 0; i < 12; i++) {
      add(0.9, map: doubt(i.isEven ? 0.2 : 0.08, 10));
      if (i > 1) seen.add(t.cover().area);
    }
    expect(seen, hasLength(1));
    t.clear();
    add(0.9, part: 8, x: 8);
    for (var i = 0; i < 8; i++) {
      add(0.9, part: 28, x: 28);
    }
    expect(t.cover().area!.at(8, 20), isFalse);
  });

  test('what an enlarged view finds is laid at its place', () {
    add(0.02, map: Float32List(1600));
    add(0.95, view: [0.4, 0, 0.6, 1], map: _map((x, y) => x < 20 && y < 20));
    final a = t.cover(last: true).area!;
    // 0.4 to 0.7 of the width, 0 to 0.5 of the height
    expect([a.at(18, 5), a.at(26, 18)], [true, true]);
    expect([a.at(13, 5), a.at(30, 5), a.at(20, 22)], [false, false, false]);
  });

  test('nobody knows what is in it: everything is hidden, at both ends', () {
    add(0.02);
    t.add(VideoCheck(at: const Duration(milliseconds: 125), grey: _grey(), score: null, unknown: true));
    final c = t.cover();
    expect((c.hide, c.area), (true, null));
  });
}
