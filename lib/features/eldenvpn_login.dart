import 'dart:async';

import 'package:fl_clash/common/eldenvpn_server.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

Future<void> showEldenVpnLoginDialog(BuildContext context) {
  return showDialog<void>(
    context: context,
    builder: (_) => const EldenVpnLoginDialog(),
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
    if (user.isNotEmpty) {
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
      _message = 'Profile URL copied. Add it in Profiles -> Add profile from URL.';
      _isError = false;
    });
  }

  @override
  Widget build(BuildContext context) {
    final profileUrl = EldenVpnServer.instance.profileUrl;
    return AlertDialog(
      title: const Text('EldenVPN Login'),
      content: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 380),
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              const Text(
                'Sign in with your EldenVPN account. The app fetches the current UUID automatically and keeps your profile updated.',
              ),
              const SizedBox(height: 12),
              TextField(
                controller: _userController,
                enabled: !_busy,
                textInputAction: TextInputAction.next,
                decoration: const InputDecoration(
                  labelText: 'Username',
                  border: OutlineInputBorder(),
                ),
              ),
              const SizedBox(height: 10),
              TextField(
                controller: _passController,
                enabled: !_busy,
                obscureText: _obscure,
                onSubmitted: (_) {
                  if (!_busy) _login();
                },
                decoration: InputDecoration(
                  labelText: 'Password',
                  border: const OutlineInputBorder(),
                  suffixIcon: IconButton(
                    icon: Icon(_obscure ? Icons.visibility : Icons.visibility_off),
                    onPressed: () => setState(() => _obscure = !_obscure),
                  ),
                ),
              ),
              const SizedBox(height: 10),
              Row(
                children: [
                  Expanded(
                    child: Text(
                      profileUrl,
                      style: Theme.of(context).textTheme.bodySmall,
                    ),
                  ),
                  IconButton(
                    tooltip: 'Copy profile URL',
                    onPressed: _copyUrl,
                    icon: const Icon(Icons.copy, size: 18),
                  ),
                ],
              ),
              if (_message != null) ...[
                const SizedBox(height: 8),
                Text(
                  _message!,
                  style: TextStyle(
                    color: _isError
                        ? Theme.of(context).colorScheme.error
                        : Theme.of(context).colorScheme.primary,
                  ),
                ),
              ],
            ],
          ),
        ),
      ),
      actions: [
        TextButton(
          onPressed: _busy ? null : () => Navigator.of(context).pop(),
          child: const Text('Close'),
        ),
        FilledButton(
          onPressed: _busy ? null : _login,
          child: Text(_busy ? 'Signing in...' : 'Login & Save'),
        ),
      ],
    );
  }
}
