import 'dart:async';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:modesty/modesty.dart';

import 'support.dart';

const _cover = Key('cover');
const _view = Key('view');
const _url = 'https://v.example/a.mp4';

class FakePlayer extends ChangeNotifier implements ModestVideoPlayer {
  FakePlayer(this.path);
  final String path;
  bool initialized = false, disposed = false, looping = false;
  bool _playing = false;
  double volume = 1;
  Duration _position = Duration.zero;
  Object? failInit;

  @override
  Future<void> initialize() async {
    if (failInit != null) throw failInit!;
    initialized = true;
  }

  @override
  Duration get duration => const Duration(seconds: 10);
  @override
  Duration get position => _position;
  @override
  bool get isPlaying => _playing;
  @override
  bool get isBuffering => false;
  @override
  double get aspectRatio => 1;
  @override
  Future<void> play() async {
    _playing = true;
    notifyListeners();
  }

  @override
  Future<void> pause() async {
    _playing = false;
    notifyListeners();
  }

  @override
  Future<void> seekTo(Duration position) async {
    _position = position;
    notifyListeners();
  }

  @override
  Future<void> setVolume(double v) async => volume = v;
  @override
  Future<void> setLooping(bool l) async => looping = l;
  @override
  Widget buildView(BuildContext context) => const ColoredBox(key: _view, color: Colors.blue);
  @override
  Future<void> dispose() async {
    disposed = true;
    super.dispose();
  }
}

/// Frames by time: [scores] maps a frame's millisecond to its fake score;
/// missing times score 0.1 (safe). [fail] throws for every frame.
class FakeSampler implements ModestFrameSampler {
  FakeSampler({this.scores = const {}, this.fail = false});
  final Map<int, double> scores;
  final bool fail;
  final asked = <int>[];

  @override
  Future<Uint8List> frameAt(String path, Duration at) async {
    asked.add(at.inMilliseconds);
    if (fail) throw StateError('no frame');
    return image(scores[at.inMilliseconds] ?? 0.1);
  }
}

class Rig {
  Rig({Map<int, double> scores = const {}, bool failFrames = false, ModestyFilter? filter, this.failFetch})
      : sampler = FakeSampler(scores: scores, fail: failFrames),
        filter = filter ?? fakeFilter(runtime: FakeRuntime());
  final FakeSampler sampler;
  final ModestyFilter filter;
  Object? failFetch;
  int fetches = 0;
  final players = <FakePlayer>[];
  final results = <ModestyResult>[];
  Map<String, String>? headers;

  ModestVideoController controller({Map<String, String>? httpHeaders}) => ModestVideoController(
        url: _url,
        filter: filter,
        httpHeaders: httpHeaders,
        onResult: results.add,
        sampler: sampler,
        fetcher: (url, h) async {
          fetches++;
          headers = h;
          if (failFetch != null) throw failFetch!;
          return '/tmp/a.mp4';
        },
        playerFactory: (path) {
          final p = FakePlayer(path);
          players.add(p);
          return p;
        },
      );
}

Widget _app(ModestVideoController c) => MaterialApp(
      home: Center(
        child: SizedBox(
          width: 300,
          height: 300,
          child: ModestVideo(
            controller: c,
            coverBuilder: (_) => const ColoredBox(key: _cover, color: Colors.green),
          ),
        ),
      ),
    );

void main() {
  testWidgets('the cover shows before a tap and nothing is fetched', (t) async {
    final rig = Rig();
    final c = rig.controller();
    addTearDown(c.dispose);
    await t.pumpWidget(_app(c));
    await t.pump(const Duration(seconds: 1));
    expect(find.byKey(_cover), findsOneWidget);
    expect(find.byIcon(Icons.play_arrow_rounded), findsOneWidget);
    expect(find.byKey(_view), findsNothing);
    expect(rig.fetches, 0);
    expect(rig.players, isEmpty);
    expect(c.phase, ModestVideoPhase.idle);
  });

  testWidgets('clean frames: the video plays muted and loops', (t) async {
    final rig = Rig();
    final c = rig.controller();
    addTearDown(c.dispose);
    await t.pumpWidget(_app(c));
    await t.tap(find.byIcon(Icons.play_arrow_rounded));
    await t.pumpAndSettle();
    expect(c.phase, ModestVideoPhase.ready);
    expect(find.byKey(_view), findsOneWidget);
    expect(find.byKey(_cover), findsNothing);
    final p = rig.players.single;
    expect(p.isPlaying, isTrue);
    expect(p.volume, 0);
    expect(p.looping, isTrue);
    // The cover frame (a little after the start) and three more.
    expect(rig.sampler.asked, [500, 2500, 5000, 7500]);
    expect(rig.results.single.obscured, isFalse);
    expect(rig.headers!['User-Agent'], modestVideoUserAgent);
  });

  testWidgets('one flagged frame: obscured cover, the video never shows', (t) async {
    final rig = Rig(scores: {5000: 0.9});
    final c = rig.controller();
    addTearDown(c.dispose);
    await t.pumpWidget(_app(c));
    await t.tap(find.byIcon(Icons.play_arrow_rounded));
    await t.pumpAndSettle();
    expect(c.phase, ModestVideoPhase.obscured);
    expect(find.byKey(_view), findsNothing);
    expect(find.byType(ModestBlur), findsOneWidget);
    expect(find.byKey(_cover), findsOneWidget); // inside the blur
    expect(rig.players.single.disposed, isTrue);
    expect(rig.players.single.isPlaying, isFalse);
    expect(rig.sampler.asked, [500, 2500, 5000]); // stops at the first flag
    expect(rig.results.single.obscured, isTrue);
    expect(find.bySemanticsLabel('Hidden video'), findsOneWidget);
    // Play does nothing now.
    await c.play();
    expect(rig.fetches, 1);
  });

  testWidgets('frames that cannot be taken follow the failure policy (obscure)', (t) async {
    final rig = Rig(failFrames: true);
    final c = rig.controller();
    addTearDown(c.dispose);
    await t.pumpWidget(_app(c));
    await t.tap(find.byIcon(Icons.play_arrow_rounded));
    await t.pumpAndSettle();
    expect(c.phase, ModestVideoPhase.obscured);
    expect(c.result!.source, ModestySource.failure);
    expect(find.byKey(_view), findsNothing);
  });

  testWidgets('frames that cannot be taken play under ModestyFailurePolicy.show', (t) async {
    final rig = Rig(failFrames: true, filter: fakeFilter(onFailure: ModestyFailurePolicy.show));
    final c = rig.controller();
    addTearDown(c.dispose);
    await t.pumpWidget(_app(c));
    await t.tap(find.byIcon(Icons.play_arrow_rounded));
    await t.pumpAndSettle();
    expect(c.phase, ModestVideoPhase.ready);
    expect(find.byKey(_view), findsOneWidget);
  });

  testWidgets('cached verdicts: safe frames are not sampled again, a flagged video is not fetched again', (t) async {
    final runtime = FakeRuntime();
    final safe = Rig(filter: fakeFilter(runtime: runtime));
    final c1 = safe.controller();
    await c1.play();
    expect(runtime.runs, 4);
    c1.dispose();
    final again = Rig(filter: safe.filter);
    final c2 = again.controller();
    await c2.play();
    expect(again.sampler.asked, isEmpty);
    expect(runtime.runs, 4);
    expect(c2.phase, ModestVideoPhase.ready);
    expect(again.fetches, 1); // it still has to be downloaded to play
    c2.dispose();

    final bad = Rig(scores: {500: 0.9});
    final c3 = bad.controller();
    await c3.play();
    expect(c3.phase, ModestVideoPhase.obscured);
    c3.dispose();
    final badAgain = Rig(filter: bad.filter);
    final c4 = badAgain.controller();
    await c4.play();
    expect(c4.phase, ModestVideoPhase.obscured);
    expect(badAgain.fetches, 0);
    expect(badAgain.results.single.source, ModestySource.cache);
    c4.dispose();
  });

  testWidgets('mute is on by default and toggles; pause from outside', (t) async {
    final rig = Rig();
    final c = rig.controller();
    addTearDown(c.dispose);
    await t.pumpWidget(_app(c));
    await t.tap(find.byIcon(Icons.play_arrow_rounded));
    await t.pumpAndSettle();
    expect(find.byIcon(Icons.volume_off_rounded), findsOneWidget);
    await t.tap(find.byIcon(Icons.volume_off_rounded));
    await t.pump();
    expect(rig.players.single.volume, 1);
    expect(c.muted, isFalse);
    expect(find.byIcon(Icons.volume_up_rounded), findsOneWidget);
    await c.pause();
    await t.pump();
    expect(c.playing, isFalse);
    expect(find.byIcon(Icons.play_arrow_rounded), findsOneWidget);
    // Tapping the video resumes.
    await t.tap(find.byKey(_view), warnIfMissed: false);
    await t.pump();
    expect(c.playing, isTrue);
  });

  testWidgets('a failed download can be retried', (t) async {
    final rig = Rig(failFetch: StateError('offline'));
    final c = rig.controller();
    addTearDown(c.dispose);
    await t.pumpWidget(_app(c));
    await t.tap(find.byIcon(Icons.play_arrow_rounded));
    await t.pumpAndSettle();
    expect(c.phase, ModestVideoPhase.failed);
    expect(c.error, isA<StateError>());
    expect(find.byKey(_cover), findsOneWidget);
    rig.failFetch = null;
    await t.tap(find.byIcon(Icons.refresh_rounded));
    await t.pumpAndSettle();
    expect(c.phase, ModestVideoPhase.ready);
    expect(rig.fetches, 2);
  });

  testWidgets('own controls and loading: the status carries state and actions', (t) async {
    final rig = Rig();
    final c = rig.controller(httpHeaders: {'user-agent': 'mine', 'Referer': 'r'});
    addTearDown(c.dispose);
    ModestVideoStatus? last;
    var fullscreen = 0;
    await t.pumpWidget(MaterialApp(
      home: SizedBox(
        width: 300,
        height: 300,
        child: ModestVideo(
          controller: c,
          coverBuilder: (_) => const SizedBox(key: _cover),
          loadingBuilder: (_) => const SizedBox(),
          onFullscreen: () => fullscreen++,
          controlsBuilder: (_, s) {
            last = s;
            return const SizedBox();
          },
        ),
      ),
    ));
    expect(last!.phase, ModestVideoPhase.idle);
    expect(find.byType(Icon), findsNothing);
    last!.togglePlay();
    await t.pumpAndSettle();
    expect(last!.phase, ModestVideoPhase.ready);
    expect(last!.playing, isTrue);
    expect(last!.muted, isTrue);
    expect(last!.duration, const Duration(seconds: 10));
    last!.seek(const Duration(seconds: 5));
    await t.pump();
    expect(last!.progress, 0.5);
    last!.fullscreen!();
    expect(fullscreen, 1);
    expect(rig.headers!['user-agent'], 'mine');
    expect(rig.headers!.containsKey('User-Agent'), isFalse);
  });

  testWidgets('one controller in two places (inline and full screen)', (t) async {
    final rig = Rig();
    final c = rig.controller();
    addTearDown(c.dispose);
    await c.play();
    await t.pumpWidget(_app(c));
    expect(find.byKey(_view), findsOneWidget);
    await t.pumpWidget(MaterialApp(home: ModestVideo(controller: c, coverBuilder: (_) => const SizedBox())));
    expect(find.byKey(_view), findsOneWidget);
    expect(c.playing, isTrue);
    expect(rig.players, hasLength(1));
  });

  testWidgets('disposing while loading stops quietly', (t) async {
    final gate = Completer<String>();
    final players = <FakePlayer>[];
    final c = ModestVideoController(
      url: _url,
      filter: fakeFilter(),
      fetcher: (_, _) => gate.future,
      sampler: FakeSampler(),
      playerFactory: (p) => (FakePlayer(p)..let(players.add)),
    );
    final done = c.play();
    c.dispose();
    gate.complete('/tmp/a.mp4');
    await done;
    expect(players, isEmpty);
  });
}

extension<T> on T {
  T let(void Function(T) f) {
    f(this);
    return this;
  }
}
