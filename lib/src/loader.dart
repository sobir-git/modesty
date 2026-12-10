import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

/// Fetches the encoded bytes of an image URL.
typedef ModestyLoader = Future<Uint8List> Function(String url);

/// Plain HTTP(S) GET with a size cap and a deadline. Apps that already keep
/// images in a disk cache should pass a loader that reads from it instead, so
/// a photo is downloaded once for both the check and the display.
Future<Uint8List> httpLoader(String url, {int maxBytes = 16 << 20}) async {
  final uri = Uri.parse(url);
  if (uri.scheme != 'http' && uri.scheme != 'https') {
    throw FormatException('Not an http(s) URL', url);
  }
  final client = HttpClient()..connectionTimeout = const Duration(seconds: 15);
  try {
    final request = await client.getUrl(uri);
    final response = await request.close().timeout(const Duration(seconds: 30));
    if (response.statusCode != 200) throw HttpException('HTTP ${response.statusCode}', uri: uri);
    final out = BytesBuilder(copy: false);
    await for (final chunk in response.timeout(const Duration(seconds: 30))) {
      out.add(chunk);
      if (out.length > maxBytes) throw const FormatException('Image is too large');
    }
    return out.takeBytes();
  } finally {
    client.close(force: true);
  }
}
