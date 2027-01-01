import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:path_provider/path_provider.dart';

import 'area.dart';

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
/// With a score goes the area to obscure, if the model found one.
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
  // The areas of some of the keys above.
  final Map<String, ModestyArea> _exactArea = {};
  final Map<String, ModestyArea> _variantArea = {};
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
      _merge(_exact, _exactArea, data['exact'], data['exact_area']);
      _merge(_variant, _variantArea, data['variant'], data['variant_area']);
    } catch (_) {
      // A damaged file is the same as no file.
    }
  }

  void _merge(Map<String, double> into, Map<String, ModestyArea> areas, Object? from, Object? fromAreas) {
    if (from is! Map) return;
    final fresh = Map.of(into);
    into.clear();
    for (final e in from.entries) {
      final v = e.value;
      if (e.key is! String || v is! num || !v.isFinite) continue;
      into[e.key as String] = v.toDouble();
      if (fresh.containsKey(e.key)) continue;
      final area = fromAreas is Map ? ModestyArea.decode(fromAreas[e.key]) : null;
      if (area != null) areas[e.key as String] = area;
    }
    into.addAll(fresh); // newest last
    _trim(into, areas);
  }

  /// Score of exactly [key], or null.
  double? exact(String key) => _touch(_exact, key);

  /// Highest score seen for [variantKey], or null.
  double? variant(String variantKey) => _touch(_variant, variantKey);

  /// The area that came with the score of [exact] or [variant]. Null: obscure
  /// the whole picture.
  ModestyArea? exactArea(String key) => _exactArea[key];
  ModestyArea? variantArea(String variantKey) => _variantArea[variantKey];

  double? _touch(Map<String, double> map, String key) {
    final v = map.remove(key);
    if (v != null) map[key] = v;
    return v;
  }

  void remember(String key, String? variantKey, double score, {ModestyArea? area}) {
    _exact.remove(key);
    _exact[key] = score;
    _put(_exactArea, key, area);
    _trim(_exact, _exactArea);
    if (variantKey != null) {
      final old = _variant.remove(variantKey);
      final higher = old == null || score > old;
      _variant[variantKey] = higher ? score : old;
      if (higher) _put(_variantArea, variantKey, area);
      _trim(_variant, _variantArea);
    }
    _dirty = true;
    if (store != null) {
      _writeTimer?.cancel();
      _writeTimer = Timer(const Duration(seconds: 3), flush);
    }
  }

  static void _put(Map<String, ModestyArea> areas, String key, ModestyArea? area) {
    if (area == null) {
      areas.remove(key);
    } else {
      areas[key] = area;
    }
  }

  void _trim(Map<String, double> map, Map<String, ModestyArea> areas) {
    while (map.length > maxEntries) {
      final oldest = map.keys.first;
      map.remove(oldest);
      areas.remove(oldest);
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
      'exact_area': {for (final e in _exactArea.entries) e.key: e.value.encode()},
      'variant_area': {for (final e in _variantArea.entries) e.key: e.value.encode()},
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
    _exactArea.clear();
    _variantArea.clear();
    _dirty = true;
    await flush();
  }
}

Map<String, dynamic> _decode(String raw) => jsonDecode(raw) as Map<String, dynamic>;
