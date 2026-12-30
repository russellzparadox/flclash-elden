import 'dart:async';

import 'package:fl_clash/common/common.dart';
import 'package:fl_clash/common/eldenvpn_server.dart';
import 'package:fl_clash/ui/ui.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

Future<void> showEldenVpnLoginDialog(BuildContext context) {
  return dialogs.showCommonDialog<void>(
    context: context,
    child: const EldenVpnLoginDialog(),
  );
}

class EldenVpnLoginDialog extends StatefulWidget {
  const EldenVpnLoginDialog({super.key});

  @override
  State<EldenVpnLoginDialog> createState() => _EldenVpnLoginDialogState();
}

class _EldenVpnLoginDialogState extends State<EldenVpnLoginDialog> {
  final _userController = TextEditingController();
  final _passController = TextEditingController();
  bool _busy = false;
  bool _obscure = true;
  String? _message;
  bool _isError = false;

  @override
  void initState() {
    super.initState();
    unawaited(_loadSaved());
  }

  Future<void> _loadSaved() async {
    final user = await EldenVpnServer.instance.savedUsername();
    if (!mounted) return;
    if (user.isNotEmpty && _userController.text.isEmpty) {
      _userController.text = user;
      setState(() {});
    }
  }

  @override
  void dispose() {
    _userController.dispose();
    _passController.dispose();
    super.dispose();
  }

  Future<void> _login() async {
    final user = _userController.text.trim();
    final pass = _passController.text;
    if (user.isEmpty || pass.isEmpty) {
      setState(() {
        _message = 'Enter both username and password.';
        _isError = true;
      });
      return;
    }
    setState(() {
      _busy = true;
      _message = 'Logging in to EldenVPN...';
      _isError = false;
    });
    final result = await EldenVpnServer.instance.loginAndSave(user, pass);
    if (!mounted) return;
    setState(() {
      _busy = false;
      _isError = result['ok'] != true;
      if (result['ok'] == true) {
        final warning = result['warning'];
        _message = warning == null
            ? 'Logged in. Current UUID: ${result['uuid']}'
            : '$warning';
        _passController.clear();
      } else {
        _message = result['error']?.toString() ?? 'Login failed.';
      }
    });
  }

  Future<void> _copyUrl() async {
    await Clipboard.setData(
      ClipboardData(text: EldenVpnServer.instance.profileUrl),
    );
    if (!mounted) return;
    setState(() {
      _message = 'Profile URL copied. Add it in Profiles -> add from URL.';
      _isError = false;
    });
  }

  @override
  Widget build(BuildContext context) {
    final profileUrl = EldenVpnServer.instance.profileUrl;
    return AlertDialog(
      title: 'EldenVPN Login',
      actions: [
        TextButton(
          onPressed: _busy ? null : () => Navigator.of(context).pop(),
          child: const Text('Close'),
        ),
        TextButton(
          onPressed: _busy ? null : _login,
          child: Text(_busy ? 'Signing in...' : 'Login & Save'),
        ),
      ],
      child: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            const Text(
              'Sign in with your EldenVPN account. The app fetches the current UUID and handles connect, heartbeat and disconnect API calls automatically.',
            ),
            const SizedBox(height: 12),
            const Text('Username'),
            const SizedBox(height: 4),
            FilledInputTheme(
              borderRadius: AppRadius.lg,
              contentPadding: const EdgeInsets.symmetric(
                horizontal: 12,
                vertical: 10,
              ),
              child: TextField(
                controller: _userController,
                enabled: !_busy,
                textInputAction: TextInputAction.next,
                decoration: const InputDecoration(hintText: 'Username'),
              ),
            ),
            const SizedBox(height: 10),
            const Text('Password'),
            const SizedBox(height: 4),
            FilledInputTheme(
              borderRadius: AppRadius.lg,
              contentPadding: const EdgeInsets.symmetric(
                horizontal: 12,
                vertical: 10,
              ),
              child: TextField(
                controller: _passController,
                enabled: !_busy,
                obscureText: _obscure,
                onSubmitted: (_) {
                  if (!_busy) _login();
                },
                decoration: const InputDecoration(hintText: 'Password'),
              ),
            ),
            const SizedBox(height: 4),
            Align(
              alignment: Alignment.centerLeft,
              child: TextButton(
                onPressed: () => setState(() => _obscure = !_obscure),
                child: Text(_obscure ? 'Show password' : 'Hide password'),
              ),
            ),
            const Divider(),
            const SizedBox(height: 4),
            const Text('Local profile URL (add in Profiles -> Add profile from URL):'),
            const SizedBox(height: 4),
            Text(profileUrl),
            const SizedBox(height: 4),
            Align(
              alignment: Alignment.centerLeft,
              child: TextButton(
                onPressed: _copyUrl,
                child: const Text('Copy profile URL'),
              ),
            ),
            if (_message != null) ...[
              const SizedBox(height: 8),
              Text(
                _message!,
                style: TextStyle(
                  color: _isError
                      ? context.colorScheme.error
                      : context.colorScheme.primary,
                ),
              ),
            ],
          ],
        ),
      ),
    );
  }
}
