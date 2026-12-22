import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import '../../../../app/theme/app_colors.dart';
import '../../../auth/presentation/controllers/auth_controller.dart';
import '../controllers/drive_controller.dart';
import 'vault_passphrase_dialog.dart';

/// Returns the vault passphrase, asking for it if this device does not have it.
/// Null if the user cancelled or Telegram could not be reached to check it.
Future<String?> requirePassphrase(BuildContext context, WidgetRef ref, {String? subtitle, String? phone}) async {
  final drive = ref.read(driveControllerProvider.notifier);
  phone ??= ref.read(authControllerProvider).phoneNumber;
  final messenger = ScaffoldMessenger.of(context);

  final saved = await drive.getSavedPassphrase(phone);
  if (saved != null && saved.isNotEmpty) return saved;

  final bool isNew;
  try {
    isNew = await drive.isNewVault(phone);
  } catch (_) {
    messenger.showSnackBar(const SnackBar(
      content: Text("Telegram could not be reached. Please check your connection and try again."),
      backgroundColor: AppColors.error,
    ));
    return null;
  }
  if (!context.mounted) return null;

  final entered = await VaultPassphraseDialog.prompt(
    context,
    isSetup: isNew,
    subtitle: isNew ? null : subtitle,
    phone: phone,
    check: (passphrase) => drive.opensVault(passphrase, phone),
  );
  if (entered == null) return null;
  await drive.setVaultPassphrase(entered, phone);
  try {
    await drive.restoreCloudManifest(entered, phone);
  } catch (_) {
    // The passphrase was just checked. The folders follow with the next sync.
  }
  return entered;
}
