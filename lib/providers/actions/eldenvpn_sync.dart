part of '../action.dart';

/// Keeps the active EldenVPN profile in sync with the live panel UUID.
///
/// Called before connecting, before delay/ping tests, and after a connect
/// config response, so a rotated UUID is always applied to the profile
/// before the core uses it.
class EldenVpnSync {
  EldenVpnSync._();

  static final EldenVpnSync instance = EldenVpnSync._();
  Future<void>? _inFlight;

  Future<void> ensureFreshProfile({
    bool refreshUuid = true,
    bool forceApply = false,
    bool queue = false,
  }) {
    final running = _inFlight;
    if (running != null) {
      if (!queue) return running;
      return running.then(
        (_) => ensureFreshProfile(
          refreshUuid: refreshUuid,
          forceApply: forceApply,
          queue: queue,
        ),
      );
    }
    final future = _ensureFreshProfile(
      refreshUuid: refreshUuid,
      forceApply: forceApply,
    );
    _inFlight = future;
    return future.whenComplete(() {
      if (identical(_inFlight, future)) _inFlight = null;
    });
  }

  Future<void> _ensureFreshProfile({
    required bool refreshUuid,
    required bool forceApply,
  }) async {
    try {
      final container = globalState.container;
      final server = EldenVpnServer.instance;
      await server.ensureCredentials();
      if (!await server.hasCredentials()) return;
      _pushProxyConfig(container, server);
      if (refreshUuid) {
        await server.refreshLiveUuid();
      }
      if (!server.liveUuidKnown) return;
      final profile = container
          .read(profilesProvider)
          .getProfile(container.read(currentProfileIdProvider));
      if (profile == null || profile.type != ProfileType.url) return;
      if (!_isLocalSubscription(profile.url, server)) return;
      final before = await _readProfileText(profile);
      await container
          .read(profilesActionProvider.notifier)
          .updateProfile(profile, apply: false);
      final latest = container.read(profilesProvider).getProfile(profile.id);
      if (latest == null) return;
      final after = await _readProfileText(latest);
      if (forceApply || before != after) {
        await container
            .read(setupActionProvider.notifier)
            .applyProfile(force: true, silence: true);
      }
    } catch (_) {}
  }

  void _pushProxyConfig(ProviderContainer container, EldenVpnServer server) {
    try {
      final port = container.read(
        patchClashConfigProvider.select((state) => state.mixedPort),
      );
      final credential = container.read(hostCredentialProvider);
      server.setProxyConfig(port, credential);
    } catch (_) {}
  }

  bool _isLocalSubscription(String url, EldenVpnServer server) {
    final uri = Uri.tryParse(url);
    if (uri == null) return false;
    if (uri.host != '127.0.0.1' && uri.host != 'localhost') return false;
    final port = uri.hasPort ? uri.port : 80;
    return port == (server.port ?? 18080);
  }

  Future<String?> _readProfileText(Profile profile) async {
    try {
      final file = await profile.file;
      if (!await file.exists()) return null;
      return await file.readAsString();
    } catch (_) {
      return null;
    }
  }
}
