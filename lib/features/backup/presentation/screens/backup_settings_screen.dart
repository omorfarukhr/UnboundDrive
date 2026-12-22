import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';
import '../../../../app/theme/app_colors.dart';
import '../../../auth/presentation/controllers/auth_controller.dart';
import '../../../drive/presentation/controllers/drive_controller.dart';
import '../../../drive/presentation/widgets/vault_passphrase_dialog.dart';
import '../../../transfers/data/active_upload_notifier.dart';

class BackupSettingsScreen extends ConsumerStatefulWidget {
  const BackupSettingsScreen({super.key});

  @override
  ConsumerState<BackupSettingsScreen> createState() => _BackupSettingsScreenState();
}

class _BackupSettingsScreenState extends ConsumerState<BackupSettingsScreen> {
  bool _autoBackupEnabled = false;
  bool _backupPhotos = true;
  bool _backupVideos = true;
  bool _wifiOnly = true;
  bool _whileCharging = false;

  @override
  void initState() {
    super.initState();
    _loadPrefs();
  }

  Future<void> _loadPrefs() async {
    final prefs = await SharedPreferences.getInstance();
    if (!mounted) return;
    setState(() {
      _autoBackupEnabled = prefs.getBool("ubd_pref_auto_backup") ?? false;
      _backupPhotos = prefs.getBool("ubd_pref_backup_photos") ?? true;
      _backupVideos = prefs.getBool("ubd_pref_backup_videos") ?? true;
      _wifiOnly = prefs.getBool("ubd_pref_wifi_only") ?? true;
      _whileCharging = prefs.getBool("ubd_pref_while_charging") ?? false;
    });
  }

  Future<void> _savePref(String key, bool value) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(key, value);
  }

  Future<void> _runManualBackup() async {
    final auth = ref.read(authControllerProvider);
    final driveCtrl = ref.read(driveControllerProvider.notifier);
    String? pass = await driveCtrl.getSavedPassphrase(auth.phoneNumber);
    if (pass == null || pass.isEmpty) {
      if (!mounted) return;
      pass = await VaultPassphraseDialog.prompt(
        context,
        phone: auth.phoneNumber,
        isSetup: ref.read(driveControllerProvider).isEmpty,
        subtitle: "Enter your Vault Passphrase to encrypt & back up selected photos or videos.",
      );
      if (pass == null || pass.isEmpty) return;
      await driveCtrl.setVaultPassphrase(pass, auth.phoneNumber);
    }
    try {
      await driveCtrl.pickAndUploadMedia(
        masterPassword: pass,
        userPhone: auth.phoneNumber,
      );
    } catch (e) {
      ref.read(activeUploadProvider.notifier).failUpload(e.toString());
    }
  }

  @override
  Widget build(BuildContext context) {
    final itemCount = ref.watch(driveControllerProvider).where((i) => !i.isFolder).length;
    return Scaffold(
      appBar: AppBar(
        title: const Text("Media Backup", style: TextStyle(fontWeight: FontWeight.bold)),
      ),
      body: ListView(
        padding: const EdgeInsets.all(16),
        children: [
          // Status Card
          Container(
            padding: const EdgeInsets.all(18),
            decoration: BoxDecoration(
              color: AppColors.darkCard,
              borderRadius: BorderRadius.circular(20),
              border: Border.all(color: AppColors.darkBorder),
            ),
            child: Row(
              children: [
                Container(
                  padding: const EdgeInsets.all(12),
                  decoration: BoxDecoration(
                    color: AppColors.primary.withValues(alpha: 0.15),
                    borderRadius: BorderRadius.circular(16),
                  ),
                  child: const Icon(Icons.backup_rounded, color: AppColors.accent, size: 28),
                ),
                const SizedBox(width: 14),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        "$itemCount File(s) Protected in Vault",
                        style: const TextStyle(color: AppColors.textLight, fontWeight: FontWeight.bold, fontSize: 16),
                      ),
                      const SizedBox(height: 4),
                      const Text(
                        "Tap Back Up Media Now to encrypt & upload photos/videos. OS background auto-sync activates with Native TDLib.",
                        style: TextStyle(color: AppColors.textMuted, fontSize: 12),
                      ),
                    ],
                  ),
                ),
              ],
            ),
          ),

          const SizedBox(height: 24),
          const Text("BACKUP PREFERENCES", style: TextStyle(color: AppColors.textMuted, fontSize: 12, fontWeight: FontWeight.bold, letterSpacing: 0.5)),
          const SizedBox(height: 8),

          Card(
            child: Column(
              children: [
                SwitchListTile(
                  value: _autoBackupEnabled,
                  activeThumbColor: AppColors.accent,
                  title: const Text("Auto-Backup Preference (Native Phase)", style: TextStyle(color: AppColors.textLight, fontWeight: FontWeight.w600)),
                  subtitle: const Text("Save preference for upcoming background gallery worker", style: TextStyle(color: AppColors.textMuted, fontSize: 12)),
                  onChanged: (val) {
                    setState(() => _autoBackupEnabled = val);
                    _savePref("ubd_pref_auto_backup", val);
                  },
                ),
                const Divider(color: AppColors.darkBorder, height: 1),
                SwitchListTile(
                  value: _backupPhotos,
                  activeThumbColor: AppColors.accent,
                  title: const Text("Photos (DCIM & Camera)", style: TextStyle(color: AppColors.textLight)),
                  onChanged: _autoBackupEnabled
                      ? (val) {
                          setState(() => _backupPhotos = val);
                          _savePref("ubd_pref_backup_photos", val);
                        }
                      : null,
                ),
                const Divider(color: AppColors.darkBorder, height: 1),
                SwitchListTile(
                  value: _backupVideos,
                  activeThumbColor: AppColors.accent,
                  title: const Text("Videos", style: TextStyle(color: AppColors.textLight)),
                  onChanged: _autoBackupEnabled
                      ? (val) {
                          setState(() => _backupVideos = val);
                          _savePref("ubd_pref_backup_videos", val);
                        }
                      : null,
                ),
              ],
            ),
          ),

          const SizedBox(height: 24),
          const Text("NETWORK & BATTERY", style: TextStyle(color: AppColors.textMuted, fontSize: 12, fontWeight: FontWeight.bold, letterSpacing: 0.5)),
          const SizedBox(height: 8),

          Card(
            child: Column(
              children: [
                SwitchListTile(
                  value: _wifiOnly,
                  activeThumbColor: AppColors.accent,
                  title: const Text("Back up over Wi-Fi only", style: TextStyle(color: AppColors.textLight, fontWeight: FontWeight.w600)),
                  subtitle: const Text("Avoid using mobile data allowance", style: TextStyle(color: AppColors.textMuted, fontSize: 12)),
                  onChanged: (val) {
                    setState(() => _wifiOnly = val);
                    _savePref("ubd_pref_wifi_only", val);
                  },
                ),
                const Divider(color: AppColors.darkBorder, height: 1),
                SwitchListTile(
                  value: _whileCharging,
                  activeThumbColor: AppColors.accent,
                  title: const Text("Only while charging", style: TextStyle(color: AppColors.textLight)),
                  subtitle: const Text("Conserve battery power during heavy uploads", style: TextStyle(color: AppColors.textMuted, fontSize: 12)),
                  onChanged: (val) {
                    setState(() => _whileCharging = val);
                    _savePref("ubd_pref_while_charging", val);
                  },
                ),
              ],
            ),
          ),

          const SizedBox(height: 32),
          ElevatedButton.icon(
            onPressed: _runManualBackup,
            icon: const Icon(Icons.cloud_upload_rounded),
            label: const Text("Back Up Media Now"),
          ),
        ],
      ),
    );
  }
}
