import 'dart:convert';
import 'dart:typed_data';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:http/http.dart' as http;
import 'package:shared_preferences/shared_preferences.dart';
import '../../features/auth/domain/models/auth_state.dart';
import '../../features/drive/domain/models/drive_item.dart';
import '../constants/network_config.dart';
import '../constants/telegram_constants.dart';
import '../transfers/resumable_transfer_manager.dart';
import 'telegram_backend.dart';

TelegramVaultBackend createTelegramBackend() => HttpBridgeBackend();

class HttpBridgeBackend implements TelegramVaultBackend {
  final FlutterSecureStorage _secureStorage;

  static const String _keySessionActive = "ubd_session_active";
  static const String _keyPhone = "ubd_phone";
  static const String _keyFirstName = "ubd_first_name";
  static const String _keyLastName = "ubd_last_name";
  static const String _keyUsername = "ubd_username";
  static const String _keyTelegramUserId = "ubd_telegram_user_id";
  static const String _keyVaultChannelId = "ubd_vault_channel_id";

  HttpBridgeBackend({FlutterSecureStorage? secureStorage})
      : _secureStorage = secureStorage ?? const FlutterSecureStorage();

  @override
  bool get isNativeTdlib => false;

  @override
  Future<AuthState?> restoreSession() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final isActive = prefs.getBool(_keySessionActive) ?? false;
      final phone = prefs.getString(_keyPhone);

      if (!isActive || phone == null || phone.isEmpty) {
        return null;
      }

      return AuthState(
        status: AuthStatus.authenticated,
        phoneNumber: phone,
        userName: prefs.getString(_keyFirstName) ?? "",
        lastName: prefs.getString(_keyLastName) ?? "",
        username: prefs.getString(_keyUsername),
        telegramUserId: prefs.getString(_keyTelegramUserId),
        vaultChannelId: prefs.getInt(_keyVaultChannelId),
      );
    } catch (_) {
      return null;
    }
  }

  @override
  Future<AuthState> sendVerificationCode({
    required String phoneNumber,
    required String apiId,
    required String apiHash,
  }) async {
    final cleanPhone = phoneNumber.replaceAll(RegExp(r'[^\d+]'), '');
    await _secureStorage.write(key: TelegramConstants.keyApiId, value: apiId);
    await _secureStorage.write(key: TelegramConstants.keyApiHash, value: apiHash);

    try {
      final response = await http
          .post(
            Uri.parse("${NetworkConfig.authUrl}/send_code"),
            headers: {"Content-Type": "application/json"},
            body: jsonEncode({"phone_number": cleanPhone}),
          )
          .timeout(const Duration(seconds: 25));

      final data = jsonDecode(response.body);
      if (response.statusCode == 200 && data["status"] == "ok") {
        return AuthState(
          status: AuthStatus.codeSent,
          phoneNumber: cleanPhone,
          phoneCodeHash: data["phone_code_hash"],
        );
      } else {
        return AuthState(
          status: AuthStatus.error,
          errorMessage: data["message"] ?? "Failed to send Telegram code.",
        );
      }
    } catch (_) {
      return AuthState(
        status: AuthStatus.error,
        errorMessage: "Cannot reach Telegram Bridge at ${NetworkConfig.relayOrigin}.",
      );
    }
  }

  @override
  Future<AuthState> verifyCode({
    required String phoneNumber,
    required String phoneCodeHash,
    required String code,
  }) async {
    try {
      final response = await http
          .post(
            Uri.parse("${NetworkConfig.authUrl}/verify_code"),
            headers: {"Content-Type": "application/json"},
            body: jsonEncode({
              "phone_number": phoneNumber,
              "phone_code_hash": phoneCodeHash,
              "code": code,
            }),
          )
          .timeout(const Duration(seconds: 25));

      final data = jsonDecode(response.body);
      if (data["status"] == "2fa_required") {
        return AuthState(
          status: AuthStatus.waitingFor2FA,
          phoneNumber: phoneNumber,
          phoneCodeHash: phoneCodeHash,
        );
      } else if (response.statusCode == 200 && data["status"] == "authenticated") {
        final user = data["user"] ?? {};
        final firstName = user["first_name"] as String? ?? "";
        final lastName = user["last_name"] as String? ?? "";
        final username = user["username"] as String?;
        final userId = user["id"]?.toString();
        final channelId = user["vault_channel_id"] as int?;

        await _saveUserSession(
          phone: phoneNumber,
          firstName: firstName,
          lastName: lastName,
          username: username,
          telegramUserId: userId,
          vaultChannelId: channelId,
        );

        return AuthState(
          status: AuthStatus.authenticated,
          phoneNumber: phoneNumber,
          vaultChannelId: channelId,
          userName: firstName,
          lastName: lastName,
          username: username,
          telegramUserId: userId,
        );
      } else {
        return AuthState(
          status: AuthStatus.error,
          phoneNumber: phoneNumber,
          phoneCodeHash: phoneCodeHash,
          errorMessage: data["message"] ?? "Invalid verification code.",
        );
      }
    } catch (e) {
      return AuthState(
        status: AuthStatus.error,
        phoneNumber: phoneNumber,
        phoneCodeHash: phoneCodeHash,
        errorMessage: "Network error communicating with Telegram Bridge: $e",
      );
    }
  }

  @override
  Future<AuthState> verify2FA({
    required String phoneNumber,
    required String password,
  }) async {
    try {
      final response = await http
          .post(
            Uri.parse("${NetworkConfig.authUrl}/verify_2fa"),
            headers: {"Content-Type": "application/json"},
            body: jsonEncode({"phone_number": phoneNumber, "password": password}),
          )
          .timeout(const Duration(seconds: 25));

      final data = jsonDecode(response.body);
      if (response.statusCode == 200 && data["status"] == "authenticated") {
        final user = data["user"] ?? {};
        final firstName = user["first_name"] as String? ?? "";
        final lastName = user["last_name"] as String? ?? "";
        final username = user["username"] as String?;
        final userId = user["id"]?.toString();
        final channelId = user["vault_channel_id"] as int?;

        await _saveUserSession(
          phone: phoneNumber,
          firstName: firstName,
          lastName: lastName,
          username: username,
          telegramUserId: userId,
          vaultChannelId: channelId,
        );

        return AuthState(
          status: AuthStatus.authenticated,
          phoneNumber: phoneNumber,
          vaultChannelId: channelId,
          userName: firstName,
          lastName: lastName,
          username: username,
          telegramUserId: userId,
        );
      } else {
        return AuthState(
          status: AuthStatus.error,
          phoneNumber: phoneNumber,
          errorMessage: data["message"] ?? "Incorrect 2FA password.",
        );
      }
    } catch (e) {
      return AuthState(
        status: AuthStatus.error,
        phoneNumber: phoneNumber,
        errorMessage: "Network error verifying 2FA: $e",
      );
    }
  }

  Future<void> _saveUserSession({
    required String phone,
    required String firstName,
    required String lastName,
    String? username,
    String? telegramUserId,
    int? vaultChannelId,
  }) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(_keySessionActive, true);
    await prefs.setString(_keyPhone, phone);
    await prefs.setString(_keyFirstName, firstName);
    await prefs.setString(_keyLastName, lastName);
    if (username != null) await prefs.setString(_keyUsername, username);
    if (telegramUserId != null) await prefs.setString(_keyTelegramUserId, telegramUserId);
    if (vaultChannelId != null) await prefs.setInt(_keyVaultChannelId, vaultChannelId);

    await _secureStorage.write(key: TelegramConstants.keySessionToken, value: "auth_token_$phone");
    if (vaultChannelId != null) {
      await _secureStorage.write(key: TelegramConstants.keyVaultChannelId, value: vaultChannelId.toString());
    }
  }

  @override
  Future<void> logout({String? phoneNumber}) async {
    final prefs = await SharedPreferences.getInstance();
    final phone = phoneNumber ?? prefs.getString(_keyPhone);
    try {
      if (phone != null && phone.isNotEmpty) {
        await http
            .post(
              Uri.parse("${NetworkConfig.authUrl}/logout"),
              headers: {"Content-Type": "application/json", "X-Phone": phone},
              body: jsonEncode({"phone_number": phone}),
            )
            .timeout(const Duration(seconds: 4));
      }
    } catch (_) {}

    await prefs.remove(_keySessionActive);
    await prefs.remove(_keyPhone);
    await prefs.remove(_keyFirstName);
    await prefs.remove(_keyLastName);
    await prefs.remove(_keyUsername);
    await prefs.remove(_keyTelegramUserId);
    await prefs.remove(_keyVaultChannelId);

    await _secureStorage.delete(key: TelegramConstants.keySessionToken);
    await _secureStorage.delete(key: TelegramConstants.keyVaultChannelId);
  }

  @override
  Future<int> uploadChunk({
    required Uint8List encryptedBytes,
    required String fileName,
    required int chunkIndex,
    required int totalChunks,
    required int totalSize,
    String? userPhone,
    void Function(int uploadedBytes, int totalBytes)? onProgress,
  }) async {
    final queryParams = <String, String>{
      "fileName": fileName,
      "chunkIndex": chunkIndex.toString(),
      "totalChunks": totalChunks.toString(),
      "totalSize": totalSize.toString(),
    };
    if (userPhone != null && userPhone.isNotEmpty) {
      queryParams["phone"] = userPhone;
    }
    final uri = Uri.parse("${NetworkConfig.driveUrl}/upload_chunk").replace(queryParameters: queryParams);
    final headers = <String, String>{
      "Content-Type": "application/octet-stream",
      "X-Chunk-Index": chunkIndex.toString(),
      "X-Total-Chunks": totalChunks.toString(),
      "X-File-Name": Uri.encodeComponent(fileName),
      "X-File-Size": totalSize.toString(),
    };
    if (userPhone != null && userPhone.isNotEmpty) {
      headers["X-Phone"] = userPhone;
    }

    final response = await http
        .post(uri, headers: headers, body: encryptedBytes)
        .timeout(const Duration(seconds: 300));

    if (response.statusCode == 200) {
      final data = jsonDecode(response.body);
      final msgId = (data["telegram_message_id"] as num?)?.toInt() ??
          (data["telegramMessageId"] as num?)?.toInt();
      if (msgId != null && msgId > 0) return msgId;
      throw Exception("Bridge response missing telegram_message_id");
    } else if (response.statusCode == 429) {
      final data = jsonDecode(response.body);
      final waitSec = data["wait_seconds"] ?? 15;
      throw Exception("Telegram rate limit: Wait $waitSec seconds");
    } else {
      throw Exception("MTProto bridge upload rejected: HTTP ${response.statusCode}");
    }
  }

  @override
  Future<Uint8List> downloadChunk({
    required int messageId,
    String? userPhone,
  }) async {
    final queryParams = <String, String>{"message_id": messageId.toString()};
    if (userPhone != null && userPhone.isNotEmpty) {
      queryParams["phone"] = userPhone;
    }
    final uri = Uri.parse("${NetworkConfig.driveUrl}/download_chunk").replace(queryParameters: queryParams);
    final headers = <String, String>{};
    if (userPhone != null && userPhone.isNotEmpty) {
      headers["X-Phone"] = userPhone;
    }

    final response = await http.get(uri, headers: headers).timeout(const Duration(seconds: 300));
    if (response.statusCode == 200) {
      return response.bodyBytes;
    } else {
      throw Exception("MTProto bridge download error: ${response.statusCode}");
    }
  }

  @override
  Future<List<DriveItem>> syncFiles({String? userPhone}) async {
    final queryParams = <String, String>{};
    if (userPhone != null && userPhone.isNotEmpty) {
      queryParams["phone"] = userPhone;
    }
    final uri = Uri.parse("${NetworkConfig.driveUrl}/sync").replace(
      queryParameters: queryParams.isEmpty ? null : queryParams,
    );
    final headers = <String, String>{};
    if (userPhone != null && userPhone.isNotEmpty) {
      headers["X-Phone"] = userPhone;
    }
    final response = await http.get(uri, headers: headers).timeout(const Duration(seconds: 20));
    if (response.statusCode != 200) return const [];

    final data = jsonDecode(response.body);
    final rawItems = (data["items"] as List<dynamic>?) ?? [];
    final syncedItems = <DriveItem>[];
    for (final r in rawItems) {
      if (r is! Map<String, dynamic>) continue;
      final rawChunks = (r["chunks"] as List<dynamic>?) ?? [];
      final parsedChunks = <ChunkRecord>[];
      for (final c in rawChunks) {
        try {
          if (c is Map<String, dynamic>) {
            parsedChunks.add(ChunkRecord.fromJson(c));
          }
        } catch (_) {}
      }
      final msgId = (r["telegramMessageId"] as num?)?.toInt() ??
          (r["telegram_message_id"] as num?)?.toInt();
      final size = (r["size"] as num?)?.toInt() ?? 0;

      if (parsedChunks.isEmpty && msgId != null) {
        parsedChunks.add(ChunkRecord(
          index: 0,
          telegramMessageId: msgId,
          sha256Hash: "tg_verified",
          byteLength: size,
        ));
      }

      syncedItems.add(DriveItem(
        id: r["id"]?.toString() ?? "tg_file_$msgId",
        name: r["name"]?.toString() ?? "Telegram File",
        size: size,
        extension: r["extension"]?.toString() ?? "",
        isFolder: r["isFolder"] as bool? ?? false,
        isEncrypted: r["isEncrypted"] as bool? ?? true,
        uploadDate: DateTime.tryParse(r["uploadDate"]?.toString() ?? "") ?? DateTime.now(),
        telegramMessageId: msgId,
        directShareUrl: r["directShareUrl"]?.toString(),
        chunks: parsedChunks.isEmpty ? null : parsedChunks,
      ));
    }
    return syncedItems;
  }

  @override
  Future<bool> deleteMessages({required List<int> messageIds, String? userPhone}) async {
    if (messageIds.isEmpty) return true;
    try {
      final uri = Uri.parse("${NetworkConfig.driveUrl}/delete");
      final headers = <String, String>{"Content-Type": "application/json"};
      if (userPhone != null && userPhone.isNotEmpty) {
        headers["X-Phone"] = userPhone;
      }
      final response = await http
          .post(
            uri,
            headers: headers,
            body: jsonEncode({"phone_number": userPhone ?? "", "message_ids": messageIds}),
          )
          .timeout(const Duration(seconds: 30));
      return response.statusCode == 200;
    } catch (_) {
      return false;
    }
  }

  @override
  Future<bool> syncManifest({required Uint8List manifestEnvelope, String? userPhone}) async {
    try {
      final uri = Uri.parse("${NetworkConfig.driveUrl}/sync_manifest");
      final headers = <String, String>{"Content-Type": "application/octet-stream"};
      if (userPhone != null && userPhone.isNotEmpty) headers["X-Phone"] = userPhone;

      final response = await http
          .post(uri, headers: headers, body: manifestEnvelope)
          .timeout(const Duration(seconds: 25));
      return response.statusCode == 200;
    } catch (_) {
      return false;
    }
  }

  @override
  Future<Uint8List?> fetchManifest({String? userPhone}) async {
    try {
      final queryParams = <String, String>{};
      if (userPhone != null && userPhone.isNotEmpty) {
        queryParams["phone"] = userPhone;
      }
      final uri = Uri.parse("${NetworkConfig.driveUrl}/get_manifest").replace(
        queryParameters: queryParams.isEmpty ? null : queryParams,
      );
      final headers = <String, String>{};
      if (userPhone != null && userPhone.isNotEmpty) headers["X-Phone"] = userPhone;

      final response = await http.get(uri, headers: headers).timeout(const Duration(seconds: 25));
      if (response.statusCode == 200 && response.bodyBytes.isNotEmpty) {
        return response.bodyBytes;
      }
      return null;
    } catch (_) {
      return null;
    }
  }
}
