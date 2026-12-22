import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

class NetworkConfig {
  static const String _prefRelayUrl = "ubd_share_relay_origin";
  static String? _customOrigin;

  /// The bridge on the same computer for the web app. A phone has no default: its
  /// owner has to enter the address once to use share links.
  static const String _defaultOrigin = kIsWeb ? "http://localhost:8086" : "";

  static bool get hasRelay => relayOrigin.isNotEmpty;

  static const String missingRelayMessage =
      "Share links need the bridge. Enter its address under Settings > Public Share Relay URL first.";

  static String get relayOrigin {
    if (_customOrigin != null && _customOrigin!.isNotEmpty) {
      return _customOrigin!;
    }
    return _defaultOrigin;
  }

  static Future<void> loadCustomRelayOrigin() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final val = prefs.getString(_prefRelayUrl)?.trim();
      if (val != null && val.isNotEmpty) {
        _customOrigin = val.endsWith("/") ? val.substring(0, val.length - 1) : val;
      }
    } catch (_) {}
  }

  static Future<void> setCustomRelayOrigin(String? url) async {
    final prefs = await SharedPreferences.getInstance();
    final trimmed = url?.trim() ?? "";
    if (trimmed.isEmpty) {
      _customOrigin = null;
      await prefs.remove(_prefRelayUrl);
    } else {
      final clean = trimmed.endsWith("/") ? trimmed.substring(0, trimmed.length - 1) : trimmed;
      _customOrigin = clean;
      await prefs.setString(_prefRelayUrl, clean);
    }
  }

  static String get unreachableMessage =>
      "Cannot reach the bridge at $relayOrigin. Check that it is running"
      "${kIsWeb ? "." : " with --lan, or set your Share Relay URL in Settings."}";

  static String get bridgeBaseUrl => "$relayOrigin/api";
  static String get authUrl => "$bridgeBaseUrl/auth";
  static String get driveUrl => "$bridgeBaseUrl/drive";
}
