import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:modesty/modesty.dart';
import 'package:modesty/src/video_feed.dart';

import 'video_test.dart' show Rig;

void main() {
  test('two readers share one download; a jump goes to its place; the file goes with it', () async {
    final video = List<int>.generate(6 << 20, (i) => (i * 31 + (i >> 8)) & 255);
    final asked = <String>[];
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    server.listen((r) async {
      final range = r.headers.value('range')!;
      asked.add(range);
      final from = int.parse(RegExp(r'\d+').firstMatch(range)![0]!);
      r.response
        ..statusCode = 206
        ..contentLength = video.length - from
        ..headers.set('content-range', 'bytes $from-${video.length - 1}/${video.length}');
      try {
        for (var at = from; at < video.length; at += 65536) {
          r.response.add(video.sublist(at, (at + 65536).clamp(0, video.length)));
          await r.response.flush();
        }
        await r.response.close();
      } catch (_) {}
    });
    final feed = VideoFeed(Uri.parse('http://127.0.0.1:${server.port}/v'), const {});
    final url = Uri.parse(await feed.start());
    final client = HttpClient();
    addTearDown(client.close);
    Future<List<int>> read(int from, int to) async {
      final req = await client.getUrl(url);
      req.headers.set('range', 'bytes=$from-${to - 1}');
      final res = await req.close();
      expect(res.statusCode, 206);
      return [for (final c in await res.toList()) ...c];
    }

    final both = await Future.wait([read(0, 800000), read(1000, 700000)]);
    expect(both[0], video.sublist(0, 800000));
    expect(both[1], video.sublist(1000, 700000));
    expect(asked, ['bytes=0-']);

    expect(await read(5 << 20, (5 << 20) + 1000), video.sublist(5 << 20, (5 << 20) + 1000));
    expect(asked, ['bytes=0-', 'bytes=${5 << 20}-']);

    await feed.close();
    final gone = await (await client.getUrl(url)).close();
    expect(gone.statusCode, 404);
  }, timeout: const Timeout(Duration(seconds: 20)));

  // Here because it needs a real HTTP client, which widget tests do not have.
  test('prepare with download: the first picture is there and checked before play', () async {
    final asked = <String>[];
    var ready = false;
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    server.listen((r) async {
      asked.add('${r.method} ${r.headers.value('range')}');
      if (r.method == 'HEAD') {
        r.response.statusCode = ready ? 200 : 202;
        ready = true;
      } else {
        r.response
          ..statusCode = 206
          ..headers.set('content-range', 'bytes 0-9/5000000')
          ..add(List.filled(10, 1));
      }
      await r.response.close();
    });
    final rig = Rig();
    final c = rig.controller(url: 'http://127.0.0.1:${server.port}/v.mp4', shareDownload: true);
    addTearDown(c.dispose);
    await c.prepare(download: true);
    while (asked.length < 3) {
      await Future<void>.delayed(const Duration(milliseconds: 5)); // the fake player does not wait for the download
    }
    expect(asked.take(3), ['HEAD null', 'HEAD null', 'GET bytes=0-${ModestVideoController.aheadBytes - 1}']);
    final p = rig.players.single;
    expect(p.url, startsWith('http://127.0.0.1'));
    expect(p.decided, [(0, true)]);
    expect(p.isPlaying, isFalse);
    expect((c.phase, rig.results.length), (ModestVideoPhase.idle, 0));

    // Another product's page: only one video stays open.
    final rig2 = Rig();
    final c2 = rig2.controller(url: 'http://127.0.0.1:${server.port}/w.mp4', shareDownload: true);
    addTearDown(c2.dispose);
    await c2.prepare(download: true);
    expect(p.disposed, isTrue);

    await c2.play();
    final p2 = rig2.players.single;
    expect(p2.isPlaying, isTrue);
    expect(rig2.results, hasLength(1));
    p2.at(100);
    expect(rig2.starts.single.prepared, isTrue);
  });
}
