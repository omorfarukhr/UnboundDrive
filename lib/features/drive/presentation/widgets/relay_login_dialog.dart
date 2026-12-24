import 'package:flutter/material.dart';
import '../../../../app/theme/app_colors.dart';
import '../../../../core/constants/network_config.dart';
import '../../../../core/telegram/bridge_session.dart';

/// Logs this device in to the Share Relay. On a phone the app talks to Telegram
/// directly, so the relay does not know the user until they confirm a code once.
class RelayLoginDialog extends StatefulWidget {
  final String phone;

  const RelayLoginDialog({super.key, required this.phone});

  /// Returns true once the relay accepted the login.
  static Future<bool> show(BuildContext context, String phone) async =>
      await showDialog<bool>(
        context: context,
        barrierDismissible: false,
        builder: (_) => RelayLoginDialog(phone: phone),
      ) ??
      false;

  @override
  State<RelayLoginDialog> createState() => _RelayLoginDialogState();
}

class _RelayLoginDialogState extends State<RelayLoginDialog> {
  final _input = TextEditingController();
  BridgeLogin? _login;
  bool _needsPassword = false;
  bool _busy = false;
  String? _error;

  @override
  void dispose() {
    _input.dispose();
    super.dispose();
  }

  Future<void> _next() async {
    if (_busy) return;
    final login = _login;
    final answer = _needsPassword ? _input.text : _input.text.trim();
    if (login != null && answer.isEmpty) return;

    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      if (login == null) {
        final started = await BridgeLogin.start(widget.phone);
        if (mounted) setState(() => _login = started);
      } else {
        final user = _needsPassword ? await login.submitPassword(answer) : await login.submitCode(answer);
        if (!mounted) return;
        if (user != null) {
          Navigator.of(context).pop(true);
          return;
        }
        _input.clear();
        setState(() => _needsPassword = true);
      }
    } catch (e) {
      if (mounted) setState(() => _error = "$e");
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final explanation = _login == null
        ? "Share links go through ${NetworkConfig.relayOrigin}. Confirm once that this is your account: "
            "Telegram will send you a login code."
        : _needsPassword
            ? "Enter your Telegram two-step verification password."
            : "Enter the code Telegram sent you.";

    return AlertDialog(
      scrollable: true, // the keyboard takes half of the screen
      backgroundColor: AppColors.darkCard,
      title: const Text(
        "Log in to Share Relay",
        style: TextStyle(color: AppColors.textLight, fontWeight: FontWeight.bold),
      ),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(explanation, style: const TextStyle(color: AppColors.textMuted, fontSize: 13)),
          if (_login != null) ...[
            const SizedBox(height: 12),
            TextField(
              key: ValueKey(_needsPassword),
              controller: _input,
              autofocus: true,
              obscureText: _needsPassword,
              keyboardType: _needsPassword ? TextInputType.visiblePassword : TextInputType.number,
              style: const TextStyle(color: AppColors.textLight),
              decoration: InputDecoration(hintText: _needsPassword ? "Password" : "Login code"),
              onSubmitted: (_) => _next(),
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
          onPressed: _busy ? null : () => Navigator.of(context).pop(false),
          child: const Text("Cancel", style: TextStyle(color: AppColors.textMuted)),
        ),
        ElevatedButton(
          onPressed: _busy ? null : _next,
          child: _busy
              ? const SizedBox(width: 16, height: 16, child: CircularProgressIndicator(strokeWidth: 2))
              : Text(_login == null ? "Send code" : "Log in"),
        ),
      ],
    );
  }
}
