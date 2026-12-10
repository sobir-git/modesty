import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:path_provider/path_provider.dart';

/// Where verdicts are kept between launches. [read] returns what [write]
/// stored last, or null.
abstract interface class ModestyStore {
  Future<String?> read();
  Future<void> write(String data);
}

/// A [ModestyStore] in one file. Writes go to a temporary file first, so a
/// crash never leaves half a file.
class FileModestyStore implements ModestyStore {
  FileModestyStore(this.file);
  final File file;

  /// `modesty_verdicts.json` in the app's support directory (not backed up
  /// as user data, kept across launches).
  static Future<FileModestyStore> inAppSupport() async =>
      FileModestyStore(File('${(await getApplicationSupportDirectory()).path}/modesty_verdicts.json'));

  @override
  Future<String?> read() async {
    try {
      return await file.exists() ? await file.readAsString() : null;
    } catch (_) {
      return null;
    }
  }

  @override
  Future<void> write(String data) async {
    final tmp = File('${file.path}.tmp');
    await tmp.parent.create(recursive: true);
    await tmp.writeAsString(data, flush: true);
    await tmp.rename(file.path);
  }
}

/// Scores by image key, in memory and (optionally) on disk.
///
/// Two maps:
/// - **exact**: score of one exact image (one URL, one size). Any verdict,
///   safe or obscured, is read only for that same key.
/// - **variant**: the highest score seen for a group of images that show the
///   same picture (for example one photo served in several sizes). It can
///   only make an image *obscured*, never approve one: a safe verdict for one
///   size never vouches for another.
///
/// Scores, not verdicts, are stored (unrounded, so a score at the threshold
/// keeps its side) and a new threshold needs no new runs.
/// The data belongs to one model ([modelId]); a different model starts empty.
class ModestyCache {
  ModestyCache({required this.modelId, this.store, this.maxEntries = 3000});

  final String modelId;
  final ModestyStore? store;
  final int maxEntries;

  // Map literals keep insertion order: oldest first, so trimming drops the
  // least recently used.
  final Map<String, double> _exact = {};
  final Map<String, double> _variant = {};
  Timer? _writeTimer;
  bool _dirty = false;

  int get length => _exact.length;

  /// Reads the stored scores (no-op without a [store]). Entries already
  /// remembered in this run win over stored ones.
  Future<void> load() async {
    final raw = await store?.read();
    if (raw == null || raw.isEmpty) return;
    try {
      final data = await compute(_decode, raw);
      if (data['model'] != modelId) return;
      _merge(_exact, data['exact']);
      _merge(_variant, data['variant']);
    } catch (_) {
      // A damaged file is the same as no file.
    }
  }

  void _merge(Map<String, double> into, Object? from) {
    if (from is! Map) return;
    final fresh = Map.of(into);
    into.clear();
    for (final e in from.entries) {
      final v = e.value;
      if (e.key is String && v is num && v.isFinite) into[e.key as String] = v.toDouble();
    }
    into.addAll(fresh); // newest last
    _trim(into);
  }

  /// Score of exactly [key], or null.
  double? exact(String key) => _touch(_exact, key);

  /// Highest score seen for [variantKey], or null.
  double? variant(String variantKey) => _touch(_variant, variantKey);

  double? _touch(Map<String, double> map, String key) {
    final v = map.remove(key);
    if (v != null) map[key] = v;
    return v;
  }

  void remember(String key, String? variantKey, double score) {
    _exact.remove(key);
    _exact[key] = score;
    _trim(_exact);
    if (variantKey != null) {
      final old = _variant.remove(variantKey);
      _variant[variantKey] = old == null || score > old ? score : old;
      _trim(_variant);
    }
    _dirty = true;
    if (store != null) {
      _writeTimer?.cancel();
      _writeTimer = Timer(const Duration(seconds: 3), flush);
    }
  }

  void _trim(Map<String, double> map) {
    while (map.length > maxEntries) {
      map.remove(map.keys.first);
    }
  }

  /// Writes pending changes now.
  Future<void> flush() async {
    _writeTimer?.cancel();
    _writeTimer = null;
    if (!_dirty || store == null) return;
    _dirty = false;
    final data = jsonEncode({
      'model': modelId,
      'exact': {for (final e in _exact.entries) e.key: e.value},
      'variant': {for (final e in _variant.entries) e.key: e.value},
    });
    try {
      await store!.write(data);
    } catch (_) {
      _dirty = true; // try again next time
    }
  }

  /// Forgets everything, in memory and on disk.
  Future<void> clear() async {
    _exact.clear();
    _variant.clear();
    _dirty = true;
    await flush();
  }
}

Map<String, dynamic> _decode(String raw) => jsonDecode(raw) as Map<String, dynamic>;
