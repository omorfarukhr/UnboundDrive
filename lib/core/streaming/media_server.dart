import 'dart:async';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

/// Gives the phone's media player a file it can read piece by piece.
///
/// Players only take addresses, so this is a web server that only this phone
/// can reach. Other apps on the phone could reach it as well: the address
/// contains a random part they cannot guess.
class MediaServer {
  static const int _firstPiece = 64 * 1024; // so that playing starts early
  static const int _largestPiece = 1024 * 1024;

  final HttpServer _server;
  final String _path;
  final int _length;
  final String _mimeType;
  final Future<Uint8List> Function(int start, int count, {bool Function()? isCurrent}) _read;
  int _latest = 0;

  MediaServer._(this._server, this._path, this._length, this._mimeType, this._read) {
    _server.listen((request) => _answer(request).catchError((Object _) {}), onError: (Object _) {});
  }

  static Future<MediaServer> start({
    required int length,
    required String extension,
    required String mimeType,
    required Future<Uint8List> Function(int start, int count, {bool Function()? isCurrent}) read,
  }) async {
    final random = Random.secure();
    final secret = [for (int i = 0; i < 16; i++) random.nextInt(256).toRadixString(16).padLeft(2, '0')].join();
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    return MediaServer._(server, "/$secret/media.${Uri.encodeComponent(extension)}", length, mimeType, read);
  }

  Uri get uri => Uri.parse("http://127.0.0.1:${_server.port}$_path");

  Future<void> close() => _server.close(force: true);

  Future<void> _answer(HttpRequest request) async {
    final response = request.response;
    if (request.uri.path != _path || !(request.method == 'GET' || request.method == 'HEAD')) {
      response.statusCode = HttpStatus.notFound;
      return response.close();
    }
    response.headers
      ..set(HttpHeaders.contentTypeHeader, _mimeType)
      ..set(HttpHeaders.acceptRangesHeader, 'bytes')
      ..set(HttpHeaders.cacheControlHeader, 'no-store');

    final header = request.headers.value(HttpHeaders.rangeHeader);
    final range = header == null ? (0, _length) : parseRange(header, _length);
    if (range == null) {
      response.statusCode = HttpStatus.requestedRangeNotSatisfiable;
      response.headers.set(HttpHeaders.contentRangeHeader, 'bytes */$_length');
      return response.close();
    }
    final (start, end) = range;
    if (header != null) {
      response.statusCode = HttpStatus.partialContent;
      response.headers.set(HttpHeaders.contentRangeHeader, 'bytes $start-${end - 1}/$_length');
    }
    response.contentLength = end - start;
    if (request.method == 'GET') await response.addStream(_pieces(start, end));
    await response.close();
  }

  Stream<Uint8List> _pieces(int start, int end) async* {
    // After a jump the player opens a new connection. The old one ends only when
    // something is sent to it, and must not pull the download back until then.
    final number = ++_latest;
    int piece = _firstPiece;
    for (int position = start; position < end;) {
      final Uint8List data;
      try {
        data = await _read(position, min(piece, end - position), isCurrent: () => number == _latest);
      } catch (_) {
        // The answer ends too early, which the player reports as an error. It may
        // also be gone already, and then nobody would catch this.
        return;
      }
      yield data;
      position += data.length;
      piece = min(piece * 2, _largestPiece);
    }
  }

  /// The first range of a Range header as start and end (exclusive), or null if
  /// it is outside of the file.
  static (int, int)? parseRange(String header, int length) {
    final match = RegExp(r'^bytes=(\d*)-(\d*)').firstMatch(header.trim());
    final first = int.tryParse(match?.group(1) ?? '');
    final last = int.tryParse(match?.group(2) ?? '');
    if (match == null || (first == null && last == null)) return (0, length);
    final start = first ?? max(0, length - last!);
    final end = first == null || last == null ? length : min(last + 1, length);
    return start < end ? (start, end) : null;
  }
}
