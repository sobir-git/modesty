import 'dart:convert';
import 'dart:math' as math;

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

  /// A bell curve, one point wide (sigma).
  static const _round = [0.39905, 0.24204, 0.05401, 0.00443];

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

  /// How strongly to obscure each point, row by row from the top, with a round
  /// outline instead of the steps of the grid: 128 and more is all of it, 0
  /// nothing. Draw it larger with a linear filter, and take twice the value.
  ///
  /// The outline runs about where the grid's does (MODEL_CARD.md), and no
  /// point of the area is lost, however small the part is.
  Uint8List get bytes {
    final across = Float64List(size * size), out = Uint8List(size * size);
    for (var y = 0; y < size; y++) {
      for (var x = -3; x < size + 3; x++) {
        if (!at(x < 0 ? 0 : (x < size ? x : size - 1), y)) continue;
        for (var d = -3; d <= 3; d++) {
          final to = x + d;
          if (to >= 0 && to < size) across[y * size + to] += _round[d.abs()];
        }
      }
    }
    for (var y = 0; y < size; y++) {
      for (var x = 0; x < size; x++) {
        var v = 0.0;
        for (var d = -3; d <= 3; d++) {
          final from = y + d;
          v += _round[d.abs()] * across[(from < 0 ? 0 : (from < size ? from : size - 1)) * size + x];
        }
        // 0.36 is the outline: there half of the blur shows.
        final strength = (v - 0.36) + 0.25;
        out[y * size + x] = (math.max(strength, at(x, y) ? 0.4 : 0.0).clamp(0.0, 1.0) * 255).round();
      }
    }
    return out;
  }

  /// 1 for each point to obscure, else 0: a map that is sure of itself.
  Float32List get values =>
      Float32List.fromList([for (var i = 0; i < size * size; i++) _bits[i >> 3] & (1 << (i & 7)) != 0 ? 1.0 : 0.0]);

  @override
  bool operator ==(Object other) => other is ModestyArea && listEquals(other._bits, _bits);

  @override
  int get hashCode => Object.hashAll(_bits);
}
