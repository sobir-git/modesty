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

  /// With a margin of one point on every side: what it covers may have moved
  /// since.
  ModestyArea get grown {
    final bits = Uint8List(_bits.length);
    for (var i = 0; i < size * size; i++) {
      if (_bits[i >> 3] & (1 << (i & 7)) == 0) continue;
      final x = i % size, y = i ~/ size;
      for (var v = y == 0 ? 0 : y - 1; v <= y + 1 && v < size; v++) {
        for (var u = x == 0 ? 0 : x - 1; u <= x + 1 && u < size; u++) {
          final j = v * size + u;
          bits[j >> 3] |= 1 << (j & 7);
        }
      }
    }
    return ModestyArea._(bits);
  }

  /// One byte for each point, row by row from the top: 255 to obscure, else 0.
  Uint8List get bytes =>
      Uint8List.fromList([for (var i = 0; i < size * size; i++) _bits[i >> 3] & (1 << (i & 7)) != 0 ? 255 : 0]);

  /// The points row by row, neighbours in a row together.
  void runs(void Function(int x, int y, int length) each) {
    for (var y = 0; y < size; y++) {
      for (var x = 0; x < size; x++) {
        if (!at(x, y)) continue;
        final from = x;
        while (x < size && at(x, y)) {
          x++;
        }
        each(from, y, x - from);
      }
    }
  }

  @override
  bool operator ==(Object other) => other is ModestyArea && listEquals(other._bits, _bits);

  @override
  int get hashCode => Object.hashAll(_bits);
}
