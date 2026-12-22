import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import '../../../../app/theme/app_colors.dart';
import '../../../auth/presentation/controllers/auth_controller.dart';
import '../../domain/models/drive_item.dart';
import '../controllers/drive_controller.dart';
import 'require_passphrase.dart';

/// Decrypts a file and saves it where the user finds it. Progress is shown in
/// the Transfer Center.
Future<void> saveItem(BuildContext context, WidgetRef ref, DriveItem item) async {
  final messenger = ScaffoldMessenger.of(context);
  final drive = ref.read(driveControllerProvider.notifier);
  final phone = ref.read(authControllerProvider).phoneNumber;

  final passphrase = await requirePassphrase(
    context,
    ref,
    subtitle: "Enter your Vault Passphrase to decrypt ${item.name}.",
  );
  if (passphrase == null) return;

  final waiting = messenger.showSnackBar(SnackBar(
    content: Text("Downloading ${item.name}. You can follow it under Transfers."),
    duration: const Duration(minutes: 30),
  ));
  try {
    final saved = await drive.saveToDevice(item, masterPassword: passphrase, userPhone: phone);
    waiting.close();
    final open = saved.open;
    messenger.showSnackBar(SnackBar(
      content: Text("Saved ${item.name} in ${saved.place}"),
      backgroundColor: AppColors.success,
      action: open == null
          ? null
          : SnackBarAction(
              label: "Open",
              textColor: Colors.white,
              onPressed: () async {
                if (await open()) return;
                messenger.showSnackBar(const SnackBar(content: Text("No app on this device can open this file.")));
              },
            ),
    ));
  } catch (e) {
    waiting.close();
    messenger.showSnackBar(SnackBar(content: Text("Download failed: $e"), backgroundColor: AppColors.error));
  }
}
