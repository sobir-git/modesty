import 'dart:async';
import 'dart:collection';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

import 'area.dart';
import 'cache.dart';
import 'loader.dart';
import 'model.dart';
import 'preprocess.dart';
import 'runtime.dart';

/// What the app should do with an image.
enum ModestyVerdict {
  /// Show the image.
  safe,

  /// Show it obscured (blurred).
  obscured,
}

/// Where a verdict came from.
enum ModestySource {
  /// The model scored this image now.
  model,

  /// A score kept from an earlier run (memory or disk).
  cache,

  /// Another image of the same variant group scored at or above the
  /// threshold (see [ModestyFilter.variantKeyOf]).
  variant,

  /// The model could not score the image; [ModestyFilter.onFailure] decided.
  failure,

  /// The filter is switched off ([ModestyFilter.enabled]).
  disabled,

  /// A place in a video that is not checked yet (after a jump).
  unchecked,
}

/// What to show when the model cannot score an image (the model failed to
/// load, the file did not match its pin, the image could not be decoded).
enum ModestyFailurePolicy {
  /// Obscure it: nothing unchecked is ever shown. The default.
  obscure,

  /// Show it: the filter never hides a photo it could not check.
  show,
}

/// The answer for one image.
@immutable
class ModestyResult {
  const ModestyResult(this.verdict, this.source, {this.score, this.error, this.area, this.map, this.early = false});

  final ModestyVerdict verdict;
  final ModestySource source;

  /// Model score in [0, 1] (higher = more revealing), when there is one.
  /// It ranks images; it is not a calibrated probability.
  final double? score;

  /// Short failure code when [source] is [ModestySource.failure]:
  /// `load_failed`, `pin_mismatch`, `bad_signature`, `timeout`,
  /// `inference_failed`, `decode_failed`, `fetch_failed`.
  final String? error;

  /// The parts to obscure. Null on an obscured picture: nobody knows which
  /// part it is, so the whole picture must be obscured.
  final ModestyArea? area;

  /// How sure the model is of each point, for a frame of a video
  /// ([ModestyFilter.checkPixels]) that the whole model looked at.
  final Float32List? map;

  /// The first, small part of the model was sure that the picture is harmless.
  final bool early;

  bool get obscured => verdict == ModestyVerdict.obscured;

  @override
  String toString() => 'ModestyResult(${verdict.name}, ${source.name}, score: $score, area: ${area?.share.toStringAsFixed(2)}, error: $error)';
}

/// Something the filter did, for logs and analytics.
@immutable
class ModestyEvent {
  const ModestyEvent(
    this.type, {
    this.key,
    this.result,
    this.fetchMicros = 0,
    this.decodeMicros = 0,
    this.inferenceMicros = 0,
    this.error,
  });

  final ModestyEventType type;

  /// The image key (see [ModestyFilter.keyOf]); null for model events.
  final String? key;
  final ModestyResult? result;

  /// Time spent fetching the bytes, decoding them to model input and in the
  /// interpreter, for [ModestyEventType.scored].
  final int fetchMicros, decodeMicros, inferenceMicros;
  final String? error;
}

enum ModestyEventType {
  /// The model is loaded and verified.
  modelReady,

  /// The model could not be loaded ([ModestyEvent.error] has the code).
  modelFailed,

  /// The model scored an image.
  scored,

  /// A cached score answered.
  cacheHit,

  /// An image could not be scored; the failure policy answered.
  failed,
}

/// Starts the runtime that scores model inputs. Swapped out in tests.
typedef ModestyRuntimeFactory = Future<ModestyRuntime> Function();

/// Turns encoded image bytes into model input. Swapped out in tests.
typedef ModestyPreprocessor = Future<Uint8List> Function(Uint8List encoded);

/// Decides whether images are shown or obscured.
///
/// One per app is enough: use [ModestyFilter.shared] or set your own
/// configured instance there before the first [ModestImage] builds.
class ModestyFilter {
  ModestyFilter({
    this.threshold = ModestyModel.defaultThreshold,
    this.onFailure = ModestyFailurePolicy.obscure,
    this.keyOf = _identity,
    this.variantKeyOf = _none,
    ModestyLoader? loader,
    ModestyCache? cache,
    ModestyRuntimeFactory? runtime,
    ModestyPreprocessor? preprocess,
    this.threads = 2,
    this.maxFetches = 6,
    this.maxDecodes = 2,
    this.onEvent,
    this.enabled = true,
  })  : loader = loader ?? httpLoader,
        cache = cache ?? ModestyCache(modelId: ModestyModel.id),
        _startRuntime = runtime,
        _preprocess = preprocess ?? modelInputFromEncoded,
        // Below the early line an early answer would be final and still obscured.
        assert(threshold >= ModestyModel.earlyLine && threshold <= 1);

  static ModestyFilter? _shared;

  /// The filter [ModestImage] uses when none is given.
  static ModestyFilter get shared => _shared ??= ModestyFilter();
  static set shared(ModestyFilter filter) => _shared = filter;

  /// Scores at or above this are obscured.
  final double threshold;
  final ModestyFailurePolicy onFailure;

  /// Cache key of an image URL. Default: the URL itself. Strip parts that do
  /// not change the picture (tracking query parameters, for example).
  final String Function(String url) keyOf;

  /// Key shared by images that show the same picture (for example one photo
  /// in several sizes on a CDN), or null. An obscured verdict for one of them
  /// obscures the others at once; a safe verdict is never shared.
  /// See [alicdnVariantKey] for an example.
  final String? Function(String key) variantKeyOf;

  final ModestyLoader loader;
  final ModestyCache cache;

  /// CPU threads for the interpreter.
  final int threads;

  /// Images downloaded at the same time, and decoded or scored at the same
  /// time. The newest request goes first: on a fast scroll the cards on
  /// screen are checked before the ones already gone.
  final int maxFetches, maxDecodes;
  final void Function(ModestyEvent event)? onEvent;

  /// When false every image is safe ([ModestySource.disabled]).
  bool enabled;

  /// Debug only: show obscured images as they are. Never expose this to end
  /// users; it does not change or store any verdict.
  final ValueNotifier<bool> revealObscured = ValueNotifier(false);

  final ModestyRuntimeFactory? _startRuntime;
  final ModestyPreprocessor _preprocess;

  Future<ModestyRuntime>? _runtime;
  String? _modelError;
  DateTime? _retryAt;
  bool _permanent = false;
  Future<void>? _cacheLoad;

  final _jobs = <String, _Job>{};
  late final _fetchSlots = _Slots(maxFetches);
  late final _decodeSlots = _Slots(maxDecodes);
  final _failures = <String, (ModestyResult, DateTime)>{};

  /// Why the model is not running, or null (not loaded yet, or fine).
  String? get modelError => _modelError;

  /// Loads the verdict cache and the model now instead of at the first image.
  Future<void> warmUp() async {
    await _loadCache();
    try {
      await _getRuntime();
    } catch (_) {
      // Reported through onEvent; images get the failure policy.
    }
  }

  Future<void> _loadCache() => _cacheLoad ??= cache.load();

  /// The verdict for [url] if it is known now, without any work. Lets a
  /// widget show a known image in its first frame.
  ModestyResult? peek(String url) {
    if (!enabled) return const ModestyResult(ModestyVerdict.safe, ModestySource.disabled);
    return _known(keyOf(url));
  }

  ModestyResult? _known(String key) {
    final s = cache.exact(key);
    if (s != null) return _fromScore(s, ModestySource.cache, cache.exactArea(key));
    final group = variantKeyOf(key);
    if (group != null) {
      final g = cache.variant(group);
      if (g != null && g >= threshold) return _fromScore(g, ModestySource.variant, cache.variantArea(group));
    }
    final failed = _failures[key];
    if (failed != null) {
      if (DateTime.now().isBefore(failed.$2)) return failed.$1;
      _failures.remove(key);
    }
    return null;
  }

  ModestyResult _fromScore(double s, ModestySource source, ModestyArea? area, {bool early = false, Float32List? map}) =>
      s >= threshold
          ? ModestyResult(ModestyVerdict.obscured, source, score: s, area: area, map: map)
          : ModestyResult(ModestyVerdict.safe, source, score: s, map: map, early: early);

  /// Checks the image at [url]. Pass [bytes] when the app already has them
  /// (a picture made on the phone, a translated copy): then nothing is
  /// downloaded and [url] is only the cache key.
  ///
  /// Requests for the same key share one check. [cancel] (a future that
  /// completes when the caller no longer needs the answer) lets queued work
  /// be skipped; the returned future then completes with null.
  Future<ModestyResult?> check(String url, {Uint8List? bytes, Future<void>? cancel}) async {
    if (!enabled) return const ModestyResult(ModestyVerdict.safe, ModestySource.disabled);
    await _loadCache();
    final key = keyOf(url);
    final known = _known(key);
    if (known != null) {
      _emit(ModestyEvent(ModestyEventType.cacheHit, key: key, result: known));
      return known;
    }
    final job = _jobs[key] ??= _Job(key, url, bytes)..start(this);
    job.waiters++;
    _fetchSlots.bump(job);
    _decodeSlots.bump(job);
    unawaited(cancel?.then((_) => job.release()));
    return job.done.future;
  }

  /// Checks one picture that is already in the model's form
  /// ([ModestyModel.inputLength] bytes, RGBA): a frame of a video. It goes
  /// before the photos that wait, and nothing about it is kept. With [whole]
  /// the model does not stop after its small first part.
  Future<ModestyResult> checkPixels(Uint8List rgba, {bool whole = false}) async {
    if (!enabled) return const ModestyResult(ModestyVerdict.safe, ModestySource.disabled);
    try {
      final runtime = await _getRuntime();
      final s = await (whole && runtime is ModestyFrameRuntime ? runtime.runFrame(rgba, whole: true) : runtime.run(rgba));
      final result = _fromScore(s.score, ModestySource.model, s.area, early: s.early, map: s.map);
      _emit(ModestyEvent(ModestyEventType.scored, key: 'pixels', result: result, inferenceMicros: s.inferenceMicros));
      return result;
    } on ModestyModelException catch (e) {
      if (e.reason == 'timeout' || e.reason == 'closed') _dropRuntime(e.reason);
      return _failed('pixels', e.reason, e.message);
    } catch (e) {
      return _failed('pixels', 'inference_failed', '$e');
    }
  }

  Future<ModestyResult?> _run(_Job job) async {
    try {
      Uint8List encoded;
      var fetchUs = 0;
      if (job.bytes != null) {
        encoded = job.bytes!;
      } else {
        if (!await _fetchSlots.take(job)) return null;
        final w = Stopwatch()..start();
        try {
          encoded = await loader(job.url);
        } catch (e) {
          return _fail(job.key, 'fetch_failed', '$e', remember: const Duration(seconds: 20));
        } finally {
          _fetchSlots.give();
        }
        fetchUs = w.elapsedMicroseconds;
      }
      if (!await _decodeSlots.take(job)) return null;
      try {
        // Another request may have answered while this one waited.
        final known = _known(job.key);
        if (known != null) return known;
        final ModestyRuntime runtime;
        try {
          runtime = await _getRuntime();
        } on ModestyModelException catch (e) {
          return _fail(job.key, e.reason, e.message, remember: const Duration(seconds: 30));
        }
        final dw = Stopwatch()..start();
        final Uint8List input;
        try {
          input = await _preprocess(encoded);
        } catch (e) {
          return _fail(job.key, 'decode_failed', '$e', remember: const Duration(minutes: 10));
        }
        final decodeUs = dw.elapsedMicroseconds;
        final ModestyScore s;
        try {
          s = await runtime.run(input);
        } on ModestyModelException catch (e) {
          if (e.reason == 'timeout' || e.reason == 'closed') _dropRuntime(e.reason);
          return _fail(job.key, e.reason, e.message, remember: const Duration(seconds: 30));
        }
        final result = _fromScore(s.score, ModestySource.model, s.area, early: s.early);
        cache.remember(job.key, variantKeyOf(job.key), s.score, area: result.area);
        _emit(ModestyEvent(ModestyEventType.scored,
            key: job.key,
            result: result,
            fetchMicros: fetchUs,
            decodeMicros: decodeUs,
            inferenceMicros: s.inferenceMicros));
        return result;
      } finally {
        _decodeSlots.give();
      }
    } finally {
      _jobs.remove(job.key);
    }
  }

  ModestyResult _fail(String key, String code, String message, {required Duration remember}) {
    final result = _failed(key, code, message);
    _failures[key] = (result, DateTime.now().add(remember));
    if (_failures.length > 500) _failures.remove(_failures.keys.first);
    return result;
  }

  ModestyResult _failed(String key, String code, String message) {
    final result = ModestyResult(
      onFailure == ModestyFailurePolicy.obscure ? ModestyVerdict.obscured : ModestyVerdict.safe,
      ModestySource.failure,
      error: code,
    );
    _emit(ModestyEvent(ModestyEventType.failed, key: key, result: result, error: code));
    if (kDebugMode) debugPrint('modesty: $code for $key: $message');
    return result;
  }

  Future<ModestyRuntime> _getRuntime() {
    final pending = _runtime;
    if (pending != null) return pending;
    if (_permanent || (_retryAt != null && DateTime.now().isBefore(_retryAt!))) {
      return Future.error(ModestyModelException(_modelError ?? 'load_failed', 'Model unavailable'));
    }
    final start = _startRuntime ?? _defaultRuntime;
    final future = start();
    _runtime = future;
    future.then((_) {
      _modelError = null;
      _emit(const ModestyEvent(ModestyEventType.modelReady));
    }, onError: (Object e) {
      final code = e is ModestyModelException ? e.reason : 'load_failed';
      _modelError = code;
      _permanent = code == 'pin_mismatch' || code == 'bad_signature' || code == 'unsupported';
      _retryAt = DateTime.now().add(const Duration(seconds: 30));
      if (identical(_runtime, future)) _runtime = null;
      _emit(ModestyEvent(ModestyEventType.modelFailed, error: code));
      if (kDebugMode) debugPrint('modesty: model failed: $e');
    });
    return future;
  }

  Future<ModestyRuntime> _defaultRuntime() async {
    final List<ByteData> files;
    try {
      files = await Future.wait([rootBundle.load(ModestyModel.frontAsset), rootBundle.load(ModestyModel.backAsset)]);
    } catch (e) {
      throw ModestyModelException('load_failed', 'Model asset missing: $e');
    }
    final [front, back] = [for (final d in files) d.buffer.asUint8List(d.offsetInBytes, d.lengthInBytes)];
    return IsolateRuntime.start(front, back, threads: threads);
  }

  void _dropRuntime(String why) {
    final old = _runtime;
    _runtime = null;
    _modelError = why;
    old?.then((r) => r.close(), onError: (_) {});
  }

  void _emit(ModestyEvent e) {
    try {
      onEvent?.call(e);
    } catch (_) {
      // A broken listener must not break the filter.
    }
  }

  /// Writes cached scores to disk and stops the model.
  Future<void> close() async {
    await cache.flush();
    _dropRuntime('closed');
  }
}

String _identity(String url) => url;
String? _none(String key) => null;

class _Job {
  _Job(this.key, this.url, this.bytes);
  final String key, url;
  final Uint8List? bytes;
  final done = Completer<ModestyResult?>();
  int waiters = 0;
  int order = 0;

  bool get wanted => waiters > 0;

  void release() {
    if (waiters > 0) waiters--;
  }

  void start(ModestyFilter f) {
    // Run after the caller has counted itself in.
    scheduleMicrotask(() async {
      try {
        done.complete(await f._run(this));
      } catch (e) {
        done.complete(f._fail(key, 'inference_failed', '$e', remember: const Duration(seconds: 30)));
      }
    });
  }
}

/// A few slots; the newest waiting job gets the next free one, and jobs
/// nobody waits for any more give their turn away.
class _Slots {
  _Slots(this.size);
  final int size;
  int _busy = 0;
  int _clock = 0;
  final _waiting = SplayTreeMap<int, (_Job, Completer<bool>)>();

  /// Moves [job] to the front of the line (it was asked for again).
  void bump(_Job job) {
    final entry = _waiting.remove(job.order);
    job.order = ++_clock;
    if (entry != null) _waiting[job.order] = entry;
  }

  /// True when the job got a slot, false when nobody wants it any more.
  Future<bool> take(_Job job) {
    if (!job.wanted) return Future.value(false);
    if (_busy < size) {
      _busy++;
      return Future.value(true);
    }
    final c = Completer<bool>();
    _waiting[job.order] = (job, c);
    return c.future;
  }

  void give() {
    _busy--;
    while (_waiting.isNotEmpty && _busy < size) {
      final newest = _waiting.lastKey()!;
      final (job, c) = _waiting.remove(newest)!;
      if (!job.wanted) {
        c.complete(false);
        continue;
      }
      _busy++;
      c.complete(true);
    }
  }
}
