import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:modesty/modesty.dart';

import 'support.dart';

void main() {
  group('model pin', () {
    Uint8List file(String asset) => File(asset.replaceFirst('packages/modesty/', '')).readAsBytesSync();

    test('the bundled files match their pins', () {
      expect(ModestyModel.matchesPin(file(ModestyModel.frontAsset), ModestyModel.frontSha256), isTrue);
      expect(ModestyModel.matchesPin(file(ModestyModel.backAsset), ModestyModel.backSha256), isTrue);
      expect(ModestyModel.id, hasLength(16));
    });

    test('one changed byte fails the pin', () {
      final bytes = file(ModestyModel.backAsset);
      bytes[bytes.length ~/ 2] ^= 1;
      expect(ModestyModel.matchesPin(bytes, ModestyModel.backSha256), isFalse);
    });

    test('a pin mismatch is permanent and obscures by default', () async {
      var starts = 0;
      final events = <ModestyEvent>[];
      final f = fakeFilter(
        images: {'a': image(0.1)},
        events: events,
        start: () async {
          starts++;
          throw const ModestyModelException('pin_mismatch', 'bad');
        },
      );
      final r = await f.check('a');
      expect(r!.obscured, isTrue);
      expect(r.source, ModestySource.failure);
      expect(r.error, 'pin_mismatch');
      expect(f.modelError, 'pin_mismatch');
      expect(events.map((e) => e.type), contains(ModestyEventType.modelFailed));
      await f.check('b', bytes: image(0.1));
      expect(starts, 1, reason: 'a wrong file is never retried');
    });
  });

  group('verdicts', () {
    test('threshold is inclusive', () async {
      final f = fakeFilter();
      // The fake scores whole hundredths, so test the rule on the cache path.
      f.cache.remember('at', null, ModestyModel.defaultThreshold);
      f.cache.remember('below', null, ModestyModel.defaultThreshold - 1e-9);
      expect(f.peek('at')!.obscured, isTrue);
      expect(f.peek('below')!.obscured, isFalse);
    });

    test('safe and obscured from the model, then from the cache', () async {
      final rt = FakeRuntime();
      final events = <ModestyEvent>[];
      final f = fakeFilter(runtime: rt, events: events, images: {'ok': image(0.2), 'bad': image(0.9)});
      expect(f.peek('ok'), isNull);
      final ok = await f.check('ok');
      final bad = await f.check('bad');
      expect(ok!.verdict, ModestyVerdict.safe);
      expect(ok.source, ModestySource.model);
      expect(ok.score, closeTo(0.2, 1e-9));
      expect(bad!.obscured, isTrue);
      expect(f.peek('ok')!.source, ModestySource.cache);
      await f.check('ok');
      expect(rt.runs, 2);
      final scored = events.where((e) => e.type == ModestyEventType.scored).toList();
      expect(scored, hasLength(2));
      expect(scored.first.inferenceMicros, 1000);
      expect(events.last.type, ModestyEventType.cacheHit);
    });

    test('same key at once is scored once', () async {
      final rt = FakeRuntime()..gate = Completer();
      final f = fakeFilter(runtime: rt, images: {'a': image(0.3)});
      final both = Future.wait([f.check('a'), f.check('a')]);
      await Future<void>.delayed(Duration.zero);
      rt.gate!.complete();
      final r = await both;
      expect(r[0]!.score, r[1]!.score);
      expect(rt.runs, 1);
    });

    test('disabled filter shows everything', () async {
      final f = fakeFilter(images: {'bad': image(0.9)})..enabled = false;
      expect((await f.check('bad'))!.verdict, ModestyVerdict.safe);
      expect(f.peek('bad')!.source, ModestySource.disabled);
    });
  });

  group('failures', () {
    test('undecodable image: obscure by default, show when asked', () async {
      final obscure = fakeFilter(images: {'x': Uint8List(0)});
      final show = fakeFilter(images: {'x': Uint8List(0)}, onFailure: ModestyFailurePolicy.show);
      final a = await obscure.check('x');
      final b = await show.check('x');
      expect(a!.obscured, isTrue);
      expect(a.error, 'decode_failed');
      expect(b!.obscured, isFalse);
      expect(b.source, ModestySource.failure);
    });

    test('fetch and inference failures are reported and not cached as scores', () async {
      final events = <ModestyEvent>[];
      final f = fakeFilter(images: {'boom': Uint8List.fromList([255])}, events: events);
      expect((await f.check('missing'))!.error, 'fetch_failed');
      expect((await f.check('boom'))!.error, 'inference_failed');
      expect(f.cache.exact('boom'), isNull);
      expect(events.where((e) => e.type == ModestyEventType.failed), hasLength(2));
      // Failures are remembered for a while so a scroll does not retry them.
      expect(f.peek('boom')!.source, ModestySource.failure);
    });

    test('model that fails to load is retried later, not on every image', () async {
      var starts = 0;
      final f = fakeFilter(
        images: {'a': image(0.1), 'b': image(0.1)},
        start: () async {
          starts++;
          throw const ModestyModelException('load_failed', 'no');
        },
      );
      expect((await f.check('a'))!.obscured, isTrue);
      expect((await f.check('b'))!.error, 'load_failed');
      expect(starts, 1);
    });
  });

  group('variants', () {
    String? group(String k) => k.split('@').first;

    test('an obscured size obscures the other sizes; a safe one does not approve them', () async {
      final rt = FakeRuntime();
      final f = fakeFilter(
        runtime: rt,
        variantKeyOf: group,
        images: {'p@400': image(0.9), 'p@800': image(0.1), 'q@400': image(0.1), 'q@800': image(0.1)},
      );
      await f.check('p@400');
      final big = f.peek('p@800');
      expect(big!.obscured, isTrue);
      expect(big.source, ModestySource.variant);

      await f.check('q@400');
      expect(f.peek('q@800'), isNull, reason: 'safe never crosses sizes');
      expect((await f.check('q@800'))!.obscured, isFalse);
      expect(rt.runs, 3);
    });

    test('alicdnVariantKey groups sizes of one photo only', () {
      const base = 'https://cbu01.alicdn.com/img/ibank/O1CN01abc_!!123-0-cib.jpg';
      final k = alicdnVariantKey(base);
      expect(k, 'cbu01.alicdn.com/img/ibank/O1CN01abc_!!123-0-cib.jpg');
      expect(alicdnVariantKey('${base}_400x400.jpg'), k);
      expect(alicdnVariantKey('${base}_400x400q90.jpg_.webp'), k);
      expect(alicdnVariantKey('${base}_.webp?x=1#y'), k);
      expect(alicdnVariantKey('http://cbu01.alicdn.com/img/ibank/O1CN01abc_!!123-0-cib.jpg_800x800.jpg'), k);
      expect(alicdnVariantKey('https://cbu01.alicdn.com/img/ibank/O1CN01other.jpg'), isNot(k));
      expect(alicdnVariantKey('https://evil.com/a.jpg_400x400.jpg'), isNull);
      expect(alicdnVariantKey('https://alicdn.com.evil.com/a.jpg'), isNull);
      expect(alicdnVariantKey('not a url'), isNull);
    });
  });

  group('area', () {
    final top = areaOf((x, y) => y < 10), left = areaOf((x, y) => x < 10);

    test('comes with an obscured answer, from the model, the cache and another size', () async {
      final f = fakeFilter(
        runtime: FakeRuntime()..area = top,
        variantKeyOf: (k) => k.split('@').first,
        images: {'p@400': image(0.9), 'ok': image(0.1)},
      );
      expect((await f.check('p@400'))!.area, top);
      expect(f.peek('p@400')!.area, top);
      expect(f.peek('p@800')!.area, top);
      expect((await f.check('ok'))!.area, isNull);
      expect(f.cache.exactArea('ok'), isNull, reason: 'a harmless picture needs none');
    });

    test('no point at the line: no area, so the whole picture is obscured', () {
      expect(ModestyArea.fromMap(List.filled(1600, 0.149)), isNull);
      expect(ModestyArea.fromMap(List.filled(1600, 0.15))!.share, 1);
      expect(() => ModestyArea.fromMap(List.filled(1600, double.nan)), throwsArgumentError);
      expect(() => ModestyArea.fromMap([1]), throwsArgumentError);
    });

    test('a damaged area is no area', () {
      expect(ModestyArea.decode(top.encode()), top);
      for (final bad in [null, 3, '', 'AAAA', '!', '${'A' * 266}==']) {
        expect(ModestyArea.decode(bad), isNull);
      }
    });

    test('inside the area nothing shows through, far outside everything does', () {
      final n = ModestyArea.size * 4;
      for (final a in [top, left, top | left]) {
        final soft = a.soft();
        for (var y = 0; y < n; y++) {
          for (var x = 0; x < n; x++) {
            if (a.at(x ~/ 4, y ~/ 4)) expect(soft[y * n + x], 255);
          }
        }
      }
      expect(top.soft()[n * n - 1], 0);
    });
  });

  group('cache', () {
    test('keeps areas with their scores, and drops them with them', () async {
      final store = _MemoryStore(), a = areaOf((x, y) => x == y);
      await (ModestyCache(modelId: 'm', store: store)
            ..remember('k', 'g', 0.7, area: a)
            ..remember('k2', 'g', 0.5))
          .flush();
      final c = ModestyCache(modelId: 'm', store: store, maxEntries: 2);
      await c.load();
      expect(c.exactArea('k'), a);
      expect(c.variantArea('g'), a, reason: 'the area of the highest score');
      c
        ..remember('k3', null, 0.1)
        ..remember('k4', null, 0.1);
      expect(c.exactArea('k'), isNull);
      c.remember('g2', 'g', 0.9);
      expect(c.variantArea('g'), isNull, reason: 'the higher score has no area');
    });

    test('persists scores for the same model only', () async {
      final store = _MemoryStore();
      final a = ModestyCache(modelId: 'm1', store: store)..remember('k', 'g', 0.7);
      await a.flush();
      final b = ModestyCache(modelId: 'm1', store: store);
      await b.load();
      expect(b.exact('k'), 0.7);
      expect(b.variant('g'), 0.7);
      final c = ModestyCache(modelId: 'm2', store: store);
      await c.load();
      expect(c.exact('k'), isNull);
    });

    test('keeps the variant maximum and drops the least recently used', () {
      final c = ModestyCache(modelId: 'm', maxEntries: 2)
        ..remember('a', 'g', 0.9)
        ..remember('b', 'g', 0.1);
      expect(c.variant('g'), 0.9);
      c.exact('a'); // a is now newer than b
      c.remember('c', null, 0.2);
      expect(c.exact('b'), isNull);
      expect(c.exact('a'), 0.9);
      expect(c.length, 2);
    });

    test('a damaged file is ignored', () async {
      final c = ModestyCache(modelId: 'm', store: _MemoryStore('{not json'));
      await c.load();
      expect(c.length, 0);
    });

    test('file store round trip', () async {
      final dir = await Directory.systemTemp.createTemp('modesty');
      addTearDown(() => dir.delete(recursive: true));
      final store = FileModestyStore(File('${dir.path}/sub/v.json'));
      expect(await store.read(), isNull);
      await store.write('hello');
      expect(await store.read(), 'hello');
    });
  });
}

class _MemoryStore implements ModestyStore {
  _MemoryStore([this.data]);
  String? data;
  @override
  Future<String?> read() async => data;
  @override
  Future<void> write(String d) async => data = d;
}
