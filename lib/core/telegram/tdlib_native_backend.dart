import 'dart:async';
import 'dart:io' as io;
import 'dart:typed_data';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:tdlib/td_runtime.dart' as td;
import '../../features/auth/domain/models/auth_state.dart';
import '../../features/drive/domain/models/drive_item.dart';
import '../constants/telegram_constants.dart';
import '../transfers/resumable_transfer_manager.dart';
import 'http_bridge_backend.dart';
import 'telegram_backend.dart';

TelegramVaultBackend createTelegramBackend() {
  if (io.Platform.isAndroid || io.Platform.isIOS) {
    return TdlibNativeBackend();
  }
  // Desktop / flutter test environments fall back cleanly to HttpBridgeBackend
  return HttpBridgeBackend();
}

class TdlibNativeBackend implements TelegramVaultBackend {
  final FlutterSecureStorage _secureStorage;

  static const String _keySessionActive = "ubd_session_active";
  static const String _keyPhone = "ubd_phone";
  static const String _keyFirstName = "ubd_first_name";
  static const String _keyLastName = "ubd_last_name";
  static const String _keyUsername = "ubd_username";
  static const String _keyTelegramUserId = "ubd_telegram_user_id";
  static const String _keyVaultChannelId = "ubd_vault_channel_id";

  static const int _defaultApiId = 2040;
  static const String _defaultApiHash = "b18441a1ff607e10a989891a5462e627";

  td.TdRuntime? _runtime;
  td.TdClient? _client;
  String? _activePhoneDigits;
  td.AuthorizationState? _latestAuthState;
  StreamSubscription<td.AuthorizationState>? _authSub;
  final StreamController<td.AuthorizationState> _authBroadcast =
      StreamController<td.AuthorizationState>.broadcast();

  int? _vaultChatId;
  final Set<int> _allVaultChatIds = <int>{};
  int? _savedMessagesChatId;
  Future<int?>? _ensuringChannelFuture;

  TdlibNativeBackend({FlutterSecureStorage? secureStorage})
      : _secureStorage = secureStorage ?? const FlutterSecureStorage();

  @override
  bool get isNativeTdlib => true;

  String _digitsOnly(String phone) => phone.replaceAll(RegExp(r'\D'), '');

  Future<td.TdRuntime> _ensureRuntime() async {
    final rt = _runtime ??= await td.TdRuntime.start(
      logVerbosityLevel: 1,
      checkVersion: false,
      defaultTimeout: const Duration(seconds: 45),
    );
    await rt.ensureReceiving();
    return rt;
  }

  Future<void> _closeCurrentClient() async {
    await _authSub?.cancel();
    _authSub = null;
    final old = _client;
    _client = null;
    _activePhoneDigits = null;
    _latestAuthState = null;
    _vaultChatId = null;
    _allVaultChatIds.clear();
    _savedMessagesChatId = null;
    _ensuringChannelFuture = null;
    if (old != null && !old.isClosed) {
      try {
        await old.close(timeout: const Duration(seconds: 5));
      } catch (_) {}
    }
  }

  Future<td.TdClient> _ensureClientForPhone(
    String phone, {
    int apiId = _defaultApiId,
    String apiHash = _defaultApiHash,
  }) async {
    final digits = _digitsOnly(phone);
    if (digits.isEmpty) {
      throw ArgumentError("Valid phone number required.");
    }

    final rt = await _ensureRuntime();

    if (_client != null && !_client!.isClosed && _activePhoneDigits == digits) {
      return _client!;
    }

    await _closeCurrentClient();

    final client = rt.createClient();
    _client = client;
    _activePhoneDigits = digits;

    final appDir = await getApplicationDocumentsDirectory();
    final baseDir = "${appDir.path}/.tdlib_vault/$digits";
    await io.Directory("$baseDir/db").create(recursive: true);
    await io.Directory("$baseDir/files").create(recursive: true);

    final readyCompleter = Completer<void>();
    bool paramsSent = false;

    _authSub = client.authorizationStates.listen((state) async {
      _latestAuthState = state;
      if (!_authBroadcast.isClosed) {
        _authBroadcast.add(state);
      }

      if (state is td.AuthorizationStateWaitTdlibParameters && !paramsSent) {
        paramsSent = true;
        try {
          await client.invoke(td.SetTdlibParameters(
            useTestDc: false,
            databaseDirectory: "$baseDir/db",
            filesDirectory: "$baseDir/files",
            databaseEncryptionKey: "",
            useFileDatabase: true,
            useChatInfoDatabase: true,
            useMessageDatabase: true,
            useSecretChats: false,
            apiId: apiId,
            apiHash: apiHash,
            systemLanguageCode: "en",
            deviceModel: io.Platform.isAndroid ? "Android Device" : "Mobile",
            systemVersion: io.Platform.operatingSystemVersion,
            applicationVersion: "2.0.0",
          ));
        } catch (e) {
          if (!readyCompleter.isCompleted) readyCompleter.completeError(e);
        }
      } else if (state is td.AuthorizationStateWaitPhoneNumber ||
          state is td.AuthorizationStateWaitCode ||
          state is td.AuthorizationStateWaitPassword ||
          state is td.AuthorizationStateReady) {
        if (!readyCompleter.isCompleted) readyCompleter.complete();
      }
    });

    await readyCompleter.future.timeout(const Duration(seconds: 25));
    return client;
  }

  Future<td.AuthorizationState> _waitForAuthChange({
    required bool Function(td.AuthorizationState) predicate,
    Duration timeout = const Duration(seconds: 30),
  }) async {
    final current = _latestAuthState;
    if (current != null && predicate(current)) return current;
    return _authBroadcast.stream.firstWhere(predicate).timeout(timeout);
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

      final storedApiId = await _secureStorage.read(key: TelegramConstants.keyApiId);
      final storedApiHash = await _secureStorage.read(key: TelegramConstants.keyApiHash);
      final apiId = int.tryParse(storedApiId ?? "") ?? _defaultApiId;
      final apiHash = (storedApiHash != null && storedApiHash.isNotEmpty)
          ? storedApiHash
          : _defaultApiHash;

      final client = await _ensureClientForPhone(phone, apiId: apiId, apiHash: apiHash);
      if (_latestAuthState is! td.AuthorizationStateReady) {
        // Wait briefly in case TDLib is still transitioning from WaitTdlibParameters -> Ready
        try {
          await _waitForAuthChange(
            predicate: (s) =>
                s is td.AuthorizationStateReady || s is td.AuthorizationStateWaitPhoneNumber,
            timeout: const Duration(seconds: 8),
          );
        } catch (_) {}
      }

      if (_latestAuthState is td.AuthorizationStateReady) {
        return await _finalizeAuthenticatedSession(client, phone);
      }
      return null;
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
    final parsedApiId = int.tryParse(apiId) ?? _defaultApiId;
    final cleanApiHash = apiHash.isNotEmpty ? apiHash : _defaultApiHash;

    await _secureStorage.write(key: TelegramConstants.keyApiId, value: parsedApiId.toString());
    await _secureStorage.write(key: TelegramConstants.keyApiHash, value: cleanApiHash);

    try {
      var client = await _ensureClientForPhone(
        cleanPhone,
        apiId: parsedApiId,
        apiHash: cleanApiHash,
      );

      // If client was already logged in from a previous session, log out first
      // so user gets a clean OTP verification flow when logging in via LoginScreen.
      if (_latestAuthState is td.AuthorizationStateReady) {
        try {
          await client.invoke(const td.LogOut());
          await _closeCurrentClient();
          final appDir = await getApplicationDocumentsDirectory();
          final dir = io.Directory("${appDir.path}/.tdlib_vault/${_digitsOnly(cleanPhone)}");
          if (await dir.exists()) await dir.delete(recursive: true);
          client = await _ensureClientForPhone(
            cleanPhone,
            apiId: parsedApiId,
            apiHash: cleanApiHash,
          );
        } catch (_) {}
      }

      await client.invoke(td.SetAuthenticationPhoneNumber(phoneNumber: cleanPhone));

      final nextState = await _waitForAuthChange(
        predicate: (s) =>
            s is td.AuthorizationStateWaitCode ||
            s is td.AuthorizationStateWaitPassword ||
            s is td.AuthorizationStateReady,
      );

      if (nextState is td.AuthorizationStateWaitCode) {
        return AuthState(
          status: AuthStatus.codeSent,
          phoneNumber: cleanPhone,
          phoneCodeHash: "tdlib_native",
        );
      } else if (nextState is td.AuthorizationStateWaitPassword) {
        return AuthState(
          status: AuthStatus.waitingFor2FA,
          phoneNumber: cleanPhone,
          phoneCodeHash: "tdlib_native",
        );
      } else {
        return await _finalizeAuthenticatedSession(client, cleanPhone);
      }
    } on td.TdException catch (e) {
      return AuthState(
        status: AuthStatus.error,
        errorMessage: "Telegram error (${e.code}): ${e.message}",
      );
    } catch (e) {
      return AuthState(
        status: AuthStatus.error,
        errorMessage: "Direct Telegram connection failed: $e",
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
      final client = await _ensureClientForPhone(phoneNumber);
      await client
          .invoke(td.CheckAuthenticationCode(code: code.trim()))
          .timeout(const Duration(seconds: 25));

      final nextState = await _waitForAuthChange(
        predicate: (s) =>
            s is td.AuthorizationStateReady ||
            s is td.AuthorizationStateWaitPassword ||
            s is td.AuthorizationStateWaitRegistration ||
            s is td.AuthorizationStateClosed,
        timeout: const Duration(seconds: 25),
      );

      if (nextState is td.AuthorizationStateWaitPassword) {
        return AuthState(
          status: AuthStatus.waitingFor2FA,
          phoneNumber: phoneNumber,
          phoneCodeHash: phoneCodeHash,
        );
      }
      if (nextState is td.AuthorizationStateWaitRegistration) {
        return AuthState(
          status: AuthStatus.error,
          phoneNumber: phoneNumber,
          phoneCodeHash: phoneCodeHash,
          errorMessage: "This phone number is not registered on Telegram yet. Please sign up in the official Telegram app first.",
        );
      }
      if (nextState is td.AuthorizationStateClosed) {
        return AuthState(
          status: AuthStatus.error,
          phoneNumber: phoneNumber,
          phoneCodeHash: phoneCodeHash,
          errorMessage: "Telegram session closed unexpectedly. Please try again.",
        );
      }
      return await _finalizeAuthenticatedSession(client, phoneNumber);
    } on td.TdException catch (e) {
      return AuthState(
        status: AuthStatus.error,
        phoneNumber: phoneNumber,
        phoneCodeHash: phoneCodeHash,
        errorMessage: e.message == "PHONE_CODE_INVALID"
            ? "Invalid verification code. Please check your Telegram app."
            : "Telegram error (${e.code}): ${e.message}",
      );
    } catch (e) {
      return AuthState(
        status: AuthStatus.error,
        phoneNumber: phoneNumber,
        phoneCodeHash: phoneCodeHash,
        errorMessage: "Verification error: $e",
      );
    }
  }

  @override
  Future<AuthState> verify2FA({
    required String phoneNumber,
    required String password,
  }) async {
    try {
      final client = await _ensureClientForPhone(phoneNumber);
      await client
          .invoke(td.CheckAuthenticationPassword(password: password))
          .timeout(const Duration(seconds: 25));

      await _waitForAuthChange(
        predicate: (s) =>
            s is td.AuthorizationStateReady || s is td.AuthorizationStateClosed,
        timeout: const Duration(seconds: 25),
      );

      return await _finalizeAuthenticatedSession(client, phoneNumber);
    } on td.TdException catch (e) {
      return AuthState(
        status: AuthStatus.error,
        phoneNumber: phoneNumber,
        errorMessage: e.message == "PASSWORD_HASH_INVALID"
            ? "Incorrect 2FA password."
            : "Telegram error (${e.code}): ${e.message}",
      );
    } catch (e) {
      return AuthState(
        status: AuthStatus.error,
        phoneNumber: phoneNumber,
        errorMessage: "2FA verification error: $e",
      );
    }
  }

  Future<AuthState> _finalizeAuthenticatedSession(td.TdClient client, String phone) async {
    final me = await client.invoke(const td.GetMe()).timeout(const Duration(seconds: 15));
    // Grab Saved Messages chat ID quickly without blocking login on full chat-list sync
    int? quickChatId;
    try {
      final saved = await client
          .invoke(td.CreatePrivateChat(userId: me.id, force: false))
          .timeout(const Duration(seconds: 5));
      _savedMessagesChatId = saved.id;
      quickChatId = saved.id;
    } catch (_) {}

    final username = me.usernames?.activeUsernames.isNotEmpty == true
        ? me.usernames!.activeUsernames.first
        : null;

    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(_keySessionActive, true);
    await prefs.setString(_keyPhone, phone);
    await prefs.setString(_keyFirstName, me.firstName);
    await prefs.setString(_keyLastName, me.lastName);
    if (username != null) {
      await prefs.setString(_keyUsername, username);
    } else {
      await prefs.remove(_keyUsername);
    }
    await prefs.setString(_keyTelegramUserId, me.id.toString());
    if (quickChatId != null) {
      await prefs.setInt(_keyVaultChannelId, quickChatId);
      await _secureStorage.write(key: TelegramConstants.keyVaultChannelId, value: quickChatId.toString());
    }
    await _secureStorage.write(key: TelegramConstants.keySessionToken, value: "tdlib_$phone");

    return AuthState(
      status: AuthStatus.authenticated,
      phoneNumber: phone,
      vaultChannelId: quickChatId,
      userName: me.firstName,
      lastName: me.lastName,
      username: username,
      telegramUserId: me.id.toString(),
    );
  }

  Future<List<int>> _findAllVaultInChatIds(td.TdClient client, List<int> chatIds) async {
    if (chatIds.isEmpty) return const [];
    final found = <int>[];
    for (int i = 0; i < chatIds.length; i += 25) {
      final batch = chatIds.skip(i).take(25);
      final chats = await Future.wait(batch.map((id) async {
        try {
          return await client.invoke(td.GetChat(chatId: id)).timeout(const Duration(seconds: 6));
        } catch (_) {
          return null;
        }
      }));
      for (final chat in chats) {
        if (chat == null) continue;
        final type = chat.type;
        if (type is td.ChatTypeSupergroup &&
            type.isChannel &&
            chat.title.contains("UnboundDrive Personal Vault")) {
          found.add(chat.id);
        }
      }
    }
    return found;
  }

  Future<int?> _ensureVaultChannel(td.TdClient client, [int? userId]) {
    if (_vaultChatId != null) return Future.value(_vaultChatId);
    return _ensuringChannelFuture ??= _doEnsureVaultChannel(client, userId)
        .whenComplete(() => _ensuringChannelFuture = null);
  }

  Future<int?> _doEnsureVaultChannel(td.TdClient client, [int? userId]) async {
    try {
      final meId = userId ?? (await client.invoke(const td.GetMe()).timeout(const Duration(seconds: 10))).id;
      try {
        final saved = await client
            .invoke(td.CreatePrivateChat(userId: meId, force: false))
            .timeout(const Duration(seconds: 5));
        _savedMessagesChatId = saved.id;
      } catch (_) {}

      // 1. Load chat list from Telegram servers so all existing vault channels are visible
      for (int i = 0; i < 2; i++) {
        try {
          await client.invoke(const td.LoadChats(limit: 100)).timeout(const Duration(seconds: 10));
        } catch (_) {
          break;
        }
      }

      // 2. Scan main chat list + server search
      final candidateIds = <int>{};
      try {
        final chats = await client.invoke(const td.GetChats(limit: 200)).timeout(const Duration(seconds: 10));
        candidateIds.addAll(chats.chatIds);
      } catch (_) {}
      try {
        final serverRes = await client
            .invoke(const td.SearchChatsOnServer(query: "UnboundDrive Personal Vault", limit: 20))
            .timeout(const Duration(seconds: 10));
        candidateIds.addAll(serverRes.chatIds);
      } catch (_) {}

      final matchingVaults = await _findAllVaultInChatIds(client, candidateIds.toList());
      if (matchingVaults.isNotEmpty) {
        _allVaultChatIds.addAll(matchingVaults);
        _vaultChatId = matchingVaults.first;
        return _vaultChatId;
      }

      // 3. Create strictly private UnboundDrive channel if none exists yet
      final created = await client
          .invoke(const td.CreateNewSupergroupChat(
            title: "UnboundDrive Personal Vault",
            isForum: false,
            isChannel: true,
            description: "Strictly Private Zero-Knowledge Vault Storage for UnboundDrive. Do not delete.",
            messageAutoDeleteTime: 0,
            forImport: false,
          ))
          .timeout(const Duration(seconds: 15));
      _allVaultChatIds.add(created.id);
      _vaultChatId = created.id;
      return _vaultChatId;
    } catch (_) {
      return _savedMessagesChatId;
    }
  }

  Future<td.TdClient> _getReadyClient(String? userPhone) async {
    final prefs = await SharedPreferences.getInstance();
    final phone = (userPhone != null && userPhone.isNotEmpty)
        ? userPhone
        : prefs.getString(_keyPhone);
    if (phone == null || phone.isEmpty) {
      throw StateError("Unauthorized. Please log in to Telegram first.");
    }
    final client = await _ensureClientForPhone(phone);
    if (_latestAuthState is! td.AuthorizationStateReady) {
      await _waitForAuthChange(
        predicate: (s) => s is td.AuthorizationStateReady,
        timeout: const Duration(seconds: 20),
      );
    }
    await _ensureVaultChannel(client);
    return client;
  }

  @override
  Future<void> logout({String? phoneNumber}) async {
    final prefs = await SharedPreferences.getInstance();
    final phone = phoneNumber ?? prefs.getString(_keyPhone);

    try {
      if (_client != null && !_client!.isClosed) {
        await _client!.invoke(const td.LogOut()).timeout(const Duration(seconds: 5));
      }
    } catch (_) {}

    await _closeCurrentClient();

    if (phone != null && phone.isNotEmpty) {
      try {
        final appDir = await getApplicationDocumentsDirectory();
        final dir = io.Directory("${appDir.path}/.tdlib_vault/${_digitsOnly(phone)}");
        if (await dir.exists()) await dir.delete(recursive: true);
      } catch (_) {}
    }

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
    final client = await _getReadyClient(userPhone);
    final primaryChatId = _vaultChatId ?? _savedMessagesChatId;
    if (primaryChatId == null) {
      throw StateError("No Telegram vault channel available.");
    }

    final tempDir = await getTemporaryDirectory();
    final tempFile = io.File(
      "${tempDir.path}/ubd_up_${DateTime.now().microsecondsSinceEpoch}_$chunkIndex.ubd",
    );
    await tempFile.writeAsBytes(encryptedBytes, flush: true);

    final caption = totalChunks == 1
        ? "#unbound_vault $fileName"
        : "#unbound_chunk $fileName [part ${chunkIndex + 1}/$totalChunks]";

    try {
      return await _sendDocumentWithProgress(
        client: client,
        chatId: primaryChatId,
        filePath: tempFile.path,
        caption: caption,
        totalBytes: encryptedBytes.length,
        onProgress: onProgress,
      );
    } catch (e) {
      // Fallback to Saved Messages if channel upload fails due to permission/channel error
      if (_savedMessagesChatId != null && _savedMessagesChatId != primaryChatId) {
        return await _sendDocumentWithProgress(
          client: client,
          chatId: _savedMessagesChatId!,
          filePath: tempFile.path,
          caption: caption,
          totalBytes: encryptedBytes.length,
          onProgress: onProgress,
        );
      }
      rethrow;
    } finally {
      try {
        if (await tempFile.exists()) await tempFile.delete();
      } catch (_) {}
    }
  }

  Future<int> _sendDocumentWithProgress({
    required td.TdClient client,
    required int chatId,
    required String filePath,
    required String caption,
    required int totalBytes,
    void Function(int uploadedBytes, int totalBytes)? onProgress,
  }) async {
    int? tempMessageId;
    int? tdFileId;
    final sentCompleter = Completer<int>();
    final bufferedSucceeded = <int, int>{};
    final bufferedFailed = <int, String>{};

    final sub = client.updates.listen((update) {
      if (update is td.UpdateMessageSendSucceeded) {
        if (tempMessageId == null) {
          bufferedSucceeded[update.oldMessageId] = update.message.id;
        } else if (update.oldMessageId == tempMessageId) {
          if (!sentCompleter.isCompleted) sentCompleter.complete(update.message.id);
        }
      } else if (update is td.UpdateMessageSendFailed) {
        final msg = "Telegram upload failed (${update.error.code}): ${update.error.message}";
        if (tempMessageId == null) {
          bufferedFailed[update.oldMessageId] = msg;
        } else if (update.oldMessageId == tempMessageId) {
          if (!sentCompleter.isCompleted) sentCompleter.completeError(Exception(msg));
        }
      } else if (update is td.UpdateFile && tdFileId != null && update.file.id == tdFileId) {
        final uploaded = update.file.remote.uploadedSize;
        final expected = update.file.expectedSize > 0 ? update.file.expectedSize : totalBytes;
        onProgress?.call(uploaded, expected);
      }
    });

    try {
      final pendingMsg = await client.invoke(td.SendMessage(
        chatId: chatId,
        inputMessageContent: td.InputMessageDocument(
          document: td.InputFileLocal(path: filePath),
          disableContentTypeDetection: true,
          caption: td.FormattedText(text: caption, entities: const []),
        ),
      ));
      tempMessageId = pendingMsg.id;
      tdFileId = _extractFileFromMessage(pendingMsg)?.id;

      // Immediately handle any events that fired before pendingMsg resolved
      if (bufferedSucceeded.containsKey(tempMessageId)) {
        onProgress?.call(totalBytes, totalBytes);
        return bufferedSucceeded[tempMessageId]!;
      }
      if (bufferedFailed.containsKey(tempMessageId)) {
        throw Exception(bufferedFailed[tempMessageId]!);
      }
      if (pendingMsg.sendingState == null) {
        onProgress?.call(totalBytes, totalBytes);
        return pendingMsg.id;
      }

      final finalMsgId = await sentCompleter.future.timeout(const Duration(minutes: 10));
      onProgress?.call(totalBytes, totalBytes);
      return finalMsgId;
    } finally {
      await sub.cancel();
    }
  }

  td.File? _extractFileFromMessage(td.Message msg) {
    final content = msg.content;
    if (content is td.MessageDocument) return content.document.document;
    if (content is td.MessageVideo) return content.video.video;
    if (content is td.MessageAudio) return content.audio.audio;
    if (content is td.MessagePhoto && content.photo.sizes.isNotEmpty) {
      return content.photo.sizes.last.photo;
    }
    return null;
  }

  @override
  Future<Uint8List> downloadChunk({
    required int messageId,
    String? userPhone,
  }) async {
    final client = await _getReadyClient(userPhone);
    final candidates = <int>{
      ..._allVaultChatIds,
      if (_vaultChatId != null) _vaultChatId!,
      if (_savedMessagesChatId != null) _savedMessagesChatId!,
    }.toList();

    td.Message? targetMsg;
    for (final chatId in candidates) {
      try {
        targetMsg = await client.invoke(td.GetMessage(chatId: chatId, messageId: messageId));
        break;
      } catch (_) {}
    }

    if (targetMsg == null) {
      throw Exception("Telegram message $messageId not found (404).");
    }

    final fileObj = _extractFileFromMessage(targetMsg);
    if (fileObj == null) {
      throw Exception("Message $messageId has no downloadable media.");
    }

    final downloaded = await client.invoke(
      td.DownloadFile(
        fileId: fileObj.id,
        priority: 32,
        offset: 0,
        limit: 0,
        synchronous: true,
      ),
      timeout: const Duration(minutes: 10),
    );

    if (!downloaded.local.isDownloadingCompleted || downloaded.local.path.isEmpty) {
      throw Exception("TDLib download did not finish for file ${fileObj.id}");
    }

    return await io.File(downloaded.local.path).readAsBytes();
  }

  @override
  Future<List<DriveItem>> syncFiles({String? userPhone}) async {
    final client = await _getReadyClient(userPhone);
    final candidates = <int>{
      ..._allVaultChatIds,
      if (_vaultChatId != null) _vaultChatId!,
      if (_savedMessagesChatId != null) _savedMessagesChatId!,
    }.toList();

    final fileMap = <String, _SyncGroup>{};
    final partRegex = RegExp(r'\[part\s+(\d+)\s*/\s*(\d+)\]');

    for (final chatId in candidates) {
      int fromMsgId = 0;
      int seenCount = 0;
      for (int page = 0; page < 25; page++) {
        td.Messages history;
        try {
          history = await client
              .invoke(td.GetChatHistory(
                chatId: chatId,
                fromMessageId: fromMsgId,
                offset: 0,
                limit: 100,
                onlyLocal: false,
              ))
              .timeout(const Duration(seconds: 15));
        } catch (_) {
          break;
        }
        if (history.messages.isEmpty) break;
        final nextFromId = history.messages.last.id;
        if (nextFromId == fromMsgId && page > 0) break;
        fromMsgId = nextFromId;

        for (final msg in history.messages) {
          seenCount++;
          final content = msg.content;
          String caption = "";
          String rawFileName = "";
          int fileSize = 0;
          bool isPhoto = false;

          if (content is td.MessageDocument) {
            caption = content.caption.text;
            rawFileName = content.document.fileName;
            fileSize = content.document.document.size;
          } else if (content is td.MessageVideo) {
            caption = content.caption.text;
            rawFileName = content.video.fileName;
            fileSize = content.video.video.size;
          } else if (content is td.MessageAudio) {
            caption = content.caption.text;
            rawFileName = content.audio.fileName;
            fileSize = content.audio.audio.size;
          } else if (content is td.MessagePhoto && content.photo.sizes.isNotEmpty) {
            caption = content.caption.text;
            final largest = content.photo.sizes.last.photo;
            fileSize = largest.size;
            rawFileName = "Photo_${msg.id}.jpg";
            isPhoto = true;
          } else {
            continue;
          }

          if (caption.contains("#unbound_manifest_v1") || caption.contains("#unbound_share")) {
            continue;
          }

          String fileName = "";
          if (caption.contains("#unbound_vault")) {
            fileName = caption.replaceAll("#unbound_vault", "").trim().split(" [part").first.trim();
          } else if (caption.contains("#unbound_chunk")) {
            fileName = caption.replaceAll("#unbound_chunk", "").trim().split(" [part").first.trim();
          } else if (rawFileName.isNotEmpty) {
            fileName = rawFileName.replaceAll(".ubd", "");
          } else if (caption.trim().isNotEmpty) {
            fileName = caption.trim().split('\n').first;
          } else if (isPhoto) {
            fileName = "Photo_${msg.id}.jpg";
          }

          if (fileName.isEmpty || fileName == "vault_ledger") {
            continue;
          }

          final match = partRegex.firstMatch(caption);
          final partIndex = match != null ? int.parse(match.group(1)!) - 1 : 0;
          final totalParts = match != null ? int.parse(match.group(2)!) : 1;
          final msgDate = DateTime.fromMillisecondsSinceEpoch(msg.date * 1000);

          final chunk = ChunkRecord(
            index: partIndex,
            telegramMessageId: msg.id,
            sha256Hash: "tg_verified",
            byteLength: fileSize,
          );

          final existing = fileMap[fileName];
          if (existing == null) {
            fileMap[fileName] = _SyncGroup(
              minId: msg.id,
              totalParts: totalParts,
              totalSize: fileSize,
              date: msgDate,
              chunksByIndex: {partIndex: chunk},
            );
          } else if (totalParts > 1 &&
              caption.contains("[part") &&
              !existing.chunksByIndex.containsKey(partIndex)) {
            existing.chunksByIndex[partIndex] = chunk;
            existing.totalSize += fileSize;
            if (msg.id < existing.minId) existing.minId = msg.id;
          }
        }
        if (seenCount >= 500) break;
      }
    }

    final items = <DriveItem>[];
    for (final entry in fileMap.entries) {
      final name = entry.key;
      final group = entry.value;
      final ext = name.contains(".") ? name.split(".").last.toLowerCase() : "";
      final orderedKeys = group.chunksByIndex.keys.toList()..sort();
      final orderedChunks = orderedKeys.map((k) => group.chunksByIndex[k]!).toList();

      items.add(DriveItem(
        id: "tg_file_${group.minId}",
        name: name,
        size: group.totalSize,
        extension: ext,
        isFolder: false,
        isEncrypted: true,
        uploadDate: group.date,
        telegramMessageId: group.minId,
        chunks: orderedChunks,
      ));
    }
    return items;
  }

  @override
  Future<bool> deleteMessages({required List<int> messageIds, String? userPhone}) async {
    if (messageIds.isEmpty) return true;
    try {
      final client = await _getReadyClient(userPhone);
      for (final chatId in {
        ..._allVaultChatIds,
        if (_vaultChatId != null) _vaultChatId!,
        if (_savedMessagesChatId != null) _savedMessagesChatId!,
      }) {
        try {
          await client.invoke(td.DeleteMessages(
            chatId: chatId,
            messageIds: messageIds,
            revoke: true,
          ));
        } catch (_) {}
      }
      return true;
    } catch (_) {
      return false;
    }
  }

  @override
  Future<bool> syncManifest({required Uint8List manifestEnvelope, String? userPhone}) async {
    try {
      final client = await _getReadyClient(userPhone);
      final chatId = _vaultChatId ?? _savedMessagesChatId;
      if (chatId == null) return false;

      final tempDir = await getTemporaryDirectory();
      final tempFile = io.File("${tempDir.path}/vault_ledger_${DateTime.now().microsecondsSinceEpoch}.ubd");
      await tempFile.writeAsBytes(manifestEnvelope, flush: true);

      try {
        final finalId = await _sendDocumentWithProgress(
          client: client,
          chatId: chatId,
          filePath: tempFile.path,
          caption: "#unbound_manifest_v1",
          totalBytes: manifestEnvelope.length,
        );
        try {
          await client.invoke(td.PinChatMessage(
            chatId: chatId,
            messageId: finalId,
            disableNotification: true,
            onlyForSelf: false,
          ));
        } catch (_) {}
        return true;
      } finally {
        try {
          if (await tempFile.exists()) await tempFile.delete();
        } catch (_) {}
      }
    } catch (_) {
      return false;
    }
  }

  @override
  Future<Uint8List?> fetchManifest({String? userPhone}) async {
    try {
      final client = await _getReadyClient(userPhone);
      final chatId = _vaultChatId ?? _savedMessagesChatId;
      if (chatId == null) return null;

      final found = await client.invoke(td.SearchChatMessages(
        chatId: chatId,
        query: "#unbound_manifest_v1",
        fromMessageId: 0,
        offset: 0,
        limit: 5,
      ));
      if (found.messages.isEmpty) return null;

      final fileObj = _extractFileFromMessage(found.messages.first);
      if (fileObj == null) return null;

      final downloaded = await client.invoke(td.DownloadFile(
        fileId: fileObj.id,
        priority: 32,
        offset: 0,
        limit: 0,
        synchronous: true,
      ));
      if (!downloaded.local.isDownloadingCompleted || downloaded.local.path.isEmpty) {
        return null;
      }
      return await io.File(downloaded.local.path).readAsBytes();
    } catch (_) {
      return null;
    }
  }
}

class _SyncGroup {
  int minId;
  int totalParts;
  int totalSize;
  DateTime date;
  final Map<int, ChunkRecord> chunksByIndex;

  _SyncGroup({
    required this.minId,
    required this.totalParts,
    required this.totalSize,
    required this.date,
    required this.chunksByIndex,
  });
}
