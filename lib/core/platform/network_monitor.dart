import 'dart:io' as io;
import 'package:flutter/services.dart';

/// What Android knows about the connection. Telegram's library cannot see it
/// and has to be told. See NetworkChannel.kt.
class NetworkMonitor {
  static const EventChannel _changes = EventChannel('app.unbounddrive/network');
  static const MethodChannel _traffic = MethodChannel('app.unbounddrive/traffic');

  static bool get isSupported => io.Platform.isAndroid;

  /// "wifi", "mobile", "other" or "none": now, and each time the phone switches
  /// to another network, for example when a VPN connects.
  static Stream<String> get changes =>
      isSupported ? _changes.receiveBroadcastStream().cast<String>() : const Stream.empty();

  /// What this app has sent since the phone started, counted by Android. Null
  /// if it is not known.
  static Future<int?> sentBytes() => _count('sentBytes');

  static Future<int?> receivedBytes() => _count('receivedBytes');

  static Future<int?> _count(String method) async {
    if (!isSupported) return null;
    final bytes = await _traffic.invokeMethod<int>(method);
    return bytes == null || bytes < 0 ? null : bytes;
  }
}
