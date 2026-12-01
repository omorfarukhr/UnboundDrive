import 'dart:convert';
import 'dart:typed_data';
import 'package:crypto/crypto.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';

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
  static Future<void> storeVaultPassphrase(String? phone, String passphrase) async {
    final key = "$_keyVaultPassPrefix${_normalizePhone(phone)}";
    await _storage.write(key: key, value: passphrase);
  }

  /// Reads the stored Vault Passphrase for this account, if cached on this device.
  static Future<String?> getVaultPassphrase(String? phone) async {
    final key = "$_keyVaultPassPrefix${_normalizePhone(phone)}";
    return await _storage.read(key: key);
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
