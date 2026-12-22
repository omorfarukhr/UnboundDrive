import 'dart:io' as io;
import 'dart:isolate';
import 'dart:typed_data';
import 'package:crypto/crypto.dart' as crypto;
import '../platform/native_crypto.dart';
import '../security/isolate_crypto_worker.dart';
import 'sealed_part.dart';

/// A file to upload, read piece by piece.
abstract class UploadSource {
  final String name;
  final int length;

  /// Where it can be read again after a restart, if anywhere.
  final String? path;

  const UploadSource({required this.name, required this.length, this.path});

  Future<Uint8List> read(int start, int end);

  Future<String> sha256();

  /// Encrypts the bytes from [start] to [end].
  Future<SealedPart> seal(int start, int end, Uint8List key) async {
    final bytes = await read(start, end);
    return SealedPart.memory(
      await IsolateCryptoWorker.sealEnvelope(payload: bytes, keyBytes: key),
      sha256: await IsolateCryptoWorker.computeSha256Checksum(bytes),
    );
  }
}

/// For browsers, which do not give access to the file itself.
class MemorySource extends UploadSource {
  final Uint8List bytes;

  MemorySource({required super.name, required this.bytes}) : super(length: bytes.length);

  @override
  Future<Uint8List> read(int start, int end) async => Uint8List.sublistView(bytes, start, end);

  @override
  Future<String> sha256() => IsolateCryptoWorker.computeSha256Checksum(bytes);
}

class FileSource extends UploadSource {
  FileSource._({required super.name, required super.length, required String super.path});

  static Future<FileSource> open(String path, {String? name}) async => FileSource._(
        name: name ?? io.File(path).uri.pathSegments.last,
        length: await io.File(path).length(),
        path: path,
      );

  @override
  Future<Uint8List> read(int start, int end) async {
    final file = await io.File(path!).open();
    try {
      await file.setPosition(start);
      final bytes = await file.read(end - start);
      if (bytes.length != end - start) throw Exception("'$name' changed while it was uploaded.");
      return bytes;
    } finally {
      await file.close();
    }
  }

  @override
  Future<SealedPart> seal(int start, int end, Uint8List key) async {
    if (!NativeCrypto.isSupported) return super.seal(start, end, key);
    final target = await NativeCrypto.temporaryFile("up");
    final hash = await NativeCrypto.seal(path: path!, start: start, end: end, key: key, target: target.path);
    return SealedPart.file(target.path, sha256: hash);
  }

  @override
  Future<String> sha256() {
    final file = path!;
    if (NativeCrypto.isSupported) return NativeCrypto.sha256(file);
    return Isolate.run(() async => (await crypto.sha256.bind(io.File(file).openRead()).first).toString());
  }
}
