import 'dart:async';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:modesty/modesty.dart';

import 'support.dart';

const _cover = Key('cover');
const _view = Key('view');
const _url = 'https://v.example/a.mp4';

/// The first frame comes with [initialize], the others from [FakePlayer.frame].
class FakePlayer extends ChangeNotifier implements ModestVideoPlayer {
  FakePlayer(this.rig, this.url, this.headers);
  final Rig rig;
  final String url;
  final Map<String, String> headers;
  bool disposed = false, looping = false;
  bool _playing = false, _shown = false;
  double volume = 1;
  Duration _position = Duration.zero;
  Object? _error;

  /// The answers, by the frame's millisecond.
  final decided = <(int, bool)>[];

  /// The parts to blur that came with each answer.
  final blurred = <ModestyArea?>[];

  /// Like the platform player: a seek lands later than it is asked for.
  bool slowSeek = false;

  @override
  ValueChanged<ModestVideoFrame>? onFrame;

  @override
  Future<void> initialize() async {
    if (rig.failOpen != null) throw rig.failOpen!;
    if (!rig.noFrames) frame(0);
  }

  void frame(int ms) => onFrame?.call(
        ModestVideoFrame(Duration(milliseconds: ms), image(rig.scores[ms] ?? 0.1), (show, [blur]) {
          decided.add((ms, show));
          blurred.add(blur);
          if (show) _shown = true;
          if (!disposed) notifyListeners();
        }, copy: () async {
          copied.add((ms, decided.length));
          return Uint8List.fromList([ms ~/ 250]);
        }),
      );

  /// The frames asked for as a picture, and how many were decided before.
  final copied = <(int, int)>[];

  void breaks(Object error) {
    _error = error;
    _playing = false;
    notifyListeners();
  }

  @override
  bool get shown => _shown;
  @override
  Object? get error => _error;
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
    // The platform reports a stale value (still stopped at the end) first.
    if (slowSeek) notifyListeners();
    _playing = true;
    notifyListeners();
  }

  @override
  Future<void> pause() async {
    _playing = false;
    notifyListeners();
  }

  /// Playback got to [ms].
  void at(int ms) {
    _position = Duration(milliseconds: ms);
    notifyListeners();
  }

  /// The video reached its end (the platform player stops there).
  void end() {
    _position = duration;
    _playing = false;
    notifyListeners();
  }

  @override
  Future<void> seekTo(Duration position) async {
    if (slowSeek) await Future<void>.delayed(const Duration(milliseconds: 50));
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

class Rig {
  Rig({this.scores = const {}, this.noFrames = false, this.failOpen, FakeRuntime? runtime, ModestyFilter? filter})
      : runtime = runtime ?? FakeRuntime() {
    this.filter = filter ?? fakeFilter(runtime: this.runtime);
  }

  /// A frame's score by its millisecond (others: 0.1, safe). 2.55: the model
  /// fails on it.
  final Map<int, double> scores;
  final FakeRuntime runtime;
  late final ModestyFilter filter;
  bool noFrames;
  Object? failOpen;

  final players = <FakePlayer>[];
  final results = <ModestyResult>[];
  final starts = <ModestVideoStart>[];
  final failures = <ModestVideoFailure>[];

  ModestVideoController controller({
    String url = _url,
    Map<String, String>? httpHeaders,
    bool looping = false,
    bool shareDownload = false,
  }) =>
      ModestVideoController(
        url: url,
        shareDownload: shareDownload,
        filter: filter,
        httpHeaders: httpHeaders,
        looping: looping,
        onResult: results.add,
        onStart: starts.add,
        onFailure: failures.add,
        playerFactory: (url, h) {
          final p = FakePlayer(this, url, h);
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
  testWidgets('the cover shows before a tap and nothing is opened', (t) async {
    final rig = Rig();
    final c = rig.controller();
    addTearDown(c.dispose);
    await t.pumpWidget(_app(c));
    await t.pump(const Duration(seconds: 1));
    expect(find.byKey(_cover), findsOneWidget);
    expect(find.byIcon(Icons.play_arrow_rounded), findsOneWidget);
    expect(find.byKey(_view), findsNothing);
    expect(rig.players, isEmpty);
    expect(c.phase, ModestVideoPhase.idle);
  });

  testWidgets('nothing shows before the first frame is checked; then it plays', (t) async {
    final gate = Completer<void>();
    final rig = Rig(runtime: FakeRuntime()..gate = gate);
    final c = rig.controller();
    addTearDown(c.dispose);
    await t.pumpWidget(_app(c));
    await t.tap(find.byIcon(Icons.play_arrow_rounded));
    await t.pump(const Duration(seconds: 1));
    final p = rig.players.single;
    expect(p.isPlaying, isTrue); // asked for at once: the player itself holds the frame
    expect(p.decided, isEmpty);
    expect(c.phase, ModestVideoPhase.loading);
    expect(find.byKey(_view), findsNothing);
    gate.complete();
    await t.pumpAndSettle();
    expect(p.decided, [(0, true)]);
    expect(find.byKey(_view), findsOneWidget);
    expect(find.byKey(_cover), findsNothing);
    expect((p.url, p.volume, p.looping), (_url, 0, false));
    expect(p.headers['User-Agent'], modestVideoUserAgent);
    expect(rig.starts, isEmpty);
    p.at(100);
    expect(rig.starts.single.prepared, isFalse);
    expect(rig.starts.single.frame, isNotNull);
    expect(rig.results.single.obscured, isFalse);
  });

  testWidgets('a sensitive first frame: it plays on under the blurred cover until it is safe again', (t) async {
    final rig = Rig(scores: {0: 0.9});
    final c = rig.controller();
    addTearDown(c.dispose);
    await t.pumpWidget(_app(c));
    await t.tap(find.byIcon(Icons.play_arrow_rounded));
    await t.pumpAndSettle();
    final p = rig.players.single;
    expect(p.isPlaying, isTrue);
    expect(p.decided, [(0, false)]);
    expect(c.obscured, isTrue);
    expect(find.byType(ModestBlur), findsOneWidget);
    expect(find.byKey(_cover), findsOneWidget); // inside the blur
    expect(find.bySemanticsLabel('Hidden video'), findsOneWidget);
    expect(rig.results.single.obscured, isTrue);
    for (final ms in [250, 500, 1000]) {
      p.frame(ms);
      await t.pumpAndSettle();
      expect(c.obscured, isTrue); // one scene: it may come back
    }
    p.frame(1250);
    await t.pumpAndSettle();
    expect(find.byKey(_view), findsOneWidget);
    expect(find.byType(ModestBlur), findsNothing);
  });

  testWidgets('sensitive later frames: only their part is blurred, without a flash between two of them', (t) async {
    final rig = Rig(scores: {1000: 0.9, 1500: 0.9});
    final c = rig.controller();
    addTearDown(c.dispose);
    await t.pumpWidget(_app(c));
    await c.play();
    final p = rig.players.single;
    for (final (ms, blurred) in [
      (250, false),
      (1000, true),
      (1250, true),
      (1500, true),
      (1750, true),
      (2500, true),
      (2750, false),
    ]) {
      p.frame(ms);
      await t.pumpAndSettle();
      expect(find.byType(ModestBlur), blurred ? findsOneWidget : findsNothing, reason: '$ms ms');
      expect(p.isPlaying, isTrue);
    }
    expect(p.decided.where((d) => !d.$2).map((d) => d.$1), [1000, 1250, 1500, 1750, 2500]);
    expect(rig.results.map((r) => r.obscured), [false, true]);
    expect((c.checks.frames, c.checks.flagged), (8, 5));
  });

  testWidgets('known parts are blurred in the picture, without a margin, until the scene is harmless for a second',
      (t) async {
    final runtime = FakeRuntime();
    final rig = Rig(scores: {125: 0.9, 250: 0.9, 1000: 0.9, 1125: 0.9}, runtime: runtime);
    final c = rig.controller();
    addTearDown(c.dispose);
    await t.pumpWidget(_app(c));
    await c.play();
    final p = rig.players.single;
    Future<void> check(int ms, int? x) async {
      runtime.area = x == null ? null : areaOf((u, v) => u == x && v == 20);
      p.frame(ms);
      await t.pumpAndSettle();
      expect(p.decided.last, (ms, !c.obscured), reason: '$ms ms');
      expect(find.byType(ModestBlur), c.obscured ? findsOneWidget : findsNothing, reason: '$ms ms');
    }

    await check(125, 10);
    expect(p.blurred.last, areaOf((x, y) => x == 10 && y == 20));
    await check(250, 12); // it moved
    final both = areaOf((x, y) => (x == 10 || x == 12) && y == 20);
    expect(p.blurred.last, both);
    expect((c.partly, c.obscured), (true, false));
    await check(750, null); // safe, but the scene goes on
    expect((c.partly, c.obscured), (true, false));
    await check(1000, 30); // not where it was long before
    expect(p.blurred.last!.at(30, 20), isTrue);
    await check(1125, null); // nobody knows where: everything
    expect((c.partly, c.obscured), (false, true));
    await check(1250, null);
    await check(2250, null);
    expect((c.partly, c.obscured), (false, false));
    expect((c.checks.flagged, c.checks.partly), (6, 5));
  });

  test('a player that works ahead: the answer waits for the next check, and covers what that one finds', () async {
    final rig = Rig(scores: {125: 0.9}, runtime: FakeRuntime()..area = areaOf((x, y) => x == 7 && y == 7));
    final c = rig.controller();
    addTearDown(c.dispose);
    unawaited(c.play());
    await pumpEventQueue();
    final p = rig.players.single;
    final told = <(int, ModestyArea?)>[];
    final due = <int, Completer<void>>{};
    void ahead(int ms, double score) => p.onFrame!(ModestVideoFrame(
          Duration(milliseconds: ms),
          image(score),
          (show, [blur]) => told.add((ms, blur)),
          due: (due[ms] = Completer<void>()).future,
        ));
    ahead(250, 0.05);
    await pumpEventQueue();
    expect(told, isEmpty);
    ahead(375, 0.9);
    await pumpEventQueue();
    expect(told, [(250, areaOf((x, y) => x == 7 && y == 7))]); // safe itself
    due[375]!.complete(); // the player cannot wait
    await pumpEventQueue();
    expect(told.map((d) => d.$1), [250, 375]);
    ahead(500, 0.05);
    due[375 + 125]!.complete();
    await pumpEventQueue();
    expect(told.map((d) => d.$1), [250, 375, 500]); // each one once
  });

  test('the sampler is asked about each new frame, and gets only the pictures it wants, asked for before the verdict',
      () async {
    final rig = Rig(scores: {250: 0.9});
    final asked = <(int, bool)>[], got = <int>[];
    final c = ModestVideoController(
      url: 'https://x.test/v.mp4',
      filter: rig.filter,
      playerFactory: (url, headers) {
        final p = FakePlayer(rig, url, headers);
        rig.players.add(p);
        return p;
      },
      sampler: (at, r) {
        asked.add((at.inMilliseconds, r.obscured));
        return r.obscured ? (jpeg) => got.add(jpeg.single) : null;
      },
    );
    addTearDown(c.dispose);
    await c.play();
    final p = rig.players.single;
    p.frame(250);
    await pumpEventQueue();
    p.frame(250); // the same place again
    await pumpEventQueue();
    expect(asked, [(0, false), (250, true)]);
    expect(p.copied, [(250, 1)]);
    expect(got, [1]);
  });

  testWidgets('after a jump one safe frame is enough, and a late verdict about the old place does not count',
      (t) async {
    final rig = Rig(scores: {1000: 0.9, 1250: 0.9});
    final c = rig.controller();
    addTearDown(c.dispose);
    await c.play();
    final p = rig.players.single;
    p.frame(1000);
    await t.pump();
    expect(c.obscured, isTrue);
    final gate = rig.runtime.gate = Completer<void>();
    p.frame(1250);
    await c.seekTo(const Duration(seconds: 5));
    expect(c.obscured, isTrue); // until the new place is checked
    rig.runtime.gate = null;
    p.frame(5000);
    await t.pump();
    expect(c.obscured, isFalse);
    gate.complete();
    await t.pump();
    expect(c.obscured, isFalse);
  });

  testWidgets('a part that plays again is not checked again', (t) async {
    final rig = Rig(scores: {0: 0.9});
    final c = rig.controller(looping: true);
    addTearDown(c.dispose);
    await c.play();
    rig.players.single.frame(0);
    await t.pump();
    expect(rig.runtime.runs, 1);
    expect(rig.players.single.decided, [(0, false), (0, false)]);
  });

  testWidgets('checks that take long are counted: the picture stood still for them', (t) async {
    final rig = Rig();
    final c = rig.controller();
    addTearDown(c.dispose);
    await c.play();
    final gate = rig.runtime.gate = Completer<void>();
    rig.players.single.frame(250);
    await t.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 150)));
    expect(rig.players.single.decided, hasLength(1));
    gate.complete();
    await t.pump();
    expect(c.checks.late, greaterThan(Duration.zero));
    expect(c.checks.late, lessThan(const Duration(seconds: 1)));
  });

  testWidgets('a pause while it opens: it does not start, and counts as left', (t) async {
    final rig = Rig(runtime: FakeRuntime()..gate = Completer<void>());
    final c = rig.controller();
    addTearDown(c.dispose);
    final done = c.play();
    await t.pump();
    await c.pause();
    rig.runtime.gate!.complete();
    await t.pumpAndSettle();
    await done;
    expect(rig.failures.single.reason, ModestVideoFailReason.left);
    expect(rig.players.single.isPlaying, isFalse);
    expect(c.started, isFalse);
    await c.play();
    expect(c.playing, isTrue);
  });

  testWidgets('a video that opens but gives no picture fails: nothing shows, play retries', (t) async {
    final rig = Rig(noFrames: true);
    final c = rig.controller();
    addTearDown(c.dispose);
    await t.pumpWidget(_app(c));
    await t.tap(find.byIcon(Icons.play_arrow_rounded));
    await t.pump(const Duration(seconds: 31));
    await t.pump();
    expect(c.phase, ModestVideoPhase.failed);
    expect(c.error, isA<TimeoutException>());
    expect(rig.failures.single.reason, ModestVideoFailReason.check);
    expect(c.result, isNull);
    expect(rig.players.single.disposed, isTrue);
    expect(find.byKey(_view), findsNothing);
    expect(find.byIcon(Icons.refresh_rounded), findsOneWidget);
  });

  testWidgets('a video that breaks while it plays goes to failed', (t) async {
    final rig = Rig();
    final c = rig.controller();
    addTearDown(c.dispose);
    await c.play();
    rig.players.single.breaks(StateError('gone'));
    await t.pumpAndSettle();
    expect(c.phase, ModestVideoPhase.failed);
    expect(rig.players.single.disposed, isTrue);
    await c.play();
    expect(c.playing, isTrue);
  });

  testWidgets('a frame that the model cannot check follows the failure policy (obscure)', (t) async {
    final rig = Rig(scores: {0: 2.55});
    final c = rig.controller();
    addTearDown(c.dispose);
    await c.play();
    expect(c.obscured, isTrue);
    expect(c.result!.source, ModestySource.failure);
    expect(rig.players.single.decided, [(0, false)]);
  });

  testWidgets('... and shows under ModestyFailurePolicy.show', (t) async {
    final rig = Rig(
      scores: {0: 2.55},
      filter: fakeFilter(onFailure: ModestyFailurePolicy.show),
    );
    final c = rig.controller();
    addTearDown(c.dispose);
    await c.play();
    expect(c.obscured, isFalse);
    expect(rig.players.single.decided, [(0, true)]);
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
    expect(c.started, isTrue); // paused part-way: the picture stays
    expect(find.byKey(_view), findsOneWidget);
    expect(find.byIcon(Icons.play_arrow_rounded), findsOneWidget);
    // Tapping the video resumes.
    await t.tap(find.byKey(_view), warnIfMissed: false);
    await t.pump();
    expect(c.playing, isTrue);
  });

  testWidgets('at the end the cover comes back; play starts again from the start', (t) async {
    final rig = Rig();
    final c = rig.controller();
    addTearDown(c.dispose);
    await t.pumpWidget(_app(c));
    await t.tap(find.byIcon(Icons.play_arrow_rounded));
    await t.pumpAndSettle();
    final p = rig.players.single;
    p.end();
    await t.pump();
    expect(c.started, isFalse);
    expect(c.position, Duration.zero);
    expect(find.byKey(_cover), findsOneWidget);
    expect(find.byKey(_view), findsNothing);
    await t.tap(find.byIcon(Icons.play_arrow_rounded));
    await t.pump();
    expect(c.started, isTrue);
    expect(p.isPlaying, isTrue);
    expect(rig.players.length, 1);
  });

  testWidgets('play right after the end keeps the picture while the seek back is still on its way', (t) async {
    final rig = Rig();
    final c = rig.controller();
    addTearDown(c.dispose);
    await t.pumpWidget(_app(c));
    await c.play();
    await t.pumpAndSettle();
    final p = rig.players.single..slowSeek = true;
    p.end();
    expect(c.started, isFalse);
    await c.play(); // the position is still at the end
    await t.pump(const Duration(milliseconds: 100));
    expect(c.started, isTrue);
    expect(p.isPlaying, isTrue);
    expect(find.byKey(_view), findsOneWidget);
  });

  testWidgets('a looping video keeps its picture at the end', (t) async {
    final rig = Rig();
    final c = rig.controller(looping: true);
    addTearDown(c.dispose);
    await c.play();
    await t.pumpAndSettle();
    expect(rig.players.single.looping, isTrue);
    rig.players.single.end();
    expect(c.started, isTrue);
  });

  testWidgets('stop goes back to the cover', (t) async {
    final rig = Rig();
    final c = rig.controller();
    addTearDown(c.dispose);
    await t.pumpWidget(_app(c));
    await c.play();
    await t.pumpAndSettle();
    await c.seekTo(const Duration(seconds: 3));
    await c.stop();
    await t.pump();
    expect(c.started, isFalse);
    expect(c.playing, isFalse);
    expect(c.position, Duration.zero);
    expect(find.byKey(_cover), findsOneWidget);
  });

  testWidgets('a video that cannot be opened can be retried', (t) async {
    final rig = Rig(failOpen: StateError('offline'));
    final c = rig.controller();
    addTearDown(c.dispose);
    await t.pumpWidget(_app(c));
    await t.tap(find.byIcon(Icons.play_arrow_rounded));
    await t.pumpAndSettle();
    expect(c.phase, ModestVideoPhase.failed);
    expect(c.error, isA<StateError>());
    expect(rig.failures.single.reason, ModestVideoFailReason.open);
    expect(find.byKey(_cover), findsOneWidget);
    expect(rig.players.single.disposed, isTrue);
    rig.failOpen = null;
    await t.tap(find.byIcon(Icons.refresh_rounded));
    await t.pumpAndSettle();
    expect(c.phase, ModestVideoPhase.ready);
    expect(rig.players.length, 2);
  });

  testWidgets('own controls and loading: the status carries state and actions', (t) async {
    final rig = Rig();
    final c = rig.controller(httpHeaders: {'user-agent': 'mine', 'Referer': 'r'});
    addTearDown(c.dispose);
    ModestVideoStatus? last;
    var fullscreen = 0;
    await t.pumpWidget(
      MaterialApp(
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
      ),
    );
    expect(last!.phase, ModestVideoPhase.idle);
    expect(last!.started, isFalse);
    expect(find.byType(Icon), findsNothing);
    last!.togglePlay();
    await t.pumpAndSettle();
    expect(last!.phase, ModestVideoPhase.ready);
    expect(last!.playing, isTrue);
    expect(last!.started, isTrue);
    expect(last!.muted, isTrue);
    expect(last!.duration, const Duration(seconds: 10));
    last!.seek(const Duration(seconds: 5));
    await t.pump();
    expect(last!.progress, 0.5);
    last!.fullscreen!();
    expect(fullscreen, 1);
    final h = rig.players.single.headers;
    expect(h['user-agent'], 'mine');
    expect(h['Referer'], 'r');
    expect(h.containsKey('User-Agent'), isFalse);
  });

  testWidgets('one controller in two places (inline and full screen)', (t) async {
    final rig = Rig();
    final c = rig.controller();
    addTearDown(c.dispose);
    await c.play();
    await t.pumpWidget(_app(c));
    expect(find.byKey(_view), findsOneWidget);
    await t.pumpWidget(
      MaterialApp(
        home: ModestVideo(controller: c, coverBuilder: (_) => const SizedBox()),
      ),
    );
    expect(find.byKey(_view), findsOneWidget);
    expect(c.playing, isTrue);
    expect(rig.players, hasLength(1));
  });

  testWidgets('disposing while the first frame is checked stops quietly', (t) async {
    final rig = Rig(runtime: FakeRuntime()..gate = Completer<void>());
    final c = rig.controller();
    final done = c.play();
    await t.pump();
    c.dispose();
    rig.runtime.gate!.complete();
    await done;
    expect(rig.players.single.disposed, isTrue);
    expect(rig.players.single.decided, isEmpty);
  });
}
