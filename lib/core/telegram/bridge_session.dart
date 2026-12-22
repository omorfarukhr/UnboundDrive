import 'dart:convert';
import 'package:crypto/crypto.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:http/http.dart' as http;
import '../../features/auth/domain/models/auth_state.dart';
import '../constants/network_config.dart';

/// The bridge does not know us (any more): the user has to log in to it.
class BridgeLoginRequired implements Exception {
  const BridgeLoginRequired();

  @override
  String toString() => "Please log in again.";
}

/// A login step failed for a reason worth showing to the user.
class BridgeLoginException implements Exception {
  final String message;
  const BridgeLoginException(this.message);

  @override
  String toString() => message;
}

/// The login token the bridge gave us for one account.
class BridgeSession {
  static const FlutterSecureStorage _storage = FlutterSecureStorage();

  // Kept per bridge address: after switching to another relay, that server must
  // not be sent the token of the previous one.
  static String _key(String phone) {
    final origin = sha256.convert(utf8.encode(NetworkConfig.relayOrigin)).toString().substring(0, 16);
    return "ubd_bridge_token_${origin}_${phone.replaceAll(RegExp(r'\D'), '')}";
  }

  static Future<bool> exists(String phone) async => await _storage.read(key: _key(phone)) != null;

  static Future<void> save(String phone, String token) => _storage.write(key: _key(phone), value: token);

  static Future<void> clear(String phone) => _storage.delete(key: _key(phone));

  /// Sends a request as [phone]. Throws [BridgeLoginRequired] when there is no
  /// valid login, so callers never mistake that for an empty drive.
  static Future<http.Response> send(
    String? phone,
    Future<http.Response> Function(Map<String, String> headers) request,
  ) async {
    if (phone == null || phone.isEmpty) throw const BridgeLoginRequired();
    final token = await _storage.read(key: _key(phone));
    if (token == null) throw const BridgeLoginRequired();
    final response = await request({"Authorization": "Bearer $token", "X-Phone": phone});
    if (response.statusCode == 401) {
      await clear(phone);
      throw const BridgeLoginRequired();
    }
    return response;
  }
}

/// One login attempt at the bridge: request a code, then confirm it.
class BridgeLogin {
  final String phone;

  /// Proves to the bridge that we are the one who asked for the code.
  final String id;

  /// Where the code was sent. Null with an older bridge.
  final LoginCode? code;

  const BridgeLogin({required this.phone, required this.id, this.code});

  static Future<BridgeLogin> start(String phone) async {
    final data = await _post("send_code", {"phone_number": phone});
    final code = data["code"] as Map<String, dynamic>?;
    return BridgeLogin(
      phone: phone,
      id: data["phone_code_hash"] as String,
      code: code == null
          ? null
          : LoginCode(
              length: (code["length"] as num?)?.toInt(),
              sentTo: code["sent_to"] as String? ?? "",
              isText: code["is_text"] == true,
            ),
    );
  }

  /// Returns the Telegram user, or null when the account also needs its
  /// two-step verification password.
  Future<Map<String, dynamic>?> submitCode(String code) => _confirm("verify_code", {"code": code});

  Future<Map<String, dynamic>?> submitPassword(String password) =>
      _confirm("verify_2fa", {"password": password});

  Future<Map<String, dynamic>?> _confirm(String step, Map<String, String> answer) async {
    final data = await _post(step, {"phone_number": phone, "phone_code_hash": id, ...answer});
    if (data["status"] == "2fa_required") return null;
    final token = data["token"] as String?;
    if (token == null) {
      throw const BridgeLoginException("The bridge is out of date. Restart it with the current version.");
    }
    await BridgeSession.save(phone, token);
    return data["user"] as Map<String, dynamic>? ?? {};
  }

  static Future<Map<String, dynamic>> _post(String step, Map<String, String> body) async {
    final http.Response response;
    try {
      response = await http
          .post(
            Uri.parse("${NetworkConfig.authUrl}/$step"),
            headers: {"Content-Type": "application/json"},
            body: jsonEncode(body),
          )
          .timeout(const Duration(seconds: 40));
    } catch (_) {
      throw BridgeLoginException(NetworkConfig.unreachableMessage);
    }
    Map<String, dynamic> data;
    try {
      data = jsonDecode(response.body) as Map<String, dynamic>;
    } catch (_) {
      throw BridgeLoginException("Unexpected answer from the bridge (HTTP ${response.statusCode}).");
    }
    if (response.statusCode != 200) {
      throw BridgeLoginException(
          data["message"]?.toString() ?? "Login failed (HTTP ${response.statusCode}).");
    }
    return data;
  }
}
