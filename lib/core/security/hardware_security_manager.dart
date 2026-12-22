import 'dart:convert';
import 'dart:typed_data';
import 'package:crypto/crypto.dart';
import 'package:encrypt/encrypt.dart' as enc;
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'security_key.dart';
import 'zero_knowledge_crypto.dart';

/// HardwareSecurityManager
/// ----------------------------------------------------
/// Interfaces directly with Android Keystore (Titan M / Knox TEE)
/// and Apple iOS Secure Enclave.
///
/// Features:
/// 1. Hardware-Isolated Cryptographic Key Storage.
/// 2. Deterministic Per-Account Salt Derivation (Cross-device compatibility).
/// 3. Memory Zeroization: Overwrites master keys in RAM with zeroes upon cleanup.
class HardwareSecurityManager {
  static const FlutterSecureStorage _storage = FlutterSecureStorage(
    aOptions: AndroidOptions(
      encryptedSharedPreferences: true,
      keyCipherAlgorithm: KeyCipherAlgorithm.RSA_ECB_OAEPwithSHA_256andMGF1Padding,
      storageCipherAlgorithm: StorageCipherAlgorithm.AES_GCM_NoPadding,
    ),
    iOptions: IOSOptions(
      accessibility: KeychainAccessibility.first_unlock_this_device,
      synchronizable: false,
    ),
  );

  static const String _keyMasterSalt = "ubd_hw_master_salt";
  static const String _keyMasterKeyCheck = "ubd_hw_key_verification";
  static const String _keyVaultPassPrefix = "ubd_hw_vault_pass_";
  static const String _keyLockedPassPrefix = "ubd_hw_locked_pass_";

  static String _normalizePhone(String? phone) {
    if (phone == null || phone.isEmpty) return "guest";
    return phone.replaceAll(RegExp(r'\D'), '');
  }

  /// Derives a deterministic 32-byte salt scoped to the user's phone number.
  /// Because Argon2id salts are non-secret domain separators, deriving this
  /// deterministically guarantees the same passphrase yields the exact same
  /// AES-256 master key on Android, Web, and after re-installs.
  static Uint8List getAccountSalt(String? phone) {
    final normalized = _normalizePhone(phone);
    final digest = sha256.convert(utf8.encode("unbounddrive_v2_salt:$normalized")).bytes;
    return Uint8List.fromList(digest);
  }

  /// Stores the user's chosen Vault Passphrase in hardware-backed secure storage
  /// for this specific account so they don't have to re-enter it on every file open.
  /// Does nothing while a security key protects it, or the key would be pointless.
  static Future<void> storeVaultPassphrase(String? phone, String passphrase) async {
    if (await isLockedWithSecurityKey(phone)) return;
    final key = "$_keyVaultPassPrefix${_normalizePhone(phone)}";
    await _storage.write(key: key, value: passphrase);
  }

  /// Reads the stored Vault Passphrase for this account, if cached on this device.
  static Future<String?> getVaultPassphrase(String? phone) async {
    final key = "$_keyVaultPassPrefix${_normalizePhone(phone)}";
    return await _storage.read(key: key);
  }

  /// A random key for data that only this device needs to read.
  static Future<Uint8List> deviceKey() async {
    const name = "ubd_device_key";
    final stored = await _storage.read(key: name);
    if (stored != null) return base64Decode(stored);
    final key = ZeroKnowledgeCrypto.generateSecureSalt(32);
    await _storage.write(key: name, value: base64Encode(key));
    return key;
  }

  // ---------------------------------------------------------------------------
  // Security key: the saved passphrase is encrypted with an answer only the
  // YubiKey can give. The passphrase itself still opens the vault, so a lost key
  // never means lost files.
  // ---------------------------------------------------------------------------

  static Future<bool> isLockedWithSecurityKey(String? phone) async =>
      await _storage.read(key: "$_keyLockedPassPrefix${_normalizePhone(phone)}") != null;

  static enc.Key _keyFromAnswer(Uint8List answer) => enc.Key(
      Uint8List.fromList(sha256.convert([...utf8.encode("unbounddrive_security_key:"), ...answer]).bytes));

  /// Returns false if the user cancelled.
  static Future<bool> lockWithSecurityKey(String? phone, String passphrase) async {
    final challenge = ZeroKnowledgeCrypto.generateSecureSalt(32);
    final answer = await SecurityKey.respond(challenge);
    if (answer == null) return false;
    final envelope = ZeroKnowledgeCrypto.sealEnvelope(
      payload: Uint8List.fromList(utf8.encode(passphrase)),
      key: _keyFromAnswer(answer),
    );
    await _storage.write(
      key: "$_keyLockedPassPrefix${_normalizePhone(phone)}",
      value: jsonEncode({"challenge": base64Encode(challenge), "passphrase": base64Encode(envelope)}),
    );
    await clearVaultPassphrase(phone);
    return true;
  }

  /// Returns null if the user cancelled.
  static Future<String?> unlockWithSecurityKey(String? phone) async {
    final stored = await _storage.read(key: "$_keyLockedPassPrefix${_normalizePhone(phone)}");
    if (stored == null) return null;
    final data = jsonDecode(stored) as Map<String, dynamic>;
    final answer = await SecurityKey.respond(base64Decode(data["challenge"] as String));
    if (answer == null) return null;
    try {
      return utf8.decode(ZeroKnowledgeCrypto.openEnvelope(
        envelopeBytes: base64Decode(data["passphrase"] as String),
        key: _keyFromAnswer(answer),
      ));
    } on SecurityException {
      throw const SecurityKeyException("This is a different security key than the one used for locking.");
    }
  }

  /// Goes back to keeping the passphrase in the phone's secure storage.
  static Future<void> removeSecurityKeyLock(String? phone, String passphrase) async {
    await _storage.delete(key: "$_keyLockedPassPrefix${_normalizePhone(phone)}");
    await storeVaultPassphrase(phone, passphrase);
  }

  /// Clears cached Vault Passphrase for an account (e.g., on explicit security lock).
  static Future<void> clearVaultPassphrase(String? phone) async {
    final key = "$_keyVaultPassPrefix${_normalizePhone(phone)}";
    await _storage.delete(key: key);
  }

  /// Stores a high-entropy cryptographically secure salt in hardware storage (legacy support)
  static Future<void> storeHardwareSalt(Uint8List salt) async {
    final hexString = salt.map((b) => b.toRadixString(16).padLeft(2, '0')).join();
    await _storage.write(key: _keyMasterSalt, value: hexString);
  }

  /// Retrieves the legacy hardware salt if present
  static Future<String?> getHardwareSalt() async {
    return await _storage.read(key: _keyMasterSalt);
  }

  /// Stores a verification hash to validate master passkey without storing the key itself
  static Future<void> storeVerificationToken(String verificationHash) async {
    await _storage.write(key: _keyMasterKeyCheck, value: verificationHash);
  }

  /// Verifies if user entered the correct master passkey
  static Future<bool> verifyMasterPasskey(String calculatedHash) async {
    final stored = await _storage.read(key: _keyMasterKeyCheck);
    if (stored == null) return true; // First time setup
    return stored == calculatedHash;
  }

  /// Memory Zeroization: Wipes sensitive byte arrays in RAM to prevent memory dump extraction
  static void zeroizeMemory(Uint8List sensitiveData) {
    for (int i = 0; i < sensitiveData.length; i++) {
      sensitiveData[i] = 0;
    }
  }

  /// Complete Hardware Key Purge (Factory Reset / Secure Logout)
  static Future<void> purgeHardwareCredentials() async {
    await _storage.deleteAll();
  }
}
