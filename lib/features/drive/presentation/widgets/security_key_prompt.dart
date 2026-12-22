import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import '../../../../app/theme/app_colors.dart';
import '../../../../core/security/hardware_security_manager.dart';
import '../../../../core/security/security_key.dart';
import '../controllers/drive_controller.dart';
import 'vault_passphrase_dialog.dart';

/// Shown while the app waits for the YubiKey.
class SecurityKeyPrompt extends StatelessWidget {
  const SecurityKeyPrompt({super.key});

  /// Runs [action], which asks the key, with this prompt on screen.
  static Future<T> run<T>(BuildContext context, Future<T> Function() action) async {
    final navigator = Navigator.of(context, rootNavigator: true);
    final prompt = DialogRoute<void>(
      context: context,
      barrierDismissible: false,
      builder: (_) => const SecurityKeyPrompt(),
    );
    navigator.push(prompt);
    try {
      return await action();
    } finally {
      if (prompt.isActive) navigator.removeRoute(prompt);
    }
  }

  @override
  Widget build(BuildContext context) {
    return PopScope(
      canPop: false,
      onPopInvokedWithResult: (_, __) => SecurityKey.cancel(),
      child: const AlertDialog(
        backgroundColor: AppColors.darkCard,
        icon: Icon(Icons.nfc_rounded, color: AppColors.accent, size: 40),
        title: Text("Waiting for your security key", style: TextStyle(color: AppColors.textLight, fontSize: 17)),
        content: Text(
          "Hold your YubiKey against the back of the phone and keep it there, or plug it in. "
          "If it blinks, touch it.",
          style: TextStyle(color: AppColors.textMuted),
          textAlign: TextAlign.center,
        ),
        actions: [
          TextButton(
            onPressed: SecurityKey.cancel,
            child: Text("Cancel", style: TextStyle(color: AppColors.textMuted)),
          ),
        ],
      ),
    );
  }
}

/// Settings entry that turns the security key on and off.
class SecurityKeyTile extends ConsumerStatefulWidget {
  final String? phone;

  const SecurityKeyTile({super.key, required this.phone});

  @override
  ConsumerState<SecurityKeyTile> createState() => _SecurityKeyTileState();
}

class _SecurityKeyTileState extends ConsumerState<SecurityKeyTile> {
  bool? _locked;

  @override
  void initState() {
    super.initState();
    _refresh();
  }

  Future<void> _refresh() async {
    final locked = await HardwareSecurityManager.isLockedWithSecurityKey(widget.phone);
    if (mounted) setState(() => _locked = locked);
  }

  Future<void> _toggle(bool enable) async {
    final messenger = ScaffoldMessenger.of(context);
    final drive = ref.read(driveControllerProvider.notifier);
    try {
      String? passphrase = await drive.getSavedPassphrase(widget.phone);
      if (passphrase == null || passphrase.isEmpty) {
        if (!mounted) return;
        passphrase = await VaultPassphraseDialog.prompt(context, phone: widget.phone);
        if (passphrase == null || passphrase.isEmpty) return;
      }
      if (!enable) {
        await HardwareSecurityManager.removeSecurityKeyLock(widget.phone, passphrase);
      } else {
        if (!mounted) return;
        final pass = passphrase;
        final locked = await SecurityKeyPrompt.run(
          context,
          () => HardwareSecurityManager.lockWithSecurityKey(widget.phone, pass),
        );
        if (locked) {
          messenger.showSnackBar(const SnackBar(
            content: Text("Security key is on. Keep your passphrase: it still opens the vault if you lose the key."),
          ));
        }
      }
    } catch (e) {
      messenger.showSnackBar(SnackBar(content: Text("$e"), backgroundColor: AppColors.error));
    }
    await _refresh();
  }

  @override
  Widget build(BuildContext context) {
    return Card(
      margin: const EdgeInsets.only(bottom: 10),
      color: AppColors.darkCard,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(14),
        side: const BorderSide(color: AppColors.darkBorder),
      ),
      child: SwitchListTile(
        secondary: const Icon(Icons.nfc_rounded, color: AppColors.accent),
        title: const Text(
          "Unlock with YubiKey",
          style: TextStyle(color: AppColors.textLight, fontWeight: FontWeight.w600, fontSize: 14),
        ),
        subtitle: const Text(
          "Ask for the key after every app start",
          style: TextStyle(color: AppColors.textMuted, fontSize: 12),
        ),
        value: _locked ?? false,
        onChanged: _locked == null ? null : _toggle,
      ),
    );
  }
}
