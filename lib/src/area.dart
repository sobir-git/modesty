import 'dart:convert';

import 'package:flutter/foundation.dart';

import 'model.dart';

/// The parts of a picture to obscure: a grid of [size]×[size] points laid
/// over the whole picture, whatever its shape.
@immutable
class ModestyArea {
  const ModestyArea._(this._bits);

  /// Side of the grid.
  static const size = ModestyModel.areaSize;

  final Uint8List _bits; // one bit per point, row by row

  /// The points of a map ([size]×[size] values) at or above [line]. Null when
  /// there are none: then nobody knows which part it is, and the whole
  /// picture must be obscured.
  static ModestyArea? fromMap(List<double> map, {double line = ModestyModel.areaLine}) {
    if (map.length != size * size) throw ArgumentError('Map has ${map.length} values, not ${size * size}');
    final bits = Uint8List(size * size ~/ 8);
    var any = false;
    for (var i = 0; i < map.length; i++) {
      if (!map[i].isFinite) throw ArgumentError('Map has a value that is not a number');
      if (map[i] >= line) {
        bits[i >> 3] |= 1 << (i & 7);
        any = true;
      }
    }
    return any ? ModestyArea._(bits) : null;
  }

  /// What [encode] wrote; null when it is damaged or empty.
  static ModestyArea? decode(Object? text) {
    if (text is! String) return null;
    try {
      final bits = base64Decode(text);
      return bits.length == size * size ~/ 8 && bits.any((b) => b != 0) ? ModestyArea._(bits) : null;
    } on FormatException {
      return null;
    }
  }

  String encode() => base64Encode(_bits);

  bool at(int x, int y) {
    final i = y * size + x;
    return _bits[i >> 3] & (1 << (i & 7)) != 0;
  }

  /// Share of the picture that is obscured.
  double get share {
    var n = 0;
    for (var i = 0; i < size * size; i++) {
      if (_bits[i >> 3] & (1 << (i & 7)) != 0) n++;
    }
    return n / (size * size);
  }

  /// The points of both.
  ModestyArea operator |(ModestyArea other) =>
      ModestyArea._(Uint8List.fromList([for (var i = 0; i < _bits.length; i++) _bits[i] | other._bits[i]]));

  /// How strongly each point of a finer grid ([scale] times as fine) is
  /// covered, 0 to 255: fully inside the area and up to its edge, fading out
  /// in the half point around it. So no blocks are seen, and nothing inside
  /// shows through.
  Uint8List soft({int scale = 4}) {
    final n = size * scale;
    final out = Uint8List(n * n);
    int v(int x, int y) => at(x.clamp(0, size - 1), y.clamp(0, size - 1)) ? 1 : 0;
    for (var cy = 0; cy < size; cy++) {
      for (var cx = 0; cx < size; cx++) {
        final from = cy * scale * n + cx * scale;
        if (at(cx, cy)) {
          for (var k = 0; k < scale; k++) {
            out.fillRange(from + k * n, from + k * n + scale, 255);
          }
          continue;
        }
        final l = v(cx - 1, cy), r = v(cx + 1, cy), u = v(cx, cy - 1), d = v(cx, cy + 1);
        final lu = v(cx - 1, cy - 1), ru = v(cx + 1, cy - 1), ld = v(cx - 1, cy + 1), rd = v(cx + 1, cy + 1);
        if (l + r + u + d + lu + ru + ld + rd == 0) continue; // far from the area: most points
        for (var ky = 0; ky < scale; ky++) {
          // The mean of the four nearest points, by distance; this one is 0.
          final dy = (ky + 0.5) / scale - 0.5, fy = dy.abs(), side = dy < 0 ? u : d;
          for (var kx = 0; kx < scale; kx++) {
            final dx = (kx + 0.5) / scale - 0.5, fx = dx.abs();
            final corner = dy < 0 ? (dx < 0 ? lu : ru) : (dx < 0 ? ld : rd);
            final mean = (dx < 0 ? l : r) * fx * (1 - fy) + side * fy * (1 - fx) + corner * fx * fy;
            out[from + ky * n + kx] = (mean * 2 * 255).round().clamp(0, 255);
          }
        }
      }
    }
    return out;
  }

  @override
  bool operator ==(Object other) => other is ModestyArea && listEquals(other._bits, _bits);

  @override
  int get hashCode => Object.hashAll(_bits);
}
