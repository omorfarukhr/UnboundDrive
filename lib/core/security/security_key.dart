import 'dart:async';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

class SecurityKeyException implements Exception {
  final String message;
  const SecurityKeyException(this.message);

  @override
  String toString() => message;
}

/// A YubiKey with an HMAC-SHA1 challenge-response secret in slot 2.
class SecurityKey {
  static const MethodChannel _channel = MethodChannel('app.unbounddrive/security_key');

  static bool get isSupported => !kIsWeb && defaultTargetPlatform == TargetPlatform.android;

  /// Waits until a key is tapped or plugged in. Returns null if cancelled.
  static Future<Uint8List?> respond(Uint8List challenge) async {
    try {
      return await _channel.invokeMethod<Uint8List>('respond', {'challenge': challenge});
    } on PlatformException catch (e) {
      if (e.code == 'CANCELLED') return null;
      throw const SecurityKeyException(
        "The key did not answer. Hold it still until it is done, and check that slot 2 is set up "
        "for HMAC-SHA1 challenge-response.",
      );
    }
  }

  static Future<void> cancel() => _channel.invokeMethod<void>('cancel');
}
