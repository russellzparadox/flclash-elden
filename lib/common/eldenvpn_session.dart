import 'dart:async';
import 'dart:convert';

import 'package:fl_clash/common/compute.dart';
import 'package:fl_clash/common/eldenvpn_server.dart';
import 'package:fl_clash/common/print.dart';
import 'package:fl_clash/providers/providers.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

/// Mirrors the official EldenVPN connect lifecycle:
/// /api/connect on VPN start, /api/heartbeat every heartbeat_seconds while
/// connected, /api/disconnect (after a final heartbeat) on VPN stop.
class EldenVpnSession {
  EldenVpnSession._();

  static final EldenVpnSession instance = EldenVpnSession._();

  int? _sessionId;
  Timer? _timer;
  int _heartbeatSeconds = 60;
  num _lastUp = 0;
  num _lastDown = 0;
  bool _starting = false;
  bool _recovering = false;
  Timer? _retryTimer;
  Timer? _healthTimer;
  bool _probing = false;
  int _healthFailures = 0;
  bool _handlingTunnelDown = false;
  int _retrySeconds = 10;
  String? _connectedProxy;
  int? _mixedPort;
  String? _proxyCredential;

  int? get sessionId => _sessionId;

  String? _uuidFromConfig(String raw) {
    try {
      final cfg = jsonDecode(raw);
      if (cfg is Map && cfg['outbounds'] is List) {
        for (final outbound in cfg['outbounds'] as List) {
          if (outbound is Map && outbound['protocol'] == 'vless') {
            final vnext = outbound['settings']?['vnext'];
            if (vnext is List && vnext.isNotEmpty) {
              final users = vnext.first['users'];
              if (users is List &&
                  users.isNotEmpty &&
                  users.first['id'] is String) {
                return users.first['id'] as String;
              }
            }
          }
        }
      }
    } catch (_) {}
    return null;
  }

  String? _resolveSelectedProxy(WidgetRef ref) {
    try {
      final groups = ref.read(groupsProvider);
      final selectedMap = ref.read(selectedMapProvider);
      final name = computeRealSelectedProxyState(
        '🚀 Proxy',
        groups: groups,
        selectedMap: selectedMap,
      ).proxyName;
      return name.isEmpty ? null : name;
    } catch (_) {
      return null;
    }
  }

  void _captureProxySettings(WidgetRef ref) {
    try {
      _mixedPort = ref.read(
        patchClashConfigProvider.select((state) => state.mixedPort),
      );
      _proxyCredential = ref.read(hostCredentialProvider);
      EldenVpnServer.instance.setProxyConfig(
        _mixedPort,
        _proxyCredential ?? '',
      );
    } catch (_) {}
  }

  Future<Map<String, dynamic>?> _apiWithFallback(
    String path,
    String method,
    Map<String, dynamic>? body,
  ) async {
    final server = EldenVpnServer.instance;
    final direct = await server.rawApi(path, method, body);
    if (direct != null) return direct;
    final port = _mixedPort;
    if (port == null || port <= 0) return null;
    try {
      return await server.rawApi(
        path,
        method,
        body,
        proxyPort: port,
        proxyCredential: _proxyCredential,
      );
    } catch (_) {
      return null;
    }
  }

  void _cancelRetry() {
    _retryTimer?.cancel();
    _retryTimer = null;
  }

  void _cancelHealthTimer() {
    _healthTimer?.cancel();
    _healthTimer = null;
  }

  void _scheduleRetry(WidgetRef ref) {
    if (_retryTimer?.isActive == true) return;
    final seconds = _retrySeconds;
    _retrySeconds = (_retrySeconds * 2).clamp(10, 60);
    _retryTimer = Timer(Duration(seconds: seconds), () {
      _retryTimer = null;
      if (!ref.read(isStartProvider)) return;
      unawaited(onConnect(ref));
    });
  }

  void _startHealthTimer(WidgetRef ref) {
    _cancelHealthTimer();
    _healthFailures = 0;
    _healthTimer = Timer.periodic(const Duration(seconds: 10), (_) async {
      if (_probing || !ref.read(isStartProvider)) return;
      _probing = true;
      try {
        final alive = await EldenVpnServer.instance.tunnelAlive();
        if (!ref.read(isStartProvider)) return;
        if (alive) {
          _healthFailures = 0;
          return;
        }
        _healthFailures++;
        commonPrint.log('EldenVPN tunnel probe failed #$_healthFailures');
        if (_healthFailures >= 2) {
          _healthFailures = 0;
          unawaited(_recoverTunnel(ref));
        }
      } finally {
        _probing = false;
      }
    });
  }

  Future<void> _recoverTunnel(WidgetRef ref) async {
    if (_handlingTunnelDown) return;
    _handlingTunnelDown = true;
    try {
      commonPrint.log('EldenVPN tunnel down, refreshing UUID/profile');
      await EldenVpnSync.instance.ensureFreshProfile(
        forceApply: true,
        queue: true,
      );
    } finally {
      _handlingTunnelDown = false;
    }
  }

  void _handleSessionLost(WidgetRef ref) {
    _timer?.cancel();
    _timer = null;
    _cancelHealthTimer();
    _sessionId = null;
    if (!ref.read(isStartProvider)) return;
    unawaited(_recoverSession(ref));
  }

  Future<void> _recoverSession(WidgetRef ref) async {
    if (_recovering) return;
    _recovering = true;
    try {
      await EldenVpnSync.instance.ensureFreshProfile();
    } finally {
      _recovering = false;
    }
    if (!ref.read(isStartProvider)) return;
    _retrySeconds = 5;
    _scheduleRetry(ref);
  }

  Future<void> onConnect(WidgetRef ref) async {
    if (_starting) return;
    _starting = true;
    _cancelRetry();
    try {
      // Give the core a moment to publish groups/selections.
      await Future<void>.delayed(const Duration(milliseconds: 700));
      if (!ref.read(isStartProvider)) return;
      final server = EldenVpnServer.instance;
      await server.ensureCredentials();
      if (!await server.hasCredentials()) return;

      var selected = _resolveSelectedProxy(ref);
      for (var i = 0; selected == null && i < 5; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 400));
        selected = _resolveSelectedProxy(ref);
      }
      if (selected == null) {
        _scheduleRetry(ref);
        return;
      }
      final matches = RegExp(r'\((\d+)\)').allMatches(selected);
      if (matches.isEmpty) {
        _scheduleRetry(ref);
        return;
      }
      final serverId = int.parse(matches.last.group(1)!);
      _captureProxySettings(ref);

      // Close any previous panel session first.
      final oldSession = _sessionId;
      if (oldSession != null) {
        _timer?.cancel();
        _timer = null;
        _sessionId = null;
        await _apiWithFallback('/api/disconnect', 'POST', {
          'device_id': server.deviceIdValue,
          'session_id': oldSession,
        });
      }

      final result = await _apiWithFallback('/api/connect', 'POST', {
        'server_id': serverId,
        'device_id': server.deviceIdValue,
        'platform': 'android',
        'device_name': server.deviceNameValue,
        'app_version': '4.0.1',
      });
      if (result == null) {
        commonPrint.log('EldenVPN connect failed: network error');
        _scheduleRetry(ref);
        return;
      }
      if (result['status'] != 200) {
        commonPrint.log(
          'EldenVPN connect failed: status=${result['status']} data=${result['data']}',
        );
        _scheduleRetry(ref);
        return;
      }
      final data = result['data'];
      if (data is! Map) {
        _scheduleRetry(ref);
        return;
      }
      final sessionId = data['session_id'];
      if (sessionId is int && sessionId > 0) {
        _sessionId = sessionId;
      }
      final hb = data['heartbeat_seconds'];
      _heartbeatSeconds = ((hb is num ? hb.toInt() : 60)).clamp(20, 180);
      final cfg = data['config'];
      if (cfg is String) {
        final uuid = _uuidFromConfig(cfg);
        if (uuid != null) {
          server.applyLiveUuid(uuid);
          unawaited(
            EldenVpnSync.instance.ensureFreshProfile(
              refreshUuid: false,
              forceApply: false,
              queue: true,
            ),
          );
        }
      }
      _connectedProxy = selected;
      _lastUp = 0;
      _lastDown = 0;
      _retrySeconds = 10;
      _cancelRetry();
      commonPrint.log(
        'EldenVPN connected: server=$serverId session=$_sessionId heartbeat=${_heartbeatSeconds}s',
      );
      _startTimer(ref);
      _startHealthTimer(ref);
      // Mark this device online right away instead of waiting a full interval.
      unawaited(_sendHeartbeat(ref));
    } catch (_) {
    } finally {
      _starting = false;
    }
  }

  void _startTimer(WidgetRef ref) {
    _timer?.cancel();
    _timer = Timer.periodic(
      Duration(seconds: _heartbeatSeconds),
      (_) => unawaited(_sendHeartbeat(ref)),
    );
  }

  Future<void> onDisconnect(WidgetRef ref) async {
    _timer?.cancel();
    _timer = null;
    _cancelRetry();
    _cancelHealthTimer();
    _retrySeconds = 10;
    _connectedProxy = null;
    final sessionId = _sessionId;
    _sessionId = null;
    if (sessionId == null) return;
    try {
      final server = EldenVpnServer.instance;
      await server.ensureCredentials();
      await _sendHeartbeatFor(ref, sessionId, finalBeat: true);
      await _apiWithFallback('/api/disconnect', 'POST', {
        'device_id': server.deviceIdValue,
        'session_id': sessionId,
      });
      commonPrint.log('EldenVPN disconnected: session=$sessionId');
    } catch (_) {}
  }

  Future<void> _sendHeartbeat(WidgetRef ref) async {
    final sessionId = _sessionId;
    if (sessionId == null) return;
    await _sendHeartbeatFor(ref, sessionId, finalBeat: false);
  }

  Future<void> _sendHeartbeatFor(
    WidgetRef ref,
    int sessionId, {
    required bool finalBeat,
  }) async {
    final server = EldenVpnServer.instance;
    await server.ensureCredentials();
    var up = _lastUp;
    var down = _lastDown;
    try {
      final traffic = ref.read(totalTrafficProvider);
      up = traffic.up;
      down = traffic.down;
    } catch (_) {}
    if (up < _lastUp) _lastUp = 0;
    if (down < _lastDown) _lastDown = 0;
    final dUp = (up - _lastUp).clamp(0, 1 << 60);
    final dDown = (down - _lastDown).clamp(0, 1 << 60);
    _lastUp = up;
    _lastDown = down;
    final result = await _apiWithFallback('/api/heartbeat', 'POST', {
      'device_id': server.deviceIdValue,
      'bytes_up': dUp,
      'bytes_down': dDown,
      'session_id': sessionId,
      'total_up': up,
      'total_down': down,
    });
    if (result == null) {
      if (!finalBeat) {
        commonPrint.log('EldenVPN heartbeat failed: network error');
      }
      return;
    }
    if (result['status'] != 200) {
      if (!finalBeat && result['status'] == 401) {
        _handleSessionLost(ref);
        return;
      }
      if (!finalBeat) {
        commonPrint.log(
          'EldenVPN heartbeat failed: status=${result['status']}',
        );
      }
      return;
    }
    final data = result['data'];
    if (data is! Map) return;
    if (!finalBeat && data['valid'] == false) {
      commonPrint.log('EldenVPN session invalid: ${data['reason']}');
      _handleSessionLost(ref);
      return;
    }
    final nextSession = data['session_id'];
    if (nextSession is int && nextSession > 0) {
      _sessionId = nextSession;
    }
    final nextHb = data['heartbeat_seconds'];
    if (!finalBeat && nextHb is num) {
      final seconds = nextHb.toInt().clamp(20, 180);
      if (seconds != _heartbeatSeconds) {
        _heartbeatSeconds = seconds;
        _startTimer(ref);
      }
    }
  }
}
