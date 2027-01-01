import 'dart:math' as math;
import 'dart:typed_data';

import 'area.dart';
import 'model.dart';

/// What the model said about one frame of a video.
class VideoCheck {
  VideoCheck({
    required this.at,
    required this.grey,
    required this.score,
    this.map,
    this.unknown = false,
  });

  final Duration at;

  /// The whole frame in grey, [VideoTrack.side] points a side.
  final Uint8List grey;

  /// Null: the front alone was sure that it is harmless.
  final double? score;

  /// The parts ([ModestyArea.size]² values from 0 to 1) of the frame.
  final Float32List? map;

  /// Nobody knows what is in it: the whole picture must be hidden.
  final bool unknown;

  Float32List? _parts; // as logits
  bool _first = false, _on = false, _sure = false;
}

/// What to hide from one check until the next.
class VideoCover {
  const VideoCover.nothing()
      : hide = false,
        area = null;
  const VideoCover.all()
      : hide = true,
        area = null;
  const VideoCover.parts(ModestyArea this.area) : hide = true;

  final bool hide;

  /// Null with [hide]: the whole picture.
  final ModestyArea? area;
}

/// Reads a video as one thing that goes on, not as single pictures.
///
/// * Checks of one scene help each other: a doubtful one counts more when the
///   one before was doubtful too, and a blur ends only when the scene is
///   clearly harmless for a while.
/// * Between two checks the blur covers the parts found at both ends, so a
///   moving person stays covered without a margin.
/// * The parts come from several checks. Where the picture did not change, the
///   blur does not either.
/// * A cut starts afresh, and the parts of the scene before are not used. But
///   somebody who moves fast can look like a cut: after a sensitive picture the
///   blur goes on unless the model is sure that the new one is harmless, and it
///   must be surer the more the two look alike.
///
/// The numbers were chosen by measuring (MODEL_CARD.md, "Video").
class VideoTrack {
  VideoTrack({double threshold = ModestyModel.defaultThreshold}) : _line = _logit(threshold);

  static const side = ModestyArea.size;
  static const _points = side * side;

  /// How long a blur stays after the last doubtful check of its scene.
  static const calm = Duration(seconds: 1);

  /// Checks this far back still tell about the parts.
  static const memory = Duration(milliseconds: 750);

  // All lines are log-odds, counted from the line for a single photo.
  final double _line;
  double get _start => _line - 0.2;
  double get _keep => _line - 1.5;
  double get _keepAfterCut => _line - 0.5;
  double get _sure => _line + 1;

  static const _harmless = -3.0;

  static final double _partLine = _logit(0.15);

  /// How much a point needs to fall below the line before it is uncovered:
  /// the second number more where the picture stands still.
  static const _slack = 0.6, _still = 2.0;

  static double _logit(double p) {
    final v = p.clamp(1e-4, 1 - 1e-4);
    return math.log(v / (1 - v));
  }

  /// The weight of a check for a point whose grey differs by the index.
  static final _alike = Float64List.fromList([for (var d = 0; d < 256; d++) math.exp(-d / 6)]);
  static final _stillness = Float64List.fromList([for (var d = 0; d < 256; d++) math.exp(-(d * d) / 4)]);

  final _all = <VideoCheck>[];
  Duration? _last;
  bool _on = false;
  double? _before;
  Uint8List? _covered;

  /// The blur is on after the newest check.
  bool get on => _on;

  void clear() {
    _all.clear();
    _last = null;
    _on = false;
    _before = null;
    _covered = null;
  }

  /// For this frame the model must not stop after its small first part: the
  /// scene is, or may be, a sensitive one.
  bool looksCloser(Uint8List grey) {
    final b = _before;
    return _on || (b != null && b >= _start - 1 && _cut(grey) == null);
  }

  /// Null: the same scene goes on. Else how much the picture is like the one
  /// before, at most 1: it is different, and not only lighter or moved a little.
  double? _cut(Uint8List grey) {
    if (_all.isEmpty) return -1;
    final a = grey, b = _all.last.grey;
    var diff = 0, sa = 0, sb = 0, aa = 0, bb = 0, ab = 0;
    for (var i = 0; i < _points; i++) {
      final x = a[i], y = b[i];
      diff += (x - y).abs();
      sa += x;
      sb += y;
      aa += x * x;
      bb += y * y;
      ab += x * y;
    }
    if (diff / _points <= 12) return null;
    final ma = sa / _points, mb = sb / _points;
    final da = math.sqrt(math.max(0, aa / _points - ma * ma)) + 1;
    final db = math.sqrt(math.max(0, bb / _points - mb * mb)) + 1;
    final alike = (ab / _points - ma * mb) / (da * db);
    return alike < 0.8 ? alike : null;
  }

  /// The next check, in the order of the video.
  void add(VideoCheck c) {
    if (_all.isNotEmpty && c.at <= _all.last.at) clear();
    final cut = _cut(c.grey);
    c._first = cut != null;
    final goesOn = _on ? (cut != null && cut >= 0.5 ? _keep : _keepAfterCut) : double.infinity;
    if (c._first) {
      _on = false;
      _before = null;
    }
    final score = c.score;
    final v = score == null ? _harmless : _logit(score);
    final before = _before;
    c._sure = c.unknown || v >= _sure || (before == null ? v >= _start + 0.5 : (before + v) / 2 >= _start);
    if (c._sure || (c._first && v >= goesOn)) {
      _on = true;
      _last = c.at;
    } else if (_on && v >= _keep) {
      _last = c.at;
    } else if (_on && c.at - _last! >= calm) {
      _on = false;
    }
    _before = v;
    c._on = _on;
    final map = c.map;
    c._parts = map == null ? null : Float32List.fromList([for (final p in map) _logit(p)]);
    _all.add(c);
    while (_all.length > 2 && _all.first.at < _all[_all.length - 2].at - memory) {
      _all.removeAt(0);
    }
  }

  /// What to hide from the check before the newest one until the newest one.
  /// With [last]: from the newest one on, when nobody knows what comes next.
  VideoCover cover({bool last = false}) {
    final k = _all.length - (last ? 1 : 2);
    if (k < 0) return const VideoCover.all();
    final here = _all[k], next = last ? null : _all[k + 1];
    // The cut is somewhere between two checks: what either end needs.
    final nextNeeds = next != null && (next._first ? next._on : next._sure);
    if (!here._on && !nextNeeds) {
      _covered = null;
      return const VideoCover.nothing();
    }
    if (here.unknown || (next?.unknown ?? false)) {
      _covered = null;
      return const VideoCover.all();
    }
    final parts = Float64List(_points)..fillRange(0, _points, -9);
    if (here._on || !next!._first) _related(k, parts);
    if (next != null) _related(k + 1, parts);

    final before = here._first ? null : _covered;
    final was = k > 0 ? _all[k - 1].grey : here.grey;
    final now = Uint8List(_points);
    var any = false;
    for (var i = 0; i < _points; i++) {
      var hide = parts[i] >= _partLine;
      if (!hide && before != null && before[i] != 0) {
        hide = parts[i] >= _partLine - _slack - _still * _stillness[(here.grey[i] - was[i]).abs()];
      }
      if (hide) {
        now[i] = 1;
        any = true;
      }
    }
    _covered = now;
    return any ? VideoCover.parts(ModestyArea.fromMap([for (final v in now) v.toDouble()])!) : const VideoCover.all();
  }

  /// The parts at check [k], from all checks of its scene around it, into
  /// [out] where they are higher.
  void _related(int k, Float64List out) {
    final here = _all[k];
    var from = k;
    while (from > 0 && !_all[from]._first && here.at - _all[from - 1].at <= memory) {
      from--;
    }
    final sum = Float64List(_points), weight = Float64List(_points);
    for (var j = from; j < _all.length; j++) {
      final c = _all[j];
      if (j > k && c._first) break;
      final parts = c._parts;
      if (parts == null) continue;
      final age = math.pow(0.75, (c.at - here.at).inMicroseconds.abs() / 250000).toDouble();
      for (var i = 0; i < _points; i++) {
        final v = parts[i];
        final w = age * _alike[(c.grey[i] - here.grey[i]).abs()];
        sum[i] += w * v;
        weight[i] += w;
      }
    }
    for (var i = 0; i < _points; i++) {
      if (weight[i] <= 1e-3) continue;
      final v = sum[i] / weight[i];
      if (v > out[i]) out[i] = v;
    }
  }
}
