import 'telegram_backend.dart';
import 'http_bridge_backend.dart';

TelegramVaultBackend createTelegramBackend() => HttpBridgeBackend();
