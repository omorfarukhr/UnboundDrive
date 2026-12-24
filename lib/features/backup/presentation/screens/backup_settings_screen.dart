import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import '../../../../app/theme/app_colors.dart';
import '../../../../core/platform/device_media.dart';
import '../../../auth/presentation/controllers/auth_controller.dart';
import '../../../drive/presentation/widgets/require_passphrase.dart';
import '../../../transfers/data/upload_notification.dart';
import '../../data/camera_backup.dart';

class BackupSettingsScreen extends ConsumerWidget {
  const BackupSettingsScreen({super.key});

  Future<void> _enable(BuildContext context, WidgetRef ref) async {
    final phone = ref.read(authControllerProvider).phoneNumber;
    final messenger = ScaffoldMessenger.of(context);
    final backup = ref.read(cameraBackupProvider.notifier);
    if (phone == null || await requirePassphrase(context, ref) == null) return;
    if (!await backup.requestAccess()) {
      messenger.showSnackBar(const SnackBar(
        content: Text("Without access to your photos there is nothing to back up. You can allow it in Android's settings."),
      ));
      return;
    }
    await ref.read(uploadNotificationProvider).askPermission();
    if (!context.mounted) return;
    final includeExisting = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        backgroundColor: AppColors.darkCard,
        title: const Text("What should be backed up?", style: TextStyle(color: AppColors.textLight)),
        content: const Text(
          "Backing up all existing photos and videos can take long and use a lot of data.",
          style: TextStyle(color: AppColors.textMuted),
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(context, true), child: const Text("Everything")),
          ElevatedButton(onPressed: () => Navigator.pop(context, false), child: const Text("Only new ones")),
        ],
      ),
    );
    if (includeExisting == null) return;
    await backup.enable(includeExisting: includeExisting, phone: phone);
    await backup.run(phone: phone);
  }

  static String _statusText(BackupStatus status) {
    if (!status.enabled) return "Off";
    if (status.isRunning) return "Uploading, ${status.remaining} left";
    if (status.waitingFor != null) return "Waiting for ${status.waitingFor}";
    final last = status.lastFinished?.toLocal().toString().substring(0, 16);
    return last == null ? "On" : "Up to date since $last";
  }

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final status = ref.watch(cameraBackupProvider);
    final backup = ref.read(cameraBackupProvider.notifier);
    final phone = ref.watch(authControllerProvider).phoneNumber;

    Widget option(String title, String subtitle, bool value, void Function(bool) onChanged) => SwitchListTile(
          title: Text(title, style: const TextStyle(color: AppColors.textLight)),
          subtitle: Text(subtitle, style: const TextStyle(color: AppColors.textMuted, fontSize: 12)),
          value: value,
          onChanged: status.enabled ? onChanged : null,
        );

    return Scaffold(
      appBar: AppBar(title: const Text("Camera backup", style: TextStyle(fontWeight: FontWeight.bold))),
      body: !DeviceMedia.isSupported
          ? const Center(
              child: Padding(
                padding: EdgeInsets.all(32),
                child: Text(
                  "Camera backup is available in the Android app.",
                  textAlign: TextAlign.center,
                  style: TextStyle(color: AppColors.textMuted),
                ),
              ),
            )
          : ListView(
              padding: const EdgeInsets.all(16),
              children: [
                Card(
                  child: SwitchListTile(
                    secondary: Icon(
                      status.enabled ? Icons.cloud_done_rounded : Icons.cloud_off_rounded,
                      color: status.enabled ? AppColors.success : AppColors.textMuted,
                    ),
                    title: const Text(
                      "Back up camera photos and videos",
                      style: TextStyle(color: AppColors.textLight, fontWeight: FontWeight.w600),
                    ),
                    subtitle: Text(_statusText(status), style: const TextStyle(color: AppColors.textMuted)),
                    value: status.enabled,
                    onChanged: (on) => on ? _enable(context, ref) : backup.change(enabled: false),
                  ),
                ),
                const Padding(
                  padding: EdgeInsets.fromLTRB(12, 8, 12, 16),
                  child: Text(
                    "New pictures are encrypted and uploaded to the folder '${CameraBackup.folderName}' each time you "
                    "open the app. You can use other apps meanwhile. The notification bar shows the progress.",
                    style: TextStyle(color: AppColors.textMuted, fontSize: 12, height: 1.4),
                  ),
                ),
                Card(
                  child: Column(
                    children: [
                      option("Photos", "From the camera folder", status.photos, (v) => backup.change(photos: v)),
                      option("Videos", "Can be large", status.videos, (v) => backup.change(videos: v)),
                      option("Only on Wi-Fi", "Do not use mobile data", status.wifiOnly, (v) => backup.change(wifiOnly: v)),
                      option("Only while charging", "Saves battery", status.whileCharging,
                          (v) => backup.change(whileCharging: v)),
                    ],
                  ),
                ),
                const SizedBox(height: 24),
                ElevatedButton.icon(
                  onPressed: status.enabled && !status.isRunning && phone != null
                      ? () async {
                          if (await requirePassphrase(context, ref) != null) await backup.run(phone: phone, now: true);
                        }
                      : null,
                  icon: const Icon(Icons.backup_rounded),
                  label: const Text("Back up now"),
                ),
              ],
            ),
    );
  }
}
