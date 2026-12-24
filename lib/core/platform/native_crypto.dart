import 'dart:io' as io;
import 'package:flutter/services.dart';
import 'package:path_provider/path_provider.dart';

/// Android's own AES and SHA-256, which are many times faster than the ones
/// written in Dart. The format is the same. See CryptoChannel.kt.
class NativeCrypto {
  static const MethodChannel _channel = MethodChannel('app.unbounddrive/crypto');
  static int _files = 0;

  static bool get isSupported => io.Platform.isAndroid;

  static Future<io.File> temporaryFile(String kind) async => io.File(
      "${(await getTemporaryDirectory()).path}/ubd_${kind}_${DateTime.now().microsecondsSinceEpoch}_${_files++}.ubd");

  static Future<String> sha256(String path) async =>
      (await _channel.invokeMethod<String>('sha256', {'path': path}))!;

  /// Encrypts the bytes from [start] to [end] into [target]. Returns their SHA-256.
  static Future<String> seal({
    required String path,
    required int start,
    required int end,
    required Uint8List key,
    required String target,
  }) async =>
      (await _channel.invokeMethod<String>(
          'seal', {'path': path, 'start': start, 'end': end, 'key': key, 'target': target}))!;

  /// Whether an envelope was made with [key] and not changed since.
  static Future<bool> verify({required String path, required Uint8List key}) async =>
      (await _channel.invokeMethod<bool>('verify', {'path': path, 'key': key}))!;

  /// Decrypts whole blocks from the middle of an envelope, without checking them.
  static Future<Uint8List> decryptBlocks(Uint8List data, {required Uint8List key, required Uint8List iv}) async =>
      (await _channel.invokeMethod<Uint8List>('decryptBlocks', {'data': data, 'key': key, 'iv': iv}))!;

  /// Null if the key is wrong or the data was changed.
  static Future<Uint8List?> open({required Uint8List envelope, required Uint8List key}) async {
    final source = await temporaryFile("sealed");
    final target = await temporaryFile("opened");
    try {
      await source.writeAsBytes(envelope);
      final opened = await _channel
          .invokeMethod<bool>('open', {'path': source.path, 'key': key, 'target': target.path});
      return opened! ? await target.readAsBytes() : null;
    } finally {
      for (final file in [source, target]) {
        if (await file.exists()) await file.delete();
      }
    }
  }
}
