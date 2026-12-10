/// Ready-made key functions for [ModestyFilter.keyOf] and
/// [ModestyFilter.variantKeyOf].
library;

final _sizeSuffix = RegExp(r'\.(?:jpe?g|png|webp|gif)_', caseSensitive: false);

/// Variant key for Alibaba CDN photos (`*.alicdn.com`), which serve one
/// photo under many sizes by appending a suffix such as `_400x400.jpg` or
/// `_400x400q90.jpg_.webp`. The suffix, query, fragment and scheme are
/// dropped, so all sizes of one photo share a key. Other hosts return null
/// (no grouping).
///
/// Use it as `variantKeyOf: alicdnVariantKey`: an obscured verdict for one
/// size then covers every size at once, while each size still needs its own
/// check to be shown.
String? alicdnVariantKey(String url) {
  final uri = Uri.tryParse(url);
  if (uri == null || !(uri.host == 'alicdn.com' || uri.host.endsWith('.alicdn.com'))) return null;
  // `x.jpg_400x400.jpg`, `x.jpg_400x400q90.jpg_.webp` and `x.jpg_.webp` are
  // all `x.jpg`.
  final cut = _sizeSuffix.firstMatch(uri.path);
  final path = cut == null ? uri.path : uri.path.substring(0, cut.end - 1);
  return '${uri.host}$path';
}
