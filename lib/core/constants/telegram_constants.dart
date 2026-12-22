class TelegramConstants {
  /// Set your own with --dart-define, see README.md. The defaults belong to
  /// Telegram Desktop.
  static const int apiId = int.fromEnvironment("TELEGRAM_API_ID", defaultValue: 2040);
  static const String apiHash =
      String.fromEnvironment("TELEGRAM_API_HASH", defaultValue: "b18441a1ff607e10a989891a5462e627");

  // Vault Settings
  static const String defaultVaultChannelTitle = "UnboundDrive Vault (DO NOT DELETE)";
  static const String defaultVaultChannelAbout = 
      "Official infinite storage vault created by UnboundDrive. Stores encrypted binary envelopes.";
  
  // Secure Storage Keys
  static const String keySessionToken = "ubd_session_token";
  static const String keyApiId = "ubd_api_id";
  static const String keyApiHash = "ubd_api_hash";
  static const String keyVaultChannelId = "ubd_vault_channel_id";
  static const String keyMasterPasswordHash = "ubd_master_pwd_hash";
  static const String keyUserSalt = "ubd_user_salt";
  
  // Telegram API Endpoints
  static const String testServerHost = "149.154.167.40";
  static const String productionServerHost = "149.154.167.50";
  static const int defaultPort = 443;
}
