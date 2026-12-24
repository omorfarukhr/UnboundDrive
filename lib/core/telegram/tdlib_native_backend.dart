import 'dart:async';
import 'dart:convert';
import 'dart:io' as io;
import 'dart:typed_data';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:tdlib/td_runtime.dart' as td;
import '../../features/auth/domain/models/auth_state.dart';
import '../constants/app_version.dart';
import '../constants/telegram_constants.dart';
import '../network/transfer_watch.dart';
import '../platform/native_crypto.dart';
import '../platform/network_monitor.dart';
import '../transfers/resumable_transfer_manager.dart';
import '../transfers/sealed_part.dart';
import '../streaming/part_reader.dart';
import 'http_bridge_backend.dart';
import 'telegram_backend.dart';
import 'vault_messages.dart';

TelegramVaultBackend createTelegramBackend() {
  if (io.Platform.isAndroid || io.Platform.isIOS) {
    return TdlibNativeBackend();
  }
  // Desktop / flutter test environments fall back cleanly to HttpBridgeBackend
  return HttpBridgeBackend();
}

/// How long the code is that Telegram sent, and where. Null if [state] does not
/// wait for a code.
LoginCode? loginCodeOf(td.AuthorizationState state) {
  if (state is td.AuthorizationStateWaitEmailCode) {
    final info = state.codeInfo;
    return LoginCode(length: _known(info.length), sentTo: "by email to ${info.emailAddressPattern}");
  }
  if (state is! td.AuthorizationStateWaitCode) return null;
  return switch (state.codeInfo.type) {
    td.AuthenticationCodeTypeTelegramMessage(:final length) =>
      LoginCode(length: _known(length), sentTo: "to the Telegram app on your other devices"),
    td.AuthenticationCodeTypeSms(:final length) ||
    td.AuthenticationCodeTypeFirebaseAndroid(:final length) ||
    td.AuthenticationCodeTypeFirebaseIos(:final length) =>
      LoginCode(length: _known(length), sentTo: "by SMS"),
    td.AuthenticationCodeTypeSmsWord() || td.AuthenticationCodeTypeSmsPhrase() =>
      const LoginCode(sentTo: "by SMS. It is made of words", isText: true),
    td.AuthenticationCodeTypeCall(:final length) =>
      LoginCode(length: _known(length), sentTo: "in a phone call"),
    td.AuthenticationCodeTypeMissedCall(:final length) =>
      LoginCode(length: _known(length), sentTo: "as the last digits of the number that calls you"),
    td.AuthenticationCodeTypeFragment(:final length, :final url) =>
      LoginCode(length: _known(length), sentTo: "to $url"),
    _ => const LoginCode(),
  };
}

int? _known(int length) => length > 0 ? length : null;

class TdlibNativeBackend implements TelegramVaultBackend {
  final FlutterSecureStorage _secureStorage;

  static const String _keySessionActive = "ubd_session_active";
  static const String _keyPhone = "ubd_phone";
  static const String _keyFirstName = "ubd_first_name";
  static const String _keyLastName = "ubd_last_name";
  static const String _keyUsername = "ubd_username";
  static const String _keyTelegramUserId = "ubd_telegram_user_id";
  static const String _keyVaultChannelId = "ubd_vault_channel_id";

  static const int _defaultApiId = TelegramConstants.apiId;
  static const String _defaultApiHash = TelegramConstants.apiHash;

  static const String _manifestTag = "#unbound_manifest_v1";
  static const int _keptManifests = 5;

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

  StreamSubscription<String>? _networkSub;
  td.NetworkType? _networkType;
  DateTime? _lastReconnect;
  bool _isConnected = false;
  double? _sendRate;

  /// Temporary IDs of the messages this run of the app is sending.
  final Set<int> _sending = {};

  TdlibNativeBackend({FlutterSecureStorage? secureStorage})
      : _secureStorage = secureStorage ?? const FlutterSecureStorage();

  @override
  bool get isNativeTdlib => true;

  @override
  TelegramLink get link => TelegramLink(isConnected: _isConnected, bytesPerSecond: _sendRate);

  @override
  Stream<void> get sessionExpired => const Stream.empty();

  String _digitsOnly(String phone) => phone.replaceAll(RegExp(r'\D'), '');

  Future<td.TdRuntime> _ensureRuntime() async {
    final rt = _runtime ??= await td.TdRuntime.start(
      logVerbosityLevel: 1,
      // Never turn this off. With another version of the library the app cannot read
      // some of its answers, and uploads wait forever for news that has arrived.
      checkVersion: true,
      defaultTimeout: const Duration(seconds: 45),
    );
    await rt.ensureReceiving();
    return rt;
  }

  /// TDLib does not notice when the phone changes the network, for example when a
  /// VPN connects, and goes on waiting for connections that no longer exist.
  void _watchNetwork() {
    _networkSub ??= NetworkMonitor.changes.listen((type) {
      _networkType = switch (type) {
        "wifi" => const td.NetworkTypeWiFi(),
        "mobile" => const td.NetworkTypeMobile(),
        "none" => const td.NetworkTypeNone(),
        _ => const td.NetworkTypeOther(),
      };
      _openNewConnections();
    }, onError: (Object _) {});
  }

  void _openNewConnections() {
    _lastReconnect = DateTime.now();
    _client?.setNetworkType(_networkType ?? const td.NetworkTypeOther()).ignore();
  }

  /// Two parts can notice the same dead connection.
  void _replaceDeadConnections() {
    final last = _lastReconnect;
    if (last == null || DateTime.now().difference(last) > const Duration(seconds: 20)) _openNewConnections();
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
    _isConnected = false;
    _sending.clear();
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
    client.on<td.UpdateConnectionState>().listen((update) {
      if (_client != client) return;
      _isConnected = update.state is td.ConnectionStateReady || update.state is td.ConnectionStateUpdating;
    });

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
            applicationVersion: appVersion,
          ));
          _watchNetwork();
          if (_networkType != null) _openNewConnections();
        } catch (e) {
          if (!readyCompleter.isCompleted) readyCompleter.completeError(e);
        }
      } else if (state is td.AuthorizationStateWaitPhoneNumber ||
          state is td.AuthorizationStateWaitCode ||
          state is td.AuthorizationStateWaitEmailCode ||
          state is td.AuthorizationStateWaitEmailAddress ||
          state is td.AuthorizationStateWaitPremiumPurchase ||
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

      await _waitForAuthChange(
        predicate: (s) =>
            s is td.AuthorizationStateWaitCode ||
            s is td.AuthorizationStateWaitEmailCode ||
            s is td.AuthorizationStateWaitEmailAddress ||
            s is td.AuthorizationStateWaitPremiumPurchase ||
            s is td.AuthorizationStateWaitPassword ||
            s is td.AuthorizationStateReady,
      );
      // After "Resend", the state above can still describe the previous code
      final nextState = await client.invoke(const td.GetAuthorizationState());

      final code = loginCodeOf(nextState);
      if (code != null) {
        return AuthState(
          status: AuthStatus.codeSent,
          phoneNumber: cleanPhone,
          phoneCodeHash: "tdlib_native",
          loginCode: code,
        );
      } else if (nextState is td.AuthorizationStateWaitEmailAddress) {
        return const AuthState(
          status: AuthStatus.error,
          errorMessage: "Telegram wants an email address for this account first. Set a login email in the "
              "official Telegram app under Settings > Privacy and Security, then try again.",
        );
      } else if (nextState is td.AuthorizationStateWaitPremiumPurchase) {
        return const AuthState(
          status: AuthStatus.error,
          errorMessage: "Telegram does not send a code to this number for free. Log in to the official "
              "Telegram app first, then try again.",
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
          .invoke<td.Ok>(_latestAuthState is td.AuthorizationStateWaitEmailCode
              ? td.CheckAuthenticationEmailCode(code: td.EmailAddressAuthenticationCode(code: code.trim()))
              : td.CheckAuthenticationCode(code: code.trim()))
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
        errorMessage: switch (e.message) {
          "PHONE_CODE_INVALID" || "EMAIL_CODE_INVALID" || "CODE_INVALID" => "This code is not correct. Please check it.",
          "PHONE_CODE_EXPIRED" => "This code has expired. Please request a new one.",
          _ => "Telegram error (${e.code}): ${e.message}",
        },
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
    unawaited(_trimStorage(client));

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

  /// Older versions never removed downloaded files from TDLib's own folder.
  Future<void> _trimStorage(td.TdClient client) async {
    try {
      await client.invoke(const td.OptimizeStorage(
        size: 50 * 1024 * 1024,
        ttl: -1,
        count: -1,
        immunityDelay: 3600,
        fileTypes: [],
        chatIds: [],
        excludeChatIds: [],
        returnDeletedFileStatistics: false,
        chatLimit: 0,
      ));
    } catch (_) {}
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
        await _dropUnsent(client);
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

  /// TDLib goes on sending what was on its way when the app was closed. The app
  /// uploads those parts again, so the old ones would only take up the
  /// connection and leave copies in the channel that belong to no file.
  Future<void> _dropUnsent(td.TdClient client) async {
    for (final chatId in _candidateChatIds()) {
      try {
        final recent = await client
            .invoke(td.GetChatHistory(
                chatId: chatId, fromMessageId: 0, offset: 0, limit: 100, onlyLocal: true))
            .timeout(const Duration(seconds: 10));
        final unsent = [
          for (final m in recent.messages)
            if (m.sendingState != null && !_sending.contains(m.id) && _isFromVault(m)) m.id,
        ];
        if (unsent.isNotEmpty) {
          await client.invoke(td.DeleteMessages(chatId: chatId, messageIds: unsent, revoke: true));
        }
      } catch (_) {
        // They are sent twice, as before
      }
    }
  }

  /// Saved Messages also holds what the user writes there.
  static bool _isFromVault(td.Message message) {
    final content = message.content;
    return content is td.MessageDocument && content.caption.text.startsWith("#unbound_");
  }

  Future<td.TdClient> _getReadyClient(String? userPhone) async {
    final prefs = await SharedPreferences.getInstance();
    final phone = (userPhone != null && userPhone.isNotEmpty)
        ? userPhone
        : prefs.getString(_keyPhone);
    if (phone == null || phone.isEmpty) {
      throw StateError("Unauthorized. Please log in to Telegram first.");
    }
    // An upload of an account that was logged out meanwhile would bring it back
    // and end the login of the next one
    final active = prefs.getString(_keyPhone);
    if (active == null || _digitsOnly(active) != _digitsOnly(phone)) {
      throw StateError("This account is logged out.");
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
    final client = await _getReadyClient(userPhone);
    final primaryChatId = _vaultChatId ?? _savedMessagesChatId;
    if (primaryChatId == null) {
      throw StateError("No Telegram vault channel available.");
    }

    io.File? tempFile;
    if (part.path == null) {
      tempFile = await NativeCrypto.temporaryFile("up");
      await tempFile.writeAsBytes(await part.bytes(), flush: true);
    }
    final filePath = part.path ?? tempFile!.path;
    final totalBytes = await io.File(filePath).length();

    final caption = buildVaultCaption(
      fileName: fileName,
      chunkIndex: chunkIndex,
      totalChunks: totalChunks,
      uploadId: uploadId,
    );

    Future<UploadedMessage> sendTo(int chatId) async {
      final messageId = await _sendDocumentWithProgress(
        client: client,
        chatId: chatId,
        filePath: filePath,
        caption: caption,
        totalBytes: totalBytes,
        onProgress: onProgress,
      );
      return UploadedMessage(messageId: toServerMessageId(messageId), chatId: chatId);
    }

    try {
      return await sendTo(primaryChatId);
    } on TimeoutException {
      rethrow; // the connection is the problem, not the channel
    } catch (e) {
      // Fallback to Saved Messages if channel upload fails due to permission/channel error
      if (_savedMessagesChatId != null && _savedMessagesChatId != primaryChatId) {
        return await sendTo(_savedMessagesChatId!);
      }
      rethrow;
    } finally {
      try {
        await tempFile?.delete();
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
    final watch = TransferWatch(
      movedBytes: NetworkMonitor.sentBytes,
      reconnect: _replaceDeadConnections,
      onRate: (rate) => _sendRate = rate,
    );

    final sub = client.updates.listen((update) {
      // Telegram may send another part first, so any upload counts
      if (update is td.UpdateFile && update.file.remote.isUploadingActive) watch.confirmed();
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
          document: td.InputDocument(
            document: td.InputFileLocal(path: filePath),
            disableContentTypeDetection: true,
          ),
          caption: td.FormattedText(text: caption, entities: const []),
        ),
      ));
      tempMessageId = pendingMsg.id;
      _sending.add(tempMessageId);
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

      try {
        final finalMsgId = await watch.wait(sentCompleter.future);
        onProgress?.call(totalBytes, totalBytes);
        return finalMsgId;
      } on TimeoutException {
        // Otherwise it is sent later as well, next to the new attempt
        client
            .invoke(td.DeleteMessages(chatId: chatId, messageIds: [tempMessageId], revoke: true))
            .ignore();
        throw TimeoutException("The connection to Telegram is too slow or was lost");
      }
    } finally {
      _sending.remove(tempMessageId);
      _sendRate = null;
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

  List<int> _candidateChatIds() => <int>{
        ..._allVaultChatIds,
        if (_vaultChatId != null) _vaultChatId!,
        if (_savedMessagesChatId != null) _savedMessagesChatId!,
      }.toList();

  VaultMessage? _toVaultMessage(td.Message msg) {
    // Still uploading: its ID is temporary and stops existing once it is sent
    if (msg.sendingState != null) return null;
    final content = msg.content;
    String caption;
    String fileName;
    int size;
    if (content is td.MessageDocument) {
      caption = content.caption.text;
      fileName = content.document.fileName;
      size = content.document.document.size;
    } else if (content is td.MessageVideo) {
      caption = content.caption.text;
      fileName = content.video.fileName;
      size = content.video.video.size;
    } else if (content is td.MessageAudio) {
      caption = content.caption.text;
      fileName = content.audio.fileName;
      size = content.audio.audio.size;
    } else if (content is td.MessagePhoto && content.photo.sizes.isNotEmpty) {
      caption = content.caption.text;
      fileName = "Photo_${msg.id}.jpg";
      size = content.photo.sizes.last.photo.size;
    } else {
      return null;
    }
    return VaultMessage(
      messageId: toServerMessageId(msg.id),
      chatId: msg.chatId,
      caption: caption,
      fileName: fileName,
      size: size,
      date: DateTime.fromMillisecondsSinceEpoch(msg.date * 1000),
      isPhoto: content is td.MessagePhoto,
    );
  }

  /// Finds the message [ref] points at, or null if it does not exist. The same
  /// message ID can exist in several chats, see [VaultMessage.matches].
  Future<td.Message?> _findVaultMessage(td.TdClient client, VaultMessageRef ref) async {
    for (final chatId in _candidateChatIds()) {
      if (ref.chatId != null && ref.chatId != chatId) continue;
      try {
        final msg = await client.invoke(
          td.GetMessage(chatId: chatId, messageId: toTdlibMessageId(ref.messageId)),
        );
        if (_toVaultMessage(msg)?.matches(ref) ?? false) return msg;
      } on td.TdException catch (e) {
        // Anything else, such as a lost connection, says nothing about the message
        if (e.code != 404 && e.code != 400) rethrow;
      }
    }
    return null;
  }

  @override
  Future<Uint8List> downloadChunk({
    required VaultMessageRef message,
    String? userPhone,
    void Function(int receivedBytes, int totalBytes)? onProgress,
  }) async {
    final client = await _getReadyClient(userPhone);
    return _downloadFile(client, await _fileOf(client, message), onProgress);
  }

  @override
  bool get canStream => true;

  @override
  Future<PartReader> openPart({required VaultMessageRef message, String? userPhone}) async {
    final client = await _getReadyClient(userPhone);
    return _TdlibPartReader(client, await _fileOf(client, message), _replaceDeadConnections);
  }

  Future<td.File> _fileOf(td.TdClient client, VaultMessageRef message) async {
    final targetMsg = await _findVaultMessage(client, message);
    if (targetMsg == null) {
      throw Exception("'${message.fileName}' was not found in Telegram, or some of its parts are missing (404).");
    }

    final fileObj = _extractFileFromMessage(targetMsg);
    if (fileObj == null) {
      throw Exception("Message ${message.messageId} has no downloadable media.");
    }

    return fileObj;
  }

  @override
  Future<VaultScan> scanVault({String? userPhone}) async {
    final client = await _getReadyClient(userPhone);
    final messages = <VaultMessage>[];
    final chats = <ChatScan>[];

    for (final chatId in _candidateChatIds()) {
      // The vault must be read in full or multi-part files look incomplete.
      // Saved Messages can hold years of unrelated chat, so only its recent part.
      final maxMessages = chatId == _savedMessagesChatId ? 500 : 5000;
      int fromMsgId = 0;
      final seenIds = <int>{};
      bool complete = false;
      while (seenIds.length < maxMessages) {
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
        if (history.messages.isEmpty || history.messages.last.id == fromMsgId) {
          complete = true;
          break;
        }
        fromMsgId = history.messages.last.id;
        seenIds.addAll(history.messages.where((m) => m.sendingState == null).map((m) => toServerMessageId(m.id)));
        messages.addAll(history.messages.map(_toVaultMessage).nonNulls);
      }
      chats.add(ChatScan(chatId: chatId, messageIds: seenIds, complete: complete));
    }
    return VaultScan(messages: messages, chats: chats);
  }

  @override
  Future<List<bool>> messagesExist({
    required List<VaultMessageRef> messages,
    String? userPhone,
  }) async {
    final client = await _getReadyClient(userPhone);
    return [for (final ref in messages) await _findVaultMessage(client, ref) != null];
  }

  @override
  Future<bool> deleteMessages({required List<VaultMessageRef> messages, String? userPhone}) async {
    if (messages.isEmpty) return true;
    try {
      final client = await _getReadyClient(userPhone);
      final idsByChat = <int, List<int>>{};
      for (final ref in messages) {
        final msg = await _findVaultMessage(client, ref);
        if (msg != null) idsByChat.putIfAbsent(msg.chatId, () => []).add(msg.id);
      }
      for (final entry in idsByChat.entries) {
        await client.invoke(td.DeleteMessages(
          chatId: entry.key,
          messageIds: entry.value,
          revoke: true,
        ));
      }
      return true;
    } catch (_) {
      return false;
    }
  }

  /// The latest file lists of all vault channels, newest first.
  Future<List<td.Message>> _manifestMessages(td.TdClient client) async {
    final found = <td.Message>[];
    for (final chatId in _candidateChatIds()) {
      final result = await client
          .invoke(td.SearchChatMessages(
            chatId: chatId,
            query: _manifestTag,
            fromMessageId: 0,
            offset: 0,
            limit: 20,
          ))
          .timeout(const Duration(seconds: 20));
      found.addAll(result.messages.where((m) {
        final content = m.content;
        return content is td.MessageDocument && content.caption.text.trim() == _manifestTag;
      }));
    }
    return found..sort((a, b) => b.date != a.date ? b.date.compareTo(a.date) : b.id.compareTo(a.id));
  }

  @override
  Future<bool> syncManifest({required Uint8List manifestEnvelope, String? userPhone}) async {
    try {
      final client = await _getReadyClient(userPhone);
      final chatId = _vaultChatId ?? _savedMessagesChatId;
      if (chatId == null) return false;

      // People see this name in the channel and wonder about files they did not upload
      final folder = await (await getTemporaryDirectory()).createTemp("list");
      final tempFile = io.File("${folder.path}/UnboundDrive file list - do not delete.ubd");
      await tempFile.writeAsBytes(manifestEnvelope, flush: true);

      try {
        await _sendDocumentWithProgress(
          client: client,
          chatId: chatId,
          filePath: tempFile.path,
          caption: _manifestTag,
          totalBytes: manifestEnvelope.length,
        );
      } finally {
        try {
          await folder.delete(recursive: true);
        } catch (_) {}
      }
      try {
        // Every change adds a list, so old ones would pile up in the channel
        final old = (await _manifestMessages(client)).where((m) => m.chatId == chatId).skip(_keptManifests);
        if (old.isNotEmpty) {
          await client.invoke(td.DeleteMessages(
            chatId: chatId,
            messageIds: [for (final m in old) m.id],
            revoke: true,
          ));
        }
      } catch (_) {}
      return true;
    } catch (_) {
      return false;
    }
  }

  @override
  Future<Uint8List?> fetchManifest({int skip = 0, String? userPhone}) async {
    final client = await _getReadyClient(userPhone);
    final message = (await _manifestMessages(client)).elementAtOrNull(skip);
    if (message == null) return null;
    return _downloadFile(client, _extractFileFromMessage(message)!);
  }

  /// Reads a file and removes TDLib's copy, which would stay on the phone forever.
  Future<Uint8List> _downloadFile(
    td.TdClient client,
    td.File file, [
    void Function(int receivedBytes, int totalBytes)? onProgress,
  ]) async {
    final watch = TransferWatch(movedBytes: NetworkMonitor.receivedBytes, reconnect: _replaceDeadConnections);
    final sub = client.on<td.UpdateFile>().where((u) => u.file.id == file.id).listen((update) {
      watch.confirmed();
      onProgress?.call(update.file.local.downloadedSize, update.file.size);
    });
    final td.File downloaded;
    try {
      downloaded = await watch.wait(client.invoke(
        td.DownloadFile(fileId: file.id, priority: 32, offset: 0, limit: 0, synchronous: true),
        timeout: const Duration(days: 1), // the watch notices when nothing moves
      ));
    } on TimeoutException {
      client.invoke(td.CancelDownloadFile(fileId: file.id, onlyIfPending: false)).ignore();
      throw TimeoutException("The connection to Telegram is too slow or was lost");
    } finally {
      await sub.cancel();
    }
    if (!downloaded.local.isDownloadingCompleted || downloaded.local.path.isEmpty) {
      throw Exception("The download from Telegram did not finish.");
    }
    final bytes = await io.File(downloaded.local.path).readAsBytes();
    try {
      await client.invoke(td.DeleteFile(fileId: file.id));
    } catch (_) {}
    return bytes;
  }
}

class _TdlibPartReader implements PartReader {
  /// A place this close behind the running download is worth waiting for.
  static const int _soon = 1024 * 1024;

  final td.TdClient _client;
  final int _fileId;
  final void Function() _reconnect;
  late final StreamSubscription<td.UpdateFile> _sub;
  final Completer<String> _whole = Completer();
  Completer<void> _news = Completer();
  bool _isClosed = false;

  /// Where the running download started. Null if there is none.
  int? _from;
  int _received = 0;

  @override
  final int length;

  _TdlibPartReader(this._client, td.File file, this._reconnect)
      : _fileId = file.id,
        length = file.size {
    _whole.future.ignore();
    _sub = _client.on<td.UpdateFile>().where((u) => u.file.id == _fileId).listen((u) => _look(u.file));
    _look(file);
  }

  void _look(td.File file) {
    final local = file.local;
    _received = local.downloadedSize;
    if (local.isDownloadingCompleted) {
      if (!_whole.isCompleted) _whole.complete(local.path);
    } else if (!local.isDownloadingActive) {
      _from = null;
    }
    _news.complete();
    _news = Completer();
  }

  @override
  Future<String> get whole => _whole.future;

  Future<int> _readyFrom(int offset) async =>
      (await _client.invoke(td.GetFileDownloadedPrefixSize(fileId: _fileId, offset: offset))).size;

  @override
  Future<Uint8List> read(int start, int end, {bool Function()? isCurrent}) async {
    final quiet = Stopwatch()..start();
    int seen = _received;
    while (true) {
      if (_isClosed) throw StateError("The file is closed.");
      if (await _readyFrom(start) >= end - start) {
        final part = await _client.invoke(td.ReadFilePart(fileId: _fileId, offset: start, count: end - start));
        return base64Decode(part.data);
      }
      if (isCurrent?.call() ?? true) await _downloadFrom(start);

      await _news.future.timeout(const Duration(seconds: 1), onTimeout: () {});
      if (_received != seen) {
        seen = _received;
        quiet.reset();
      } else if (quiet.elapsed > TransferWatch.giveUpAfter) {
        throw TimeoutException("The connection to Telegram is too slow or was lost");
      } else if (quiet.elapsed > TransferWatch.stuckAfter * 2) {
        _reconnect();
      }
    }
  }

  Future<void> _downloadFrom(int start) async {
    final from = _from;
    if (from != null && start >= from && start <= from + await _readyFrom(from) + _soon) return;
    _from = start;
    await _client.invoke(
      td.DownloadFile(fileId: _fileId, priority: 32, offset: start, limit: 0, synchronous: false),
    );
  }

  @override
  Future<void> close() async {
    if (_isClosed) return;
    _isClosed = true;
    await _sub.cancel();
    if (!_whole.isCompleted) _whole.completeError(StateError("The file is closed."));
    try {
      await _client.invoke(td.CancelDownloadFile(fileId: _fileId, onlyIfPending: false));
      await _client.invoke(td.DeleteFile(fileId: _fileId));
    } catch (_) {
      // Removed with the next login, see _trimStorage
    }
  }
}
