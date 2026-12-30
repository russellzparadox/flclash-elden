import 'dart:async';

import 'package:fl_clash/common/common.dart';
import 'package:fl_clash/common/eldenvpn_server.dart';
import 'package:fl_clash/providers/providers.dart';
import 'package:fl_clash/ui/icons/icons.dart';
import 'package:fl_clash/ui/ui.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

String _formatBytes(dynamic value) {
  final bytes = value is num
      ? value.toDouble()
      : double.tryParse('${value ?? ''}') ?? 0;
  if (bytes <= 0) return '0 B';
  const units = ['B', 'KB', 'MB', 'GB', 'TB'];
  var size = bytes;
  var unit = 0;
  while (size >= 1024 && unit < units.length - 1) {
    size /= 1024;
    unit++;
  }
  return unit == 0
      ? '${size.toStringAsFixed(0)} B'
      : '${size.toStringAsFixed(unit == 1 ? 0 : 2)} ${units[unit]}';
}

String _formatDate(dynamic value) {
  if (value == null) return '—';
  final raw = value.toString();
  if (raw.isEmpty) return '—';
  final parsed = DateTime.tryParse(raw);
  if (parsed == null) return raw;
  final local = parsed.toLocal();
  String two(int n) => n.toString().padLeft(2, '0');
  return '${local.year}-${two(local.month)}-${two(local.day)} '
      '${two(local.hour)}:${two(local.minute)}';
}

int? _daysLeft(dynamic value) {
  if (value == null) return null;
  final parsed = DateTime.tryParse(value.toString());
  if (parsed == null) return null;
  final diff = parsed.difference(DateTime.now());
  return (diff.inSeconds / 86400).ceil();
}

String _formatSpeed(dynamic value) {
  final speed = value is num ? value : num.tryParse('${value ?? ''}') ?? 0;
  if (speed <= 0) return 'Unlimited';
  return '${speed.toInt()} kbps';
}

int? _mixedPort(WidgetRef ref) {
  try {
    return ref.read(
      patchClashConfigProvider.select((state) => state.mixedPort),
    );
  } catch (_) {
    return null;
  }
}

String? _proxyCredential(WidgetRef ref) {
  try {
    return ref.read(hostCredentialProvider);
  } catch (_) {
    return null;
  }
}

Future<void> showEldenVpnLoginDialog(BuildContext context) {
  return dialogs.showCommonDialog<void>(
    context: context,
    child: const EldenVpnLoginDialog(),
  );
}

class EldenVpnLoginDialog extends ConsumerStatefulWidget {
  const EldenVpnLoginDialog({super.key});

  @override
  ConsumerState<EldenVpnLoginDialog> createState() =>
      _EldenVpnLoginDialogState();
}

class _EldenVpnLoginDialogState extends ConsumerState<EldenVpnLoginDialog> {
  final _userController = TextEditingController();
  final _passController = TextEditingController();
  bool _busy = false;
  bool _obscure = true;
  bool _showLoginForm = false;
  String? _message;
  bool _isError = false;
  Map<String, dynamic>? _account;
  bool _accountLoading = false;
  bool _hasSavedCreds = false;

  @override
  void initState() {
    super.initState();
    unawaited(_loadSaved());
    unawaited(_refreshAccount());
  }

  Future<void> _loadSaved() async {
    final user = await EldenVpnServer.instance.savedUsername();
    if (!mounted) return;
    if (user.isEmpty) {
      setState(() {
        _hasSavedCreds = false;
        _showLoginForm = true;
      });
      return;
    }
    if (_userController.text.isEmpty) {
      _userController.text = user;
    }
    setState(() => _hasSavedCreds = true);
  }

  Future<void> _refreshAccount() async {
    if (_accountLoading) return;
    final server = EldenVpnServer.instance;
    if (!await server.hasCredentials()) {
      if (mounted) {
        setState(() {
          _account = null;
          _hasSavedCreds = false;
          _showLoginForm = true;
        });
      }
      return;
    }
    if (mounted) {
      setState(() {
        _hasSavedCreds = true;
        _accountLoading = true;
      });
    } else {
      _accountLoading = true;
    }
    final account = await server.fetchAccount(
      proxyPort: _mixedPort(ref),
      proxyCredential: _proxyCredential(ref),
    );
    if (!mounted) {
      _accountLoading = false;
      return;
    }
    setState(() {
      _account = account;
      _accountLoading = false;
    });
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
        _showLoginForm = false;
      } else {
        _message = result['error']?.toString() ?? 'Login failed.';
      }
    });
    if (result['ok'] == true) {
      unawaited(_refreshAccount());
    }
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

  Future<void> _revokeDevice(Map<dynamic, dynamic> device) async {
    final id = device['id'];
    if (id is! int) return;
    final name = device['name']?.toString() ?? 'This device';
    final confirmed = await dialogs.showCommonDialog<bool>(
      context: context,
      child: AlertDialog(
        title: 'Sign out device?',
        child: Text(
          '$name will be signed out from your EldenVPN account and disconnected.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(context).pop(false),
            child: const Text('Cancel'),
          ),
          TextButton(
            onPressed: () => Navigator.of(context).pop(true),
            child: const Text('Sign out device'),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;
    final ok = await EldenVpnServer.instance.revokeDevice(
      id,
      proxyPort: _mixedPort(ref),
      proxyCredential: _proxyCredential(ref),
    );
    if (!mounted) return;
    setState(() {
      _message = ok ? 'Device signed out.' : 'Failed to sign out device.';
      _isError = !ok;
    });
    unawaited(_refreshAccount());
  }

  Widget _infoRow(BuildContext context, String label, String value) {
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 3),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          SizedBox(
            width: 118,
            child: Text(
              label,
              style: AppTextStyle.footnote
                  .of(context)
                  .copyWith(color: context.colorScheme.onSurfaceVariant),
            ),
          ),
          Expanded(
            child: Text(
              value,
              style: AppTextStyle.subheadline.of(context),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildStatusChip(BuildContext context, String status) {
    final active = status.toLowerCase() == 'active';
    final color = active ? context.colorScheme.primary : context.colorScheme.error;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.14),
        borderRadius: BorderRadius.circular(999),
      ),
      child: Text(
        status,
        style: AppTextStyle.caption1.of(context).copyWith(color: color),
      ),
    );
  }

  Widget _buildDeviceList(BuildContext context, List<dynamic> devices) {
    if (devices.isEmpty) {
      return Padding(
        padding: const EdgeInsets.only(top: 4),
        child: Text(
          'No devices registered yet.',
          style: AppTextStyle.footnote
              .of(context)
              .copyWith(color: context.colorScheme.onSurfaceVariant),
        ),
      );
    }
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        for (final entry in devices)
          if (entry is Map)
            Padding(
              padding: const EdgeInsets.only(top: 6),
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Container(
                    width: 8,
                    height: 8,
                    margin: const EdgeInsets.only(top: 5),
                    decoration: BoxDecoration(
                      shape: BoxShape.circle,
                      color: entry['online'] == true
                          ? context.colorScheme.primary
                          : context.colorScheme.outline,
                    ),
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Row(
                          children: [
                            Flexible(
                              child: Text(
                                entry['name']?.toString() ?? 'Device',
                                style: AppTextStyle.subheadline.of(context),
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                              ),
                            ),
                            if (entry['current'] == true) ...[
                              const SizedBox(width: 6),
                              Container(
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 6,
                                  vertical: 1,
                                ),
                                decoration: BoxDecoration(
                                  color: context.colorScheme.primaryContainer,
                                  borderRadius: BorderRadius.circular(999),
                                ),
                                child: Text(
                                  'This device',
                                  style: AppTextStyle.caption2.of(context),
                                ),
                              ),
                            ],
                          ],
                        ),
                        Text(
                          '${entry['platform'] ?? ''} ${entry['app_version'] ?? ''}'
                          ' · ${entry['online'] == true ? 'Online' : 'Offline'}'
                          ' · Last seen ${_formatDate(entry['last_seen_at'])}',
                          style: AppTextStyle.caption1.of(context).copyWith(
                            color: context.colorScheme.onSurfaceVariant,
                          ),
                        ),
                      ],
                    ),
                  ),
                  if (entry['current'] != true)
                    TextButton(
                      onPressed: () => _revokeDevice(entry),
                      child: const Text('Sign out'),
                    ),
                ],
              ),
            ),
      ],
    );
  }

  Widget _buildAccountInfo(BuildContext context) {
    final account = _account;
    if (account == null) {
      return Container(
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
        decoration: BoxDecoration(
          color: context.colorScheme.surfaceContainerHighest.withValues(
            alpha: 0.5,
          ),
          borderRadius: BorderRadius.circular(10),
        ),
        child: Row(
          children: [
            const GlyphIcon(AppGlyphs.devices, size: 18),
            const SizedBox(width: 8),
            Expanded(
              child: Text(
                'Connected devices: —',
                style: AppTextStyle.subheadline.of(context),
              ),
            ),
            if (_accountLoading)
              const GlyphIcon(AppGlyphs.refresh, size: 16)
            else
              GestureDetector(
                onTap: _refreshAccount,
                child: const GlyphIcon(AppGlyphs.refresh, size: 18),
              ),
          ],
        ),
      );
    }

    final username = account['username']?.toString() ?? '';
    final status = account['status']?.toString() ?? '—';
    final plan = account['plan']?.toString();
    final expiresRaw = account['expires_at'];
    final days = _daysLeft(expiresRaw);
    final daysText = days == null
        ? '—'
        : days < 0
            ? 'Expired'
            : '$days days left';
    final online = account['devices'] ?? 0;
    final limitRaw = account['device_limit'];
    final limitText = (limitRaw is num && limitRaw > 0) ? '$limitRaw' : '∞';
    final trafficUsed = account['traffic_used_bytes'];
    final trafficLimit = account['traffic_limit_bytes'];
    final trafficLimitText = (trafficLimit is num && trafficLimit > 0)
        ? _formatBytes(trafficLimit)
        : 'Unlimited';
    final vipAccess = account['vip_access'] == true;
    final vipUsed = account['vip_traffic_used_bytes'];
    final vipLimit = account['vip_traffic_limit_bytes'];
    final vipLimitText = (vipLimit is num && vipLimit > 0)
        ? _formatBytes(vipLimit)
        : 'Unlimited';
    final referral = account['referral_code']?.toString() ?? '';
    final accountId = account['account_id'];
    final rawDevices = account['device_list'];
    final devices = rawDevices is List ? rawDevices : const <dynamic>[];

    return Container(
      padding: const EdgeInsets.all(10),
      decoration: BoxDecoration(
        color: context.colorScheme.surfaceContainerHighest.withValues(
          alpha: 0.4,
        ),
        borderRadius: BorderRadius.circular(10),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              Expanded(
                child: Text(
                  username.isEmpty ? 'EldenVPN Account' : username,
                  style: AppTextStyle.headline.of(context),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
              ),
              const SizedBox(width: 6),
              _buildStatusChip(context, status),
              const SizedBox(width: 6),
              GestureDetector(
                onTap: _refreshAccount,
                child: _accountLoading
                    ? const GlyphIcon(AppGlyphs.refresh, size: 16)
                    : const GlyphIcon(AppGlyphs.refresh, size: 18),
              ),
            ],
          ),
          const SizedBox(height: 8),
          _infoRow(context, 'Plan', plan ?? '—'),
          _infoRow(
            context,
            'Expires',
            '${_formatDate(expiresRaw)} ($daysText)',
          ),
          _infoRow(context, 'Connected devices', '$online / $limitText'),
          _infoRow(
            context,
            'Standard traffic',
            '${_formatBytes(trafficUsed)} / $trafficLimitText',
          ),
          if (vipAccess)
            _infoRow(
              context,
              'VIP traffic',
              '${_formatBytes(vipUsed)} / $vipLimitText',
            ),
          _infoRow(context, 'VIP access', vipAccess ? 'Yes' : 'No'),
          _infoRow(context, 'Speed limit', _formatSpeed(account['speed_limit_kbps'])),
          _infoRow(
            context,
            'Auto renew',
            account['auto_renew'] == true ? 'Yes' : 'No',
          ),
          if (referral.isNotEmpty) _infoRow(context, 'Referral code', referral),
          if (accountId != null) _infoRow(context, 'Account ID', '$accountId'),
          const SizedBox(height: 8),
          Text(
            'Devices',
            style: AppTextStyle.headline.of(context),
          ),
          _buildDeviceList(context, devices),
        ],
      ),
    );
  }

  Widget _buildLoginForm(BuildContext context) {
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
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
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    final profileUrl = EldenVpnServer.instance.profileUrl;
    final loggedIn = _hasSavedCreds || _account != null;
    return AlertDialog(
      title: 'EldenVPN Account',
      actions: [
        TextButton(
          onPressed: _busy ? null : () => Navigator.of(context).pop(),
          child: const Text('Close'),
        ),
        if (_showLoginForm || !loggedIn)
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
            _buildAccountInfo(context),
            const SizedBox(height: 8),
            if (!loggedIn)
              const Text(
                'Sign in with your EldenVPN account. The app fetches the current UUID and handles connect, heartbeat and disconnect API calls automatically.',
              )
            else
              Align(
                alignment: Alignment.centerLeft,
                child: TextButton(
                  onPressed: _busy
                      ? null
                      : () => setState(
                            () => _showLoginForm = !_showLoginForm,
                          ),
                  child: Text(
                    _showLoginForm
                        ? 'Hide login form'
                        : 'Change account / re-login',
                  ),
                ),
              ),
            if (_showLoginForm || !loggedIn) ...[
              const SizedBox(height: 8),
              _buildLoginForm(context),
            ],
            const Divider(),
            const SizedBox(height: 4),
            const Text(
              'Local profile URL (add in Profiles -> Add profile from URL):',
            ),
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

/// Compact live line for the Profiles page header showing the account summary
/// and the number of devices currently marked online in the panel.
class EldenVpnDeviceSummary extends ConsumerStatefulWidget {
  const EldenVpnDeviceSummary({super.key});

  @override
  ConsumerState<EldenVpnDeviceSummary> createState() =>
      _EldenVpnDeviceSummaryState();
}

class _EldenVpnDeviceSummaryState extends ConsumerState<EldenVpnDeviceSummary> {
  Map<String, dynamic>? _account;
  bool _loading = false;
  bool _hasSavedCreds = false;
  Timer? _timer;

  @override
  void initState() {
    super.initState();
    unawaited(_refresh());
    _timer = Timer.periodic(
      const Duration(seconds: 20),
      (_) => unawaited(_refresh()),
    );
    ref.listenManual(isStartProvider, (prev, next) {
      if (prev == next) return;
      Future<void>.delayed(
        const Duration(seconds: 2),
        () => unawaited(_refresh()),
      );
    });
  }

  @override
  void dispose() {
    _timer?.cancel();
    super.dispose();
  }

  Future<void> _refresh() async {
    if (_loading) return;
    final server = EldenVpnServer.instance;
    if (!await server.hasCredentials()) {
      if (mounted) {
        setState(() {
          _account = null;
          _hasSavedCreds = false;
        });
      }
      return;
    }
    _hasSavedCreds = true;
    _loading = true;
    final account = await server.fetchAccount(
      proxyPort: _mixedPort(ref),
      proxyCredential: _proxyCredential(ref),
    );
    _loading = false;
    if (!mounted) return;
    setState(() {
      _account = account;
      _hasSavedCreds = true;
    });
  }

  @override
  Widget build(BuildContext context) {
    final account = _account;
    if (account == null) {
      final text = _hasSavedCreds
          ? 'EldenVPN account: connected devices — (tap to open account)'
          : 'EldenVPN account: not signed in — tap to sign in';
      return GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: () => showEldenVpnLoginDialog(context),
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 9),
          decoration: BoxDecoration(
            color: context.colorScheme.surfaceContainerHighest.withValues(
              alpha: 0.45,
            ),
            borderRadius: BorderRadius.circular(12),
          ),
          child: Row(
            children: [
              const GlyphIcon(AppGlyphs.devices, size: 18),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  text,
                  style: AppTextStyle.subheadline.of(context),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
              ),
              const GlyphIcon(AppGlyphs.chevronForward, size: 16),
            ],
          ),
        ),
      );
    }
    final username = account['username']?.toString() ?? 'EldenVPN Account';
    final plan = account['plan']?.toString();
    final status = account['status']?.toString() ?? '—';
    final online = account['devices'] ?? 0;
    final limitRaw = account['device_limit'];
    final limitText = (limitRaw is num && limitRaw > 0) ? '$limitRaw' : '∞';
    final trafficUsed = account['traffic_used_bytes'];
    final trafficLimit = account['traffic_limit_bytes'];
    final trafficLimitText = (trafficLimit is num && trafficLimit > 0)
        ? _formatBytes(trafficLimit)
        : 'Unlimited';
    final days = _daysLeft(account['expires_at']);
    final daysText = days == null
        ? '—'
        : days < 0
            ? 'Expired'
            : '$days days left';
    final title = plan == null || plan.isEmpty
        ? username
        : '$username · $plan';
    final subtitle =
        'Connected devices: $online / $limitText · '
        'Traffic: ${_formatBytes(trafficUsed)} / $trafficLimitText · '
        '$daysText';
    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTap: () => showEldenVpnLoginDialog(context),
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 9),
        decoration: BoxDecoration(
          color: context.colorScheme.surfaceContainerHighest.withValues(
            alpha: 0.45,
          ),
          borderRadius: BorderRadius.circular(12),
        ),
        child: Row(
          children: [
            const GlyphIcon(AppGlyphs.account, size: 18),
            const SizedBox(width: 8),
            Expanded(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      Flexible(
                        child: Text(
                          title,
                          style: AppTextStyle.subheadline.of(context),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                        ),
                      ),
                      const SizedBox(width: 6),
                      Text(
                        status,
                        style: AppTextStyle.caption1.of(context).copyWith(
                          color: status.toLowerCase() == 'active'
                              ? context.colorScheme.primary
                              : context.colorScheme.error,
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 2),
                  Text(
                    subtitle,
                    style: AppTextStyle.caption1.of(context).copyWith(
                      color: context.colorScheme.onSurfaceVariant,
                    ),
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                  ),
                ],
              ),
            ),
            const SizedBox(width: 6),
            GestureDetector(
              onTap: _refresh,
              child: _loading
                  ? const GlyphIcon(AppGlyphs.refresh, size: 16)
                  : const GlyphIcon(AppGlyphs.refresh, size: 18),
            ),
          ],
        ),
      ),
    );
  }
}
