import 'dart:async';
import 'dart:collection';
import 'dart:io';
import 'dart:math';

/// One download of a video for two readers: the player and the frame reader.
/// Both read it from this phone (`http://127.0.0.1`), so the check costs no
/// second download, and the start needs only one connection to the server.
///
/// It downloads what a reader needs and a little more ([_ahead]), keeps it in
/// a temporary file until [close], and goes to another place when a reader
/// jumps there.
class VideoFeed {
  /// With [limit], only that many bytes are downloaded (more when a reader
  /// waits for them) until [open].
  VideoFeed(this.url, this.headers, {int? limit}) : _limit = limit;

  int? _limit;

  /// The video is played now: no limit from here on.
  void open() {
    _limit = null;
    _signal();
  }

  final Uri url;
  final Map<String, String> headers;

  static const _ahead = 1 << 20;

  /// A reader this little ahead of the download waits for it.
  static const _near = 512 << 10;

  /// Kept open for a while: a video that is played soon after [prepare] needs
  /// no new connection.
  static final _client = HttpClient()
    ..idleTimeout = const Duration(seconds: 60)
    ..connectionTimeout = const Duration(seconds: 15);

  static Future<HttpServer>? _server;
  static final _feeds = <String, VideoFeed>{};

  static Future<HttpServer> _serve() async {
    final s = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    s.listen((r) {
      final feed = _feeds[r.uri.pathSegments.firstOrNull];
      if (feed == null) {
        r.response.statusCode = HttpStatus.notFound;
        r.response.close().ignore();
        return;
      }
      feed._answer(r).ignore();
    }, onDone: () => _server = null, onError: (_) {});
    return s;
  }

  // Other apps on the phone can reach the port, but not guess the name.
  final String _name = [for (var i = 0; i < 4; i++) Random.secure().nextInt(1 << 32).toRadixString(36)].join('-');

  final _have = SplayTreeMap<int, int>(); // downloaded parts, start to end
  final _readers = <_Reader>[_Reader(0)]; // the start is always wanted
  final _head = Completer<void>();
  int _total = 0;
  String _type = 'video/mp4';
  Directory? _dir;
  RandomAccessFile? _file;
  Completer<void> _changed = Completer<void>();
  Object? _error;

  /// The server answered with the video.
  bool get arrived => _total > 0;
  bool _closed = false, _running = false;

  /// Tells the server that this video may be played soon (a HEAD request) and
  /// keeps the connection open. Downloads nothing. True: the server has it
  /// (it answered 200).
  static Future<bool> prepare(Uri url, Map<String, String> headers) async {
    try {
      final req = await _client.headUrl(url);
      headers.forEach(req.headers.set);
      final res = await req.close();
      await res.drain<void>();
      return res.statusCode == HttpStatus.ok;
    } catch (_) {
      return false; // The play itself tells.
    }
  }

  Future<String>? _starting;

  /// Starts the download; the address that the readers use.
  Future<String> start() => _starting ??= _start();

  Future<String> _start() async {
    final server = await (_server ??= _serve().onError<Object>((e, s) {
      _server = null;
      Error.throwWithStackTrace(e, s);
    }));
    _dir = await Directory.systemTemp.createTemp('modesty_video');
    _file = await File('${_dir!.path}/v').open(mode: FileMode.write);
    if (_closed) {
      await _clean();
      throw StateError('closed');
    }
    _feeds[_name] = this;
    _head.future.ignore();
    unawaited(_run());
    return 'http://127.0.0.1:${server.port}/$_name';
  }

  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    _feeds.remove(_name);
    if (!_head.isCompleted) _head.completeError(StateError('closed'));
    _signal();
    if (!_running) await _clean();
  }

  Future<void> _clean() async {
    try {
      await _file?.close();
      await _dir?.delete(recursive: true);
    } catch (_) {
      // The system empties this folder too.
    }
  }

  void _signal() {
    final c = _changed;
    _changed = Completer<void>();
    c.complete();
  }

  /// Where the downloaded part that holds [offset] ends; [offset] when it is
  /// not downloaded.
  int _end(int offset) {
    final start = _have.containsKey(offset) ? offset : _have.lastKeyBefore(offset);
    return start == null ? offset : max(offset, _have[start]!);
  }

  void _got(int from, int to) {
    var start = from, end = to;
    final before = _have.containsKey(from) ? from : _have.lastKeyBefore(from);
    if (before != null && _have[before]! >= from) start = before;
    for (int? k = start; k != null && k <= end; k = _have.firstKeyAfter(k)) {
      end = max(end, _have[k] ?? end);
    }
    _have.removeWhere((k, _) => k >= start && k <= end);
    _have[start] = end;
  }

  /// The next byte to download: first for a reader that waits, the newest
  /// first. Null: enough for now.
  int? _next() {
    if (!_head.isCompleted) return 0;
    int? ahead;
    for (final r in _readers.reversed) {
      final end = _end(r.at);
      if (end >= _total) continue;
      if (end == r.at) return end;
      if (_limit != null ? end < _limit! : end - r.at < _ahead) ahead ??= end;
    }
    return ahead;
  }

  Future<void> _run() async {
    _running = true;
    var tries = 0;
    while (!_closed) {
      final from = _next();
      if (from == null || _error != null) {
        await _changed.future;
        tries = 0;
        continue;
      }
      try {
        if (await _fetch(from)) tries = 0;
      } catch (e) {
        if (++tries < 3 && !_closed) {
          await Future<void>.delayed(Duration(milliseconds: 300 * tries));
          continue;
        }
        _error = e;
        if (!_head.isCompleted) _head.completeError(e);
        _signal();
      }
    }
    await _clean();
  }

  /// Downloads from [from] until another place is needed. True: got some.
  Future<bool> _fetch(int from) async {
    final req = await _client.getUrl(url);
    headers.forEach(req.headers.set);
    // Asked for exactly: what the server has sent already costs data, read or not.
    final limit = _limit;
    final to = limit == null || limit <= from ? '' : '${limit - 1}';
    req.headers
      ..set(HttpHeaders.rangeHeader, 'bytes=$from-$to')
      ..set(HttpHeaders.acceptEncodingHeader, 'identity');
    final res = await req.close().timeout(const Duration(seconds: 20));
    if (res.statusCode != HttpStatus.partialContent && !(res.statusCode == HttpStatus.ok && from == 0)) {
      res.drain<void>().ignore();
      throw HttpException('HTTP ${res.statusCode}', uri: url);
    }
    if (!_head.isCompleted) {
      final range = res.headers.value(HttpHeaders.contentRangeHeader);
      final total = int.tryParse(range?.split('/').last ?? '') ?? from + res.contentLength;
      if (total <= 0) throw HttpException('No length', uri: url);
      _total = total;
      _type = res.headers.contentType?.toString() ?? _type;
      _head.complete();
    }
    var at = from;
    // Leaving the loop ends the request; waiting in it holds the server back.
    await for (final chunk in res.timeout(const Duration(seconds: 20))) {
      if (_closed) return true;
      await _file!.setPosition(at);
      await _file!.writeFrom(chunk);
      _got(at, at += chunk.length);
      _signal();
      while (!_closed && _next() == null) {
        await _changed.future;
      }
      final next = _next();
      if (_closed || next == null || next < at || next > at + _near || _end(at) > at) return true;
    }
    if (at < _total && at == from) throw HttpException('The video ended early', uri: url);
    return at > from;
  }

  Future<void> _answer(HttpRequest r) async {
    final res = r.response;
    res.done.ignore();
    final range = RegExp(r'^bytes=(\d+)-(\d*)$').firstMatch(r.headers.value(HttpHeaders.rangeHeader) ?? '');
    // Asked again: the network may be back.
    if (_error != null && _head.isCompleted) {
      _error = null;
      _signal();
    }
    try {
      await _head.future;
    } catch (_) {
      res.statusCode = HttpStatus.badGateway;
      await res.close();
      return;
    }
    final from = int.parse(range?[1] ?? '0');
    final to = min(_total, (int.tryParse(range?[2] ?? '') ?? _total - 1) + 1);
    res.headers
      ..set(HttpHeaders.acceptRangesHeader, 'bytes')
      ..set(HttpHeaders.contentTypeHeader, _type);
    if (from >= _total) {
      res.statusCode = HttpStatus.requestedRangeNotSatisfiable;
      res.headers.set(HttpHeaders.contentRangeHeader, 'bytes */$_total');
      await res.close();
      return;
    }
    if (range != null) {
      res.statusCode = HttpStatus.partialContent;
      res.headers.set(HttpHeaders.contentRangeHeader, 'bytes $from-${to - 1}/$_total');
    }
    res
      ..contentLength = to - from
      ..bufferOutput = false;
    if (r.method == 'HEAD') {
      await res.close();
      return;
    }
    final reader = _Reader(from);
    _readers.add(reader);
    _signal();
    RandomAccessFile? file;
    try {
      file = await File('${_dir!.path}/v').open();
      while (reader.at < to) {
        final end = min(_end(reader.at), to);
        if (_closed || (_error != null && end == reader.at)) throw StateError('no more of it');
        if (end == reader.at) {
          await _changed.future;
          continue;
        }
        await file.setPosition(reader.at);
        final bytes = await file.read(min(end - reader.at, 64 << 10));
        res.add(bytes);
        await res.flush();
        reader.at += bytes.length;
        _signal();
      }
      await res.close();
    } catch (_) {
      // The reader left, or the video stopped: it sees a broken connection.
      try {
        (await res.detachSocket(writeHeaders: false)).destroy();
      } catch (_) {}
    } finally {
      _readers.remove(reader);
      _signal();
      await file?.close();
    }
  }
}

class _Reader {
  _Reader(this.at);
  int at;
}
