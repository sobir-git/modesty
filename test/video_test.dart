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
  FakePlayer(this.url, this.headers);
  final String url;
  final Map<String, String> headers;
  bool initialized = false, disposed = false, looping = false;
  bool _playing = false;
  double volume = 1;
  Duration _position = Duration.zero;
  Object? failInit;

  /// Like the platform player: a seek lands later than it is asked for.
  bool slowSeek = false;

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

  /// Playback got to [p].
  void at(Duration p) {
    _position = p;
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

/// Frames by time: [scores] maps a frame's millisecond to its fake score;
/// missing times score 0.1 (safe). [fail] throws for every frame.
class FakeSampler implements ModestFrameSampler {
  FakeSampler({this.scores = const {}, this.fail = false, this.failAfterCover = false, this.gate});
  final Map<int, double> scores;
  final bool fail, failAfterCover;
  final Future<void>? gate;
  final asked = <int>[];
  Map<String, String>? headers;

  @override
  Future<Uint8List> frameAt(String url, Map<String, String> headers, Duration at) async {
    asked.add(at.inMilliseconds);
    this.headers = headers;
    if (gate != null) await gate;
    if (fail || (failAfterCover && asked.length > 1)) throw StateError('no frame');
    final score = scores[at.inMilliseconds] ?? 0.1;
    return score < 0 ? Uint8List(0) : image(score);
  }
}

class Rig {
  Rig({
    Map<int, double> scores = const {},
    bool failFrames = false,
    bool failAfterCover = false,
    ModestyFilter? filter,
    this.failOpen,
    this.checked,
  })  : sampler = FakeSampler(scores: scores, fail: failFrames, failAfterCover: failAfterCover),
        filter = filter ?? fakeFilter(runtime: FakeRuntime());
  final FakeSampler sampler;
  final ModestyFilter filter;
  Object? failOpen;
  final players = <FakePlayer>[];
  final results = <ModestyResult>[];
  final starts = <ModestVideoStart>[];
  final failures = <ModestVideoFailure>[];
  final ValueNotifier<ModestVideoChecked>? checked;

  /// Players opened (each one streams the video).
  int get opens => players.length;

  ModestVideoController controller({Map<String, String>? httpHeaders, bool looping = false}) => ModestVideoController(
        url: _url,
        filter: filter,
        httpHeaders: httpHeaders,
        looping: looping,
        onResult: results.add,
        onStart: starts.add,
        onFailure: failures.add,
        checked: checked,
        sampler: sampler,
        playerFactory: (url, h) {
          final p = FakePlayer(url, h)..failInit = failOpen;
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
    expect(rig.opens, 0);
    expect(rig.sampler.asked, isEmpty);
    expect(c.phase, ModestVideoPhase.idle);
  });

  testWidgets('clean frames: streams muted, the cover frame first, the rest while it plays', (t) async {
    final rig = Rig();
    final c = rig.controller();
    addTearDown(c.dispose);
    await t.pumpWidget(_app(c));
    await t.tap(find.byIcon(Icons.play_arrow_rounded));
    await t.pumpAndSettle();
    expect(c.phase, ModestVideoPhase.ready);
    expect(c.started, isTrue);
    expect(find.byKey(_view), findsOneWidget);
    expect(find.byKey(_cover), findsNothing);
    final p = rig.players.single;
    expect(p.url, _url);
    expect(p.isPlaying, isTrue);
    expect(p.volume, 0);
    expect(p.looping, isFalse);
    // The cover frame (a little after the start), then three more.
    expect(rig.sampler.asked, [400, 2500, 5000, 7500]);
    expect(rig.results.single.obscured, isFalse);
    expect(p.headers['User-Agent'], modestVideoUserAgent);
    expect(rig.sampler.headers!['User-Agent'], modestVideoUserAgent);
  });

  testWidgets('a flagged cover frame: blurred until the next safe frame, playback goes on', (t) async {
    final rig = Rig(scores: {400: 0.9});
    final c = rig.controller();
    addTearDown(c.dispose);
    await t.pumpWidget(_app(c));
    await t.tap(find.byIcon(Icons.play_arrow_rounded));
    await t.pumpAndSettle();
    final p = rig.players.single;
    expect(p.isPlaying, isTrue);
    expect(c.obscured, isTrue);
    expect(find.byKey(_view), findsNothing);
    expect(find.byType(ModestBlur), findsOneWidget);
    expect(find.byKey(_cover), findsOneWidget); // inside the blur
    expect(find.bySemanticsLabel('Hidden video'), findsOneWidget);
    expect(rig.results.single.obscured, isTrue);
    p.at(const Duration(milliseconds: 2500));
    await t.pump();
    expect(c.obscured, isFalse);
    expect(find.byKey(_view), findsOneWidget);
    expect(find.byType(ModestBlur), findsNothing);
  });

  testWidgets('a flagged later frame: only the part around it is blurred', (t) async {
    final rig = Rig(scores: {5000: 0.9});
    final c = rig.controller();
    addTearDown(c.dispose);
    await t.pumpWidget(_app(c));
    await t.tap(find.byIcon(Icons.play_arrow_rounded));
    await t.pumpAndSettle();
    expect(rig.sampler.asked, [400, 2500, 5000, 7500]);
    expect(c.blurredSections, [const ModestVideoSection(Duration(milliseconds: 2500), Duration(milliseconds: 7500))]);
    expect(rig.results.map((r) => r.obscured), [false, true]);
    final p = rig.players.single;
    for (final (ms, blurred) in [(1000, false), (2300, true), (5000, true), (7600, false)]) {
      p.at(Duration(milliseconds: ms));
      await t.pump();
      expect(find.byKey(_view), blurred ? findsNothing : findsOneWidget, reason: '$ms ms');
      expect(p.isPlaying, isTrue);
    }
  });

  testWidgets('checked from outside: the phone takes no frame, a jump into one is blurred at once', (t) async {
    final rig = Rig(
        checked: ValueNotifier(
            const ModestVideoChecked.all([ModestVideoSection(Duration(seconds: 4), Duration(seconds: 6))])));
    final c = rig.controller();
    addTearDown(c.dispose);
    await t.pumpWidget(_app(c));
    await c.play();
    await t.pumpAndSettle();
    expect(rig.sampler.asked, isEmpty);
    expect(find.byKey(_view), findsOneWidget);
    final p = rig.players.single;
    p.at(const Duration(milliseconds: 100));
    expect(rig.starts.single.by, ModestVideoCheckedBy.outside);
    expect(rig.starts.single.frame, isNull);
    expect(rig.starts.single.blurred, 0.2);
    p.slowSeek = true;
    final jump = c.seekTo(const Duration(seconds: 5));
    await t.pump();
    expect(find.byKey(_view), findsNothing); // the player still says 0.1 s
    await t.pump(const Duration(milliseconds: 60));
    await jump;
    expect(c.obscured, isTrue);
    expect(rig.starts, hasLength(1));
  });

  testWidgets('checked from outside while it plays: starts with the first seconds, what is not known yet is blurred',
      (t) async {
    final known = ValueNotifier(const ModestVideoChecked.waiting());
    final rig = Rig(checked: known, scores: {5000: 0.9});
    final c = rig.controller();
    addTearDown(c.dispose);
    await t.pumpWidget(_app(c));
    unawaited(c.play());
    await t.pump(const Duration(milliseconds: 100));
    expect(c.phase, ModestVideoPhase.loading);
    known.value = const ModestVideoChecked.upTo(Duration(seconds: 3), []);
    await t.pump();
    await t.pump();
    final p = rig.players.single;
    expect(p.isPlaying, isTrue);
    expect(rig.sampler.asked, isEmpty);
    expect(c.obscured, isFalse);
    p.at(const Duration(seconds: 3));
    expect(c.obscured, isTrue);
    known.value = const ModestVideoChecked.upTo(Duration(seconds: 6), []);
    expect(c.obscured, isFalse);
    // No more of it: the phone looks at frames itself.
    p.at(const Duration(seconds: 7));
    known.value = const ModestVideoChecked.unknown();
    expect(c.obscured, isTrue);
    await t.pumpAndSettle();
    expect(rig.sampler.asked, [400, 2500, 5000, 7500]);
    expect(c.obscured, isTrue); // 5 s was flagged, 7.5 s is safe again
    p.at(const Duration(seconds: 8));
    expect(c.obscured, isFalse);
  });

  testWidgets('no answer from outside in time: the phone checks, a late answer replaces what it found', (t) async {
    final known = ValueNotifier(const ModestVideoChecked.waiting());
    final rig = Rig(scores: {5000: 0.9}, checked: known);
    final c = rig.controller();
    addTearDown(c.dispose);
    await t.pumpWidget(_app(c));
    unawaited(c.play());
    await t.pump(const Duration(milliseconds: 200));
    expect(rig.sampler.asked, isEmpty); // waits a moment for the answer
    await t.pumpAndSettle();
    rig.players.single.at(const Duration(milliseconds: 100));
    expect(rig.starts.single.by, ModestVideoCheckedBy.device);
    expect(c.blurredSections, isNotEmpty);
    known.value = const ModestVideoChecked.all([]);
    expect(c.blurredSections, isEmpty);
  });

  testWidgets('no frame, and no answer from outside: failed', (t) async {
    final known = ValueNotifier(const ModestVideoChecked.waiting());
    final rig = Rig(failFrames: true, checked: known);
    final c = rig.controller();
    addTearDown(c.dispose);
    unawaited(c.play());
    await t.pump(const Duration(milliseconds: 400));
    expect(c.phase, ModestVideoPhase.loading);
    known.value = const ModestVideoChecked.unknown();
    await t.pumpAndSettle();
    expect(c.phase, ModestVideoPhase.failed);
    expect(rig.failures.single.reason, ModestVideoFailReason.check);
  });

  testWidgets('a pause while it opens: it does not start, and counts as left', (t) async {
    final known = ValueNotifier(const ModestVideoChecked.waiting());
    final rig = Rig(checked: known);
    final c = rig.controller();
    addTearDown(c.dispose);
    final done = c.play();
    await c.pause();
    known.value = const ModestVideoChecked.all([]);
    await t.pumpAndSettle();
    await done;
    expect(rig.failures.single.reason, ModestVideoFailReason.left);
    expect(rig.players.single.isPlaying, isFalse);
    expect(c.started, isFalse);
    await c.play();
    expect(c.playing, isTrue);
  });

  testWidgets('a cover frame that cannot be taken fails like the video: nothing shows, play retries', (t) async {
    final rig = Rig(failFrames: true);
    final c = rig.controller();
    addTearDown(c.dispose);
    await t.pumpWidget(_app(c));
    await t.tap(find.byIcon(Icons.play_arrow_rounded));
    await t.pumpAndSettle();
    expect(c.phase, ModestVideoPhase.failed);
    expect(c.error, isA<StateError>());
    expect(rig.failures.single.reason, ModestVideoFailReason.check);
    expect(c.result, isNull);
    expect(rig.players.single.disposed, isTrue);
    expect(find.byKey(_view), findsNothing);
    expect(find.byIcon(Icons.refresh_rounded), findsOneWidget);
  });

  testWidgets('a frame taken but not decodable follows the failure policy (obscure)', (t) async {
    final rig = Rig(scores: {400: -1});
    final c = rig.controller();
    addTearDown(c.dispose);
    await t.pumpWidget(_app(c));
    await t.tap(find.byIcon(Icons.play_arrow_rounded));
    await t.pumpAndSettle();
    expect(c.obscured, isTrue);
    expect(c.result!.source, ModestySource.failure);
    expect(find.byKey(_view), findsNothing);
  });

  testWidgets('... and plays under ModestyFailurePolicy.show', (t) async {
    final rig = Rig(scores: {400: -1}, filter: fakeFilter(onFailure: ModestyFailurePolicy.show));
    final c = rig.controller();
    addTearDown(c.dispose);
    await t.pumpWidget(_app(c));
    await t.tap(find.byIcon(Icons.play_arrow_rounded));
    await t.pumpAndSettle();
    expect(c.phase, ModestVideoPhase.ready);
    expect(find.byKey(_view), findsOneWidget);
  });

  testWidgets('a later frame that cannot be taken is skipped; the video plays on', (t) async {
    final rig = Rig(failAfterCover: true);
    final c = rig.controller();
    addTearDown(c.dispose);
    await c.play();
    await t.pumpAndSettle();
    expect(c.phase, ModestVideoPhase.ready);
    expect(c.playing, isTrue);
    expect(rig.sampler.asked, [400, 2500, 5000, 7500]);
  });

  testWidgets('cached verdicts: frames are not taken again, a flagged one is blurred from the start', (t) async {
    final runtime = FakeRuntime();
    final safe = Rig(filter: fakeFilter(runtime: runtime));
    final c1 = safe.controller();
    await c1.play();
    await t.pumpAndSettle();
    expect(runtime.runs, 4);
    c1.dispose();
    final again = Rig(filter: safe.filter);
    final c2 = again.controller();
    await c2.play();
    await t.pumpAndSettle();
    expect(again.sampler.asked, isEmpty);
    expect(runtime.runs, 4);
    expect(c2.phase, ModestVideoPhase.ready);
    expect(again.opens, 1); // it still has to be streamed to play
    c2.dispose();

    final bad = Rig(scores: {5000: 0.9});
    final c3 = bad.controller();
    await c3.play();
    await t.pumpAndSettle();
    c3.dispose();
    final badAgain = Rig(filter: bad.filter);
    final c4 = badAgain.controller();
    await c4.play();
    expect(c4.blurredSections, hasLength(1));
    expect(badAgain.sampler.asked, isEmpty);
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
    expect(rig.opens, 1);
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
    expect(rig.opens, 2);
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
    await t.pumpWidget(MaterialApp(home: ModestVideo(controller: c, coverBuilder: (_) => const SizedBox())));
    expect(find.byKey(_view), findsOneWidget);
    expect(c.playing, isTrue);
    expect(rig.players, hasLength(1));
  });

  testWidgets('disposing while the cover frame is checked stops quietly', (t) async {
    final gate = Completer<void>();
    final players = <FakePlayer>[];
    final c = ModestVideoController(
      url: _url,
      filter: fakeFilter(),
      sampler: FakeSampler(gate: gate.future),
      playerFactory: (u, h) => (FakePlayer(u, h)..let(players.add)),
    );
    final done = c.play(); // runs up to the cover frame, which waits
    c.dispose();
    gate.complete();
    await done;
    expect(players.single.disposed, isTrue);
    expect(players.single.isPlaying, isFalse);
  });
}

extension<T> on T {
  T let(void Function(T) f) {
    f(this);
    return this;
  }
}
