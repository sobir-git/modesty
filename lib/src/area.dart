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

  /// A bell curve one point wide (1 4 6 4 1, of 16), added up for each pattern of five neighbours.
  static final _bell = Uint8List.fromList([
    for (var five = 0; five < 32; five++)
      (five & 1) + (five >> 4) + 4 * ((five >> 1 & 1) + (five >> 3 & 1)) + 6 * (five >> 2 & 1),
  ]);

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
    // Tables and whole numbers only: it runs on the UI thread for each photo.
    final across = Uint8List(size * size), out = Uint8List(size * size);
    var some = false;
    for (var y = 0, i = 0; y < size; y++) {
      // Five neighbours as bits; beyond the picture's edge it goes on as at the edge.
      final first = _bits[i >> 3] >> (i & 7) & 1, last = i + size - 1;
      var five = first * 7 << 1 | (_bits[(i + 1) >> 3] >> ((i + 1) & 7) & 1);
      for (; i <= last; i++) {
        final next = i + 2 <= last ? i + 2 : last;
        five = (five << 1 | (_bits[next >> 3] >> (next & 7) & 1)) & 31;
        if (five == 0) continue;
        across[i] = _bell[five];
        some = true;
      }
    }
    if (!some) return out;
    const end = size - 1;
    for (var y = 0, i = 0; y < size; y++) {
      final a = (y < 2 ? 0 : y - 2) * size, b = (y < 1 ? 0 : y - 1) * size, c = y * size;
      final d = (y + 1 > end ? end : y + 1) * size, e = (y + 2 > end ? end : y + 2) * size;
      for (var x = 0; x < size; x++, i++) {
        final v = across[a + x] + across[e + x] + 4 * (across[b + x] + across[d + x]) + 6 * across[c + x];
        if (v == 0) continue;
        // 0.36 (92 of 256) is the outline: there half of the blur shows.
        final strength = v <= 28 ? 0 : (v >= 284 ? 255 : v - 28);
        out[i] = strength < 102 && _bits[i >> 3] >> (i & 7) & 1 == 1 ? 102 : strength;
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
