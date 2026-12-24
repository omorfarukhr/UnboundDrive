import 'dart:async';
import 'dart:io' as io;
import 'dart:math';
import 'dart:typed_data';
import 'package:crypto/crypto.dart';
import 'package:encrypt/encrypt.dart' as enc;
import '../platform/native_crypto.dart';
import 'part_reader.dart';

/// The decrypted content of a file, readable at any place while it downloads.
///
/// AES-CBC can be decrypted from any block on. The signature can only be checked
/// when a part is there completely, which is done as soon as possible. So this
/// is for watching and listening only: a file that is saved is checked first.
class StreamedFile {
  static const int _header = 4 + 16 + 32; // "UBD1", IV, HMAC
  static const int _block = 16;

  final List<int> _partLengths;
  final Future<PartReader> Function(int index) _openPart;
  final List<Uint8List> _keys;
  final bool _isEncrypted;

  final Map<int, Future<_Part>> _parts = {};
  final Completer<void> _changed = Completer();
  bool _isClosed = false;

  StreamedFile._(this._partLengths, this._openPart, this._keys, this._isEncrypted);

  /// The decrypted size.
  int get length => _partLengths.fold(0, (sum, l) => sum + l);

  /// Throws if the file cannot be read this way.
  static Future<StreamedFile> open({
    required List<int> partLengths,
    required Future<PartReader> Function(int index) openPart,
    required List<Uint8List> keys,
    bool isEncrypted = true,
  }) async {
    final file = StreamedFile._([...partLengths], openPart, keys, isEncrypted);
    try {
      await file._part(0);
      return file;
    } catch (_) {
      await file.close();
      rethrow;
    }
  }

  /// Completes if the file was changed in Telegram. Nothing can be read then.
  Future<void> get changed => _changed.future;

  /// Up to [count] bytes from [start] on, at least one.
  Future<Uint8List> read(int start, int count, {bool Function()? isCurrent}) async {
    int index = 0;
    while (start >= _partLengths[index]) {
      start -= _partLengths[index++]; // throws a RangeError after the end
    }
    final end = min(start + count, _partLengths[index]);
    final part = await _part(index);
    if (_changed.isCompleted) throw StateError("The file was changed.");
    return _readPart(part, start, end, isCurrent);
  }

  Future<void> close() async {
    _isClosed = true;
    for (final part in _parts.values.toList()) {
      try {
        await (await part).reader.close();
      } catch (_) {
        // It was never opened
      }
    }
  }

  Future<_Part> _part(int index) {
    if (_isClosed) throw StateError("The file is closed.");
    // One that could not be opened is tried again the next time
    return _parts[index] ??= _open(index)..catchError((Object _) {
        _parts.remove(index);
        return _Part.failed;
      });
  }

  Uint8List? _key;

  Future<_Part> _open(int index) async {
    final reader = await _openPart(index);
    try {
      int length = _partLengths[index];
      final header = reader.length < _header ? Uint8List(0) : await reader.read(0, _header);
      if (header.isEmpty || String.fromCharCodes(header, 0, 4) != "UBD1") {
        if (_isEncrypted) throw const FormatException("This file should be encrypted but is not.");
        if (reader.length != length) throw const FormatException("The size is not the expected one.");
        return _Part(reader, null);
      }
      final part = _Part(reader, Uint8List.sublistView(header, 4, 20));
      _key ??= await _findKey(part);
      if (length == reader.length && _partLengths.length == 1) {
        // Found in the channel, not in the list: only the encrypted size is known
        _partLengths[0] = length = await _contentLength(part, _key!) ?? length;
      }
      if (reader.length != _header + (length ~/ _block + 1) * _block) {
        throw const FormatException("The size is not the expected one.");
      }
      _check(reader, header, _key!);
      return part;
    } catch (_) {
      await reader.close();
      rethrow;
    }
  }

  Future<Uint8List> _findKey(_Part part) async {
    if (_keys.length == 1) return _keys.single;
    for (final key in _keys) {
      if (_isMedia(await _decrypt(part, 0, _block, key, null))) return key;
    }
    // The end tells as well, but the download has to jump there
    for (final key in _keys) {
      if (await _contentLength(part, key) != null) return key;
    }
    throw const FormatException("No key fits.");
  }

  /// Whether a file starts like the usual kinds of video and audio files.
  static bool _isMedia(Uint8List start) {
    final text = String.fromCharCodes(start);
    return text.startsWith("ftyp", 4) ||
        ["RIFF", "OggS", "fLaC", "ID3", "\x1aE\xdf\xa3"].any(text.startsWith) ||
        (start[0] == 0xff && start[1] >= 0xe0);
  }

  /// The decrypted size according to the padding, or null if [key] is wrong.
  Future<int?> _contentLength(_Part part, Uint8List key) async {
    final end = part.reader.length - _header;
    if (end < _block || end % _block != 0) return null;
    final last = await _decrypt(part, end - _block, end, key, null);
    final padding = last.last;
    if (padding < 1 || padding > _block || !last.skip(_block - padding).every((b) => b == padding)) return null;
    return end - padding;
  }

  void _check(PartReader reader, Uint8List header, Uint8List key) {
    reader.whole.then((path) async {
      final isValid = NativeCrypto.isSupported
          ? await NativeCrypto.verify(path: path, key: key)
          : await _isValid(path, header, key);
      if (!isValid && !_isClosed && !_changed.isCompleted) _changed.complete();
    }).ignore(); // it was closed before everything arrived
  }

  static Future<bool> _isValid(String path, Uint8List header, Uint8List key) async {
    final bytes = await io.File(path).readAsBytes();
    final signed = [...header.sublist(4, 20), ...Uint8List.sublistView(bytes, _header)];
    return "${Hmac(sha256, key).convert(signed)}" == "${Digest(header.sublist(20, _header))}";
  }

  Future<Uint8List> _readPart(_Part part, int start, int end, bool Function()? isCurrent) async {
    if (part.iv == null) return part.reader.read(start, end, isCurrent: isCurrent);
    final from = start - start % _block;
    final to = (end + _block - 1) ~/ _block * _block;
    final plain = await _decrypt(part, from, to, _key!, isCurrent);
    return Uint8List.sublistView(plain, start - from, end - from);
  }

  /// [from] and [to] are at the borders of blocks.
  Future<Uint8List> _decrypt(_Part part, int from, int to, Uint8List key, bool Function()? isCurrent) async {
    // Each block needs the encrypted one before it, the first one the IV
    final start = from == 0 ? 0 : from - _block;
    final data = await part.reader.read(_header + start, _header + to, isCurrent: isCurrent);
    final iv = from == 0 ? part.iv! : Uint8List.sublistView(data, 0, _block);
    final sealed = from == 0 ? data : Uint8List.sublistView(data, _block);
    if (NativeCrypto.isSupported) return NativeCrypto.decryptBlocks(sealed, key: key, iv: iv);
    final aes = enc.AES(enc.Key(key), mode: enc.AESMode.cbc, padding: null);
    return Uint8List.fromList(aes.decrypt(enc.Encrypted(sealed), iv: enc.IV(iv)));
  }
}

class _Part {
  final PartReader reader;

  /// Null if it is not encrypted.
  final Uint8List? iv;

  const _Part(this.reader, this.iv);

  static final _Part failed = _Part(_NoReader(), null);
}

class _NoReader implements PartReader {
  @override
  int get length => 0;
  @override
  Future<Uint8List> read(int start, int end, {bool Function()? isCurrent}) => Future.error(StateError("Not open"));
  @override
  Future<String> get whole => Completer<String>().future;
  @override
  Future<void> close() async {}
}
