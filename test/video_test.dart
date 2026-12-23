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

/// Frames by time: [scores] maps a frame's millisecond to its fake score (a
/// negative one: a picture that cannot be decoded); other times score 0.1
/// (safe).
class FakeReader implements ModestFrameReader {
  FakeReader(this.rig);
  final Rig rig;

  @override
  Duration get step => const Duration(milliseconds: 250);

  @override
  Future<ModestVideoFrame?> next(Duration at) async {
    rig.asked.add(at.inMilliseconds);
    if (rig.gate != null) await rig.gate;
    if (rig.failFrames || (rig.failAfterFirst && at > Duration.zero)) throw StateError('no frame');
    final score = rig.scores[at.inMilliseconds] ?? 0.1;
    return ModestVideoFrame(at, score < 0 ? Uint8List(0) : image(score));
  }

  @override
  Future<void> close() async => rig.closed++;
}

class Rig {
  Rig({
    this.scores = const {},
    this.failFrames = false,
    this.failAfterFirst = false,
    this.failOpen,
    this.gate,
    ModestyFilter? filter,
  }) : filter = filter ?? fakeFilter(runtime: FakeRuntime());
  final Map<int, double> scores;
  final ModestyFilter filter;
  bool failFrames, failAfterFirst;
  Object? failOpen;

  /// Frames wait for it.
  Future<void>? gate;

  /// The times of the frames taken, in order.
  final asked = <int>[];
  int closed = 0;
  Map<String, String>? readerHeaders;
  final players = <FakePlayer>[];
  final results = <ModestyResult>[];
  final starts = <ModestVideoStart>[];
  final failures = <ModestVideoFailure>[];

  /// Players opened.
  int get opens => players.length;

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
        frameReader: (url, h) {
          readerHeaders = h;
          return FakeReader(this);
        },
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
    expect(rig.asked, isEmpty);
    expect(c.phase, ModestVideoPhase.idle);
  });

  testWidgets('plays as soon as the first frame is checked; the rest is checked while it plays', (t) async {
    final gate = Completer<void>();
    final rig = Rig();
    final c = rig.controller();
    addTearDown(c.dispose);
    await t.pumpWidget(_app(c));
    // Every frame after the first one waits.
    c.addListener(() {
      if (c.phase == ModestVideoPhase.ready) rig.gate ??= gate.future;
    });
    await t.tap(find.byIcon(Icons.play_arrow_rounded));
    await t.pumpAndSettle();
    final p = rig.players.single;
    expect(c.checks.frames, 1);
    expect(p.isPlaying, isTrue);
    expect(find.byKey(_view), findsOneWidget);
    expect(find.byKey(_cover), findsNothing);
    expect(p.url, _url);
    expect(p.volume, 0);
    expect(p.looping, isFalse);
    p.at(const Duration(milliseconds: 100));
    expect(rig.starts.single.by, ModestVideoCheckedBy.device);
    gate.complete();
    await t.pumpAndSettle();
    expect(rig.asked, [for (var ms = 0; ms < 10000; ms += 250) ms]); // each once, in order
    expect(rig.results.single.obscured, isFalse);
    expect(rig.closed, greaterThan(0)); // the decoder is free again
    expect(p.headers['User-Agent'], modestVideoUserAgent);
    expect(rig.readerHeaders!['User-Agent'], modestVideoUserAgent);
  });

  testWidgets('a sensitive first frame: blurred until the next safe one, playback goes on', (t) async {
    final rig = Rig(scores: {0: 0.9});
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
    p.at(const Duration(milliseconds: 300));
    await t.pump();
    expect(find.byKey(_view), findsOneWidget);
    expect(find.byType(ModestBlur), findsNothing);
  });

  testWidgets('sensitive later frames: only their part is blurred, without a flash between two of them', (t) async {
    final rig = Rig(scores: {5000: 0.9, 6000: 0.9});
    final c = rig.controller();
    addTearDown(c.dispose);
    await t.pumpWidget(_app(c));
    await t.tap(find.byIcon(Icons.play_arrow_rounded));
    await t.pumpAndSettle();
    expect(rig.results.map((r) => r.obscured), [false, true]);
    expect(c.checks.flagged, 2);
    final p = rig.players.single;
    for (final (ms, blurred) in [
      (1000, false),
      (4500, false),
      (4800, true),
      (5100, true),
      (5600, true),
      (6300, false),
    ]) {
      p.at(Duration(milliseconds: ms));
      await t.pump();
      expect(find.byKey(_view), blurred ? findsNothing : findsOneWidget, reason: '$ms ms');
      expect(p.isPlaying, isTrue);
    }
  });

  testWidgets('a jump to a place that is not checked: blurred at once, until its frame is', (t) async {
    final gate = Completer<void>();
    final rig = Rig();
    final c = rig.controller();
    addTearDown(c.dispose);
    await t.pumpWidget(_app(c));
    c.addListener(() {
      if (c.phase == ModestVideoPhase.ready) rig.gate ??= gate.future;
    });
    await c.play();
    await t.pumpAndSettle();
    expect(find.byKey(_view), findsOneWidget);
    final p = rig.players.single..slowSeek = true;
    final jump = c.seekTo(const Duration(milliseconds: 5100));
    await t.pump();
    expect(p.position, Duration.zero); // the player is not there yet
    expect(find.byKey(_view), findsNothing);
    await t.pump(const Duration(milliseconds: 60));
    await jump;
    expect(c.obscured, isTrue);
    gate.complete();
    await t.pumpAndSettle();
    expect(c.obscured, isFalse);
    // The frame it was busy with, then the new place first.
    expect(rig.asked.take(3), [0, 250, 5000]);
  });

  testWidgets('a phone too slow to check: it plays on with the last verdict, and says how long', (t) async {
    final gate = Completer<void>();
    final rig = Rig();
    final c = rig.controller();
    addTearDown(c.dispose);
    c.addListener(() {
      if (c.phase == ModestVideoPhase.ready) rig.gate ??= gate.future;
    });
    await c.play();
    for (var ms = 100; ms <= 2000; ms += 100) {
      rig.players.single.at(Duration(milliseconds: ms));
    }
    expect(c.playing, isTrue);
    expect(c.obscured, isFalse);
    expect(c.checks.late, const Duration(milliseconds: 1500));
    gate.complete();
    await t.pumpAndSettle();
    expect(rig.asked.skip(2).first, greaterThanOrEqualTo(2000)); // not the ones it missed
  });

  testWidgets('a pause while it opens: it does not start, and counts as left', (t) async {
    final gate = Completer<void>();
    final rig = Rig(gate: gate.future);
    final c = rig.controller();
    addTearDown(c.dispose);
    final done = c.play();
    await c.pause();
    gate.complete();
    await t.pumpAndSettle();
    await done;
    expect(rig.failures.single.reason, ModestVideoFailReason.left);
    expect(rig.players.single.isPlaying, isFalse);
    expect(c.started, isFalse);
    await c.play();
    expect(c.playing, isTrue);
  });

  testWidgets('a first frame that cannot be taken fails like the video: nothing shows, play retries', (t) async {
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
    final rig = Rig(scores: {0: -1});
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
    final rig = Rig(
      scores: {0: -1},
      filter: fakeFilter(onFailure: ModestyFailurePolicy.show),
    );
    final c = rig.controller();
    addTearDown(c.dispose);
    await t.pumpWidget(_app(c));
    await t.tap(find.byIcon(Icons.play_arrow_rounded));
    await t.pumpAndSettle();
    expect(c.phase, ModestVideoPhase.ready);
    expect(find.byKey(_view), findsOneWidget);
  });

  testWidgets('a later frame that cannot be taken: the video plays on, and it is tried again', (t) async {
    final rig = Rig(failAfterFirst: true);
    final c = rig.controller();
    addTearDown(c.dispose);
    await c.play();
    await t.pump(const Duration(milliseconds: 400));
    expect(c.phase, ModestVideoPhase.ready);
    expect(c.playing, isTrue);
    expect(rig.asked, [0, 250, 250]);
    rig.failAfterFirst = false;
    await t.pump(const Duration(seconds: 1));
    await t.pumpAndSettle();
    expect(c.checks.frames, 40);
  });

  testWidgets("the first frame's verdict is kept: a second visit starts without waiting for a frame", (t) async {
    final first = Rig(scores: {0: 0.9});
    final c1 = first.controller();
    await c1.play();
    await t.pumpAndSettle();
    c1.dispose();
    final again = Rig(filter: first.filter, gate: Completer<void>().future);
    final c2 = again.controller();
    addTearDown(c2.dispose);
    await c2.play();
    expect(c2.playing, isTrue);
    expect(c2.obscured, isTrue);
    again.players.single.at(const Duration(milliseconds: 100));
    expect(again.starts.single.by, ModestVideoCheckedBy.cache);
    expect(again.starts.single.frame, isNull);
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
    final gate = Completer<void>();
    final rig = Rig(gate: gate.future);
    final c = rig.controller();
    final done = c.play(); // runs up to the first frame, which waits
    c.dispose();
    gate.complete();
    await done;
    expect(rig.players.single.disposed, isTrue);
    expect(rig.players.single.isPlaying, isFalse);
  });
}
