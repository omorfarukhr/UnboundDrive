import 'package:flutter/material.dart';
import '../../../../app/theme/app_colors.dart';

class VaultPassphraseDialog extends StatefulWidget {
  final String title;
  final String subtitle;
  final bool isSetup;

  const VaultPassphraseDialog({
    super.key,
    this.title = "Unlock Your Vault",
    this.subtitle = "Enter your personal Vault Passphrase to encrypt & decrypt files locally on this device.",
    this.isSetup = false,
  });

  static Future<String?> prompt(
    BuildContext context, {
    String? title,
    String? subtitle,
    bool isSetup = false,
  }) {
    return showDialog<String>(
      context: context,
      barrierDismissible: false,
      builder: (ctx) => VaultPassphraseDialog(
        title: title ?? (isSetup ? "Create Vault Passphrase" : "Unlock Your Vault"),
        subtitle: subtitle ??
            (isSetup
                ? "Because UnboundDrive is open-source & Zero-Knowledge, only this passphrase can decrypt your files across devices. Never share it."
                : "Enter your Vault Passphrase to decrypt your files."),
        isSetup: isSetup,
      ),
    );
  }

  @override
  State<VaultPassphraseDialog> createState() => _VaultPassphraseDialogState();
}

class _VaultPassphraseDialogState extends State<VaultPassphraseDialog> {
  final _passController = TextEditingController();
  final _confirmController = TextEditingController();
  bool _obscure = true;
  String? _error;

  @override
  void dispose() {
    _passController.dispose();
    _confirmController.dispose();
    super.dispose();
  }

  void _submit() {
    final pass = _passController.text;
    if (pass.length < 4) {
      setState(() => _error = "Passphrase must be at least 4 characters.");
      return;
    }
    if (widget.isSetup && _confirmController.text.isNotEmpty && _confirmController.text != pass) {
      setState(() => _error = "Passphrases do not match.");
      return;
    }
    if (widget.isSetup && _confirmController.text.isEmpty) {
      setState(() => _error = "Please confirm your passphrase.");
      return;
    }
    Navigator.of(context).pop(pass);
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      backgroundColor: AppColors.darkCard,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(20),
        side: const BorderSide(color: AppColors.darkBorder),
      ),
      title: Row(
        children: [
          const Icon(Icons.vpn_key_rounded, color: AppColors.accent),
          const SizedBox(width: 10),
          Expanded(
            child: Text(
              widget.title,
              style: const TextStyle(color: AppColors.textLight, fontWeight: FontWeight.bold, fontSize: 17),
            ),
          ),
        ],
      ),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            widget.subtitle,
            style: const TextStyle(color: AppColors.textMuted, fontSize: 12.5, height: 1.4),
          ),
          const SizedBox(height: 16),
          TextField(
            controller: _passController,
            obscureText: _obscure,
            autofocus: true,
            style: const TextStyle(color: AppColors.textLight),
            onSubmitted: (_) {
              if (!widget.isSetup) _submit();
            },
            decoration: InputDecoration(
              labelText: "Vault Passphrase",
              labelStyle: const TextStyle(color: AppColors.textMuted),
              filled: true,
              fillColor: AppColors.darkSurface,
              border: OutlineInputBorder(borderRadius: BorderRadius.circular(12)),
              suffixIcon: IconButton(
                icon: Icon(_obscure ? Icons.visibility_off_rounded : Icons.visibility_rounded, color: AppColors.textMuted),
                onPressed: () => setState(() => _obscure = !_obscure),
              ),
            ),
          ),
          if (widget.isSetup) ...[
            const SizedBox(height: 12),
            TextField(
              controller: _confirmController,
              obscureText: _obscure,
              style: const TextStyle(color: AppColors.textLight),
              onSubmitted: (_) => _submit(),
              decoration: InputDecoration(
                labelText: "Confirm Passphrase",
                labelStyle: const TextStyle(color: AppColors.textMuted),
                filled: true,
                fillColor: AppColors.darkSurface,
                border: OutlineInputBorder(borderRadius: BorderRadius.circular(12)),
              ),
            ),
          ],
          if (_error != null) ...[
            const SizedBox(height: 10),
            Text(_error!, style: const TextStyle(color: AppColors.error, fontSize: 12)),
          ],
        ],
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(null),
          child: const Text("Cancel", style: TextStyle(color: AppColors.textMuted)),
        ),
        ElevatedButton(
          onPressed: _submit,
          child: Text(widget.isSetup ? "Save Passphrase" : "Unlock"),
        ),
      ],
    );
  }
}
