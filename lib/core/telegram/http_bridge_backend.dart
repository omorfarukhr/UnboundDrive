import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:http/http.dart' as http;
import 'package:shared_preferences/shared_preferences.dart';
import '../../features/auth/domain/models/auth_state.dart';
import '../constants/network_config.dart';
import '../constants/telegram_constants.dart';
import '../transfers/resumable_transfer_manager.dart';
import '../transfers/sealed_part.dart';
import '../streaming/part_reader.dart';
import 'bridge_session.dart';
import 'telegram_backend.dart';
import 'vault_messages.dart';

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
  TelegramLink get link => const TelegramLink();

  final StreamController<void> _sessionExpired = StreamController<void>.broadcast();
  BridgeLogin? _login;

  @override
  Stream<void> get sessionExpired => _sessionExpired.stream;

  Future<void> _expireSession() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(_keySessionActive, false);
    _sessionExpired.add(null);
  }

  Future<http.Response> _send(
    String? phone,
    Future<http.Response> Function(Map<String, String> headers) request,
  ) async {
    try {
      return await BridgeSession.send(phone, request);
    } on BridgeLoginRequired {
      await _expireSession();
      rethrow;
    }
  }

  @override
  Future<AuthState?> restoreSession() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final isActive = prefs.getBool(_keySessionActive) ?? false;
      final phone = prefs.getString(_keyPhone);

      if (!isActive || phone == null || phone.isEmpty) {
        return null;
      }
      if (!await BridgeSession.exists(phone)) {
        await _expireSession();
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
      final login = _login = await BridgeLogin.start(cleanPhone);
      return AuthState(
        status: AuthStatus.codeSent,
        phoneNumber: cleanPhone,
        phoneCodeHash: login.id,
        loginCode: login.code,
      );
    } catch (e) {
      return AuthState(status: AuthStatus.error, errorMessage: "$e");
    }
  }

  @override
  Future<AuthState> verifyCode({
    required String phoneNumber,
    required String phoneCodeHash,
    required String code,
  }) {
    final login = _login = BridgeLogin(phone: phoneNumber, id: phoneCodeHash);
    return _finishStep(login, () => login.submitCode(code));
  }

  @override
  Future<AuthState> verify2FA({
    required String phoneNumber,
    required String password,
  }) async {
    final login = _login;
    if (login == null || login.phone != phoneNumber) {
      return const AuthState(
        status: AuthStatus.error,
        errorMessage: "Login expired. Please request a new code.",
      );
    }
    return _finishStep(login, () => login.submitPassword(password));
  }

  Future<AuthState> _finishStep(
    BridgeLogin login,
    Future<Map<String, dynamic>?> Function() step,
  ) async {
    try {
      final user = await step();
      if (user == null) {
        return AuthState(
          status: AuthStatus.waitingFor2FA,
          phoneNumber: login.phone,
          phoneCodeHash: login.id,
        );
      }
      _login = null;
      final firstName = user["first_name"] as String? ?? "";
      final lastName = user["last_name"] as String? ?? "";
      final username = user["username"] as String?;
      final userId = user["id"]?.toString();
      final channelId = (user["vault_channel_id"] as num?)?.toInt();
      await _saveUserSession(
        phone: login.phone,
        firstName: firstName,
        lastName: lastName,
        username: username,
        telegramUserId: userId,
        vaultChannelId: channelId,
      );
      return AuthState(
        status: AuthStatus.authenticated,
        phoneNumber: login.phone,
        vaultChannelId: channelId,
        userName: firstName,
        lastName: lastName,
        username: username,
        telegramUserId: userId,
      );
    } catch (e) {
      return AuthState(
        status: AuthStatus.error,
        phoneNumber: login.phone,
        phoneCodeHash: login.id,
        errorMessage: "$e",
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
        await BridgeSession.send(
          phone,
          (headers) => http
              .post(Uri.parse("${NetworkConfig.authUrl}/logout"), headers: headers)
              .timeout(const Duration(seconds: 10)),
        );
      }
    } catch (_) {}
    if (phone != null) await BridgeSession.clear(phone);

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
  Future<UploadedMessage> uploadChunk({
    required SealedPart part,
    required String fileName,
    required String uploadId,
    required int chunkIndex,
    required int totalChunks,
    required int totalSize,
    String? userPhone,
    void Function(int uploadedBytes, int totalBytes)? onProgress,
  }) async {
    final queryParams = <String, String>{
      "fileName": fileName,
      "uploadId": uploadId,
      "chunkIndex": chunkIndex.toString(),
      "totalChunks": totalChunks.toString(),
      "totalSize": totalSize.toString(),
    };
    final uri = Uri.parse("${NetworkConfig.driveUrl}/upload_chunk").replace(queryParameters: queryParams);
    final headers = <String, String>{
      "Content-Type": "application/octet-stream",
      "X-Chunk-Index": chunkIndex.toString(),
      "X-Total-Chunks": totalChunks.toString(),
      "X-File-Name": Uri.encodeComponent(fileName),
      "X-File-Size": totalSize.toString(),
    };

    final body = await part.bytes();
    final response = await _send(
      userPhone,
      (auth) => http
          .post(uri, headers: {...headers, ...auth}, body: body)
          // Enough for 32 KB/s. The bridge answers when Telegram has the file
          .timeout(Duration(seconds: 120 + body.length ~/ (32 * 1024))),
    );

    if (response.statusCode == 200) {
      final data = jsonDecode(response.body);
      final msgId = (data["telegram_message_id"] as num?)?.toInt() ??
          (data["telegramMessageId"] as num?)?.toInt();
      if (msgId != null && msgId > 0) {
        return UploadedMessage(messageId: msgId, chatId: (data["chat_id"] as num?)?.toInt());
      }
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
  bool get canStream => false;

  @override
  Future<PartReader> openPart({required VaultMessageRef message, String? userPhone}) =>
      throw UnsupportedError("The bridge sends whole parts.");

  @override
  Future<Uint8List> downloadChunk({
    required VaultMessageRef message,
    String? userPhone,
    void Function(int receivedBytes, int totalBytes)? onProgress,
  }) async {
    final queryParams = <String, String>{
      "message_id": toServerMessageId(message.messageId).toString(),
      "file_name": message.fileName,
      if (message.chatId != null) "chat_id": message.chatId.toString(),
      if (message.partCount != null) "part_count": message.partCount.toString(),
    };
    final uri = Uri.parse("${NetworkConfig.driveUrl}/download_chunk").replace(queryParameters: queryParams);

    final response = await _send(
      userPhone,
      (auth) => http.get(uri, headers: auth).timeout(const Duration(seconds: 300)),
    );
    if (response.statusCode == 200) {
      return response.bodyBytes;
    } else if (response.statusCode == 404) {
      throw Exception("'${message.fileName}' was not found in Telegram, or some of its parts are missing (404).");
    } else {
      throw Exception("MTProto bridge download error: ${response.statusCode}");
    }
  }

  @override
  Future<VaultScan> scanVault({String? userPhone}) async {
    // The bridge scans the whole vault, not just the latest messages
    final response = await _send(
      userPhone,
      (auth) => http
          .get(Uri.parse("${NetworkConfig.driveUrl}/sync"), headers: auth)
          .timeout(const Duration(seconds: 60)),
    );
    if (response.statusCode != 200) {
      throw Exception("Could not read the vault: HTTP ${response.statusCode}");
    }

    final data = jsonDecode(response.body);
    final messages = <VaultMessage>[];
    for (final m in (data["messages"] as List<dynamic>?) ?? const []) {
      if (m is! Map<String, dynamic>) continue;
      final id = (m["id"] as num?)?.toInt();
      final chatId = (m["chat_id"] as num?)?.toInt();
      if (id == null || chatId == null) continue;
      messages.add(VaultMessage(
        messageId: id,
        chatId: chatId,
        caption: m["caption"]?.toString() ?? "",
        fileName: m["file_name"]?.toString() ?? "",
        size: (m["size"] as num?)?.toInt() ?? 0,
        date: DateTime.tryParse(m["date"]?.toString() ?? "")?.toLocal() ?? DateTime.now(),
      ));
    }
    return VaultScan(
      messages: messages,
      chats: [
        for (final c in (data["chats"] as List<dynamic>?) ?? const [])
          ChatScan(
            chatId: (c["chat_id"] as num).toInt(),
            messageIds: {for (final id in c["message_ids"] as List<dynamic>) (id as num).toInt()},
            complete: c["complete"] as bool,
          ),
      ],
    );
  }

  static String _encodeRefs(List<VaultMessageRef> messages) => jsonEncode({
        "messages": [
          for (final m in messages)
            {
              "message_id": toServerMessageId(m.messageId),
              "chat_id": m.chatId,
              "file_name": m.fileName,
            },
        ],
      });

  @override
  Future<List<bool>> messagesExist({
    required List<VaultMessageRef> messages,
    String? userPhone,
  }) async {
    if (messages.isEmpty) return const [];
    final response = await _send(
      userPhone,
      (auth) => http
          .post(
            Uri.parse("${NetworkConfig.driveUrl}/exists"),
            headers: {"Content-Type": "application/json", ...auth},
            body: _encodeRefs(messages),
          )
          .timeout(const Duration(seconds: 60)),
    );
    if (response.statusCode != 200) {
      throw Exception("Could not check the uploaded parts: HTTP ${response.statusCode}");
    }
    return (jsonDecode(response.body)["exists"] as List<dynamic>).cast<bool>();
  }

  @override
  Future<bool> deleteMessages({required List<VaultMessageRef> messages, String? userPhone}) async {
    if (messages.isEmpty) return true;
    try {
      final uri = Uri.parse("${NetworkConfig.driveUrl}/delete");
      final response = await _send(
        userPhone,
        (auth) => http
            .post(
              uri,
              headers: {"Content-Type": "application/json", ...auth},
              body: _encodeRefs(messages),
            )
            .timeout(const Duration(seconds: 30)),
      );
      return response.statusCode == 200;
    } catch (_) {
      return false;
    }
  }

  @override
  Future<bool> syncManifest({required Uint8List manifestEnvelope, String? userPhone}) async {
    try {
      final uri = Uri.parse("${NetworkConfig.driveUrl}/sync_manifest");
      final response = await _send(
        userPhone,
        (auth) => http
            .post(uri, headers: {"Content-Type": "application/octet-stream", ...auth}, body: manifestEnvelope)
            .timeout(const Duration(seconds: 25)),
      );
      return response.statusCode == 200;
    } catch (_) {
      return false;
    }
  }

  @override
  Future<Uint8List?> fetchManifest({int skip = 0, String? userPhone}) async {
    final response = await _send(
      userPhone,
      (auth) => http
          .get(Uri.parse("${NetworkConfig.driveUrl}/get_manifest?skip=$skip"), headers: auth)
          .timeout(const Duration(seconds: 25)),
    );
    if (response.statusCode == 404) return null;
    if (response.statusCode != 200) {
      throw Exception("Could not read the file list: HTTP ${response.statusCode}");
    }
    return response.bodyBytes;
  }
}
