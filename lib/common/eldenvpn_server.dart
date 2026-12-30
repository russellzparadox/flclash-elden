import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:fl_clash/common/eldenvpn_config.dart';

/// Local HTTP server embedded in FlClash.
///
/// Serves a fresh Clash profile at http://127.0.0.1:18080/flclash.yaml.
/// Every request logs in to the EldenVPN panel (if needed), fetches the current
/// VLESS UUID from /api/server-config and injects it into the cached profile
/// template, so rotations of the panel UUID are handled inside FlClash.
class EldenVpnServer {
  EldenVpnServer._();

  static final EldenVpnServer instance = EldenVpnServer._();

  static const List<String> _bases = [
    'https://app.eldenvpn.net',
    'https://app2.skytunnel.ir',
    'https://app3.eldenvpn.xyz',
  ];

  static const String _gistUrl =
      'https://gist.githubusercontent.com/russellzparadox/70d4dc01c07dac9a364019e8a624cf66/raw/flclash.yaml';

  HttpClient? _client;
  HttpServer? _server;
  Timer? _templateTimer;
  String? _token;
  int _baseIndex = 0;
  String _template = '';
  String? _lastUuid;
  String? _lastYaml;
  int? _port;
  DateTime _lastUuidFetch = DateTime.fromMillisecondsSinceEpoch(0);
  bool _refreshingTemplate = false;

  int? get port => _port;

  /// Creates the direct [HttpClient] before FlClash installs its core proxy
  /// [HttpOverrides], and loads the embedded profile template.
  Future<void> init() async {
    _client = HttpClient()..connectionTimeout = const Duration(seconds: 12);
    try {
      _template = utf8.decode(base64Decode(eldenVpnTemplateB64));
      _lastUuid = _extractUuidFromYaml(_template) ?? eldenVpnSeedUuid;
      _lastYaml = _applyUuid(_template, _lastUuid!);
    } catch (_) {}
  }

  Future<void> start() async {
    if (_server != null) return;
    for (var p = 18080; p < 18095; p++) {
      try {
        final server = await HttpServer.bind(InternetAddress.loopbackIPv4, p);
        _server = server;
        _port = p;
        server.listen((request) {
          unawaited(_handle(request));
        });
        break;
      } catch (_) {}
    }
    unawaited(_refreshTemplateOnce());
    _templateTimer?.cancel();
    _templateTimer = Timer.periodic(const Duration(minutes: 10), (_) {
      unawaited(_refreshTemplateOnce());
    });
  }

  Future<void> _handle(HttpRequest request) async {
    try {
      final path = request.uri.path;
      if (path == '/flclash.yaml' || path == '/flclash.yml' || path == '/') {
        final yaml = await _getYaml();
        final response = request.response;
        if (yaml == null || yaml.isEmpty) {
          response.statusCode = 503;
          response.headers.contentType = ContentType.text;
          response.write('EldenVPN profile not ready\n');
        } else {
          response.statusCode = 200;
          response.headers.contentType = ContentType('text', 'yaml', charset: 'utf-8');
          response.headers.set('Cache-Control', 'no-store');
          response.write(yaml);
        }
        await response.close();
        return;
      }
      if (path == '/health') {
        final response = request.response;
        response.statusCode = 200;
        response.headers.contentType = ContentType.json;
        response.write(jsonEncode({
          'ok': _template.isNotEmpty,
          'port': _port,
          'hasTemplate': _template.isNotEmpty,
          'hasLiveUuid': _lastUuid != null,
          'hasToken': _token != null,
        }));
        await response.close();
        return;
      }
      request.response.statusCode = 404;
      request.response.write('not found\n');
      await request.response.close();
    } catch (_) {
      try {
        await request.response.close();
      } catch (_) {}
    }
  }

  Future<String?> _getYaml() async {
    var uuid = _lastUuid;
    final now = DateTime.now();
    if (now.difference(_lastUuidFetch).inSeconds >= 5) {
      try {
        final live = await _fetchLiveUuid();
        if (live != null && live.isNotEmpty) {
          uuid = live;
          _lastUuid = live;
          _lastUuidFetch = now;
        }
      } catch (_) {}
    }
    if (_template.isEmpty) return _lastYaml;
    if (uuid != null && uuid.isNotEmpty) {
      final yaml = _applyUuid(_template, uuid);
      _lastYaml = yaml;
      return yaml;
    }
    return _lastYaml;
  }

  Future<String?> _fetchLiveUuid() async {
    final result = await _api(
      '/api/server-config',
      'POST',
      {'server_id': eldenVpnFirstServerId, 'device_id': eldenVpnDeviceId},
    );
    if (result == null) return null;
    final status = result['status'];
    final data = result['data'];
    if (status != 200 || data is! Map || data['config'] is! String) return null;
    try {
      final cfg = jsonDecode(data['config'] as String);
      if (cfg is Map && cfg['outbounds'] is List) {
        for (final outbound in cfg['outbounds'] as List) {
          if (outbound is Map && outbound['protocol'] == 'vless') {
            final vnext = outbound['settings']?['vnext'];
            if (vnext is List && vnext.isNotEmpty) {
              final users = vnext.first['users'];
              if (users is List && users.isNotEmpty && users.first['id'] is String) {
                return users.first['id'] as String;
              }
            }
          }
        }
      }
    } catch (_) {}
    return null;
  }

  Future<Map<String, dynamic>?> _api(
    String path,
    String method,
    Map<String, dynamic>? body, {
    bool retryAuth = true,
  }) async {
    final client = _client;
    if (client == null) return null;
    if (_token == null) {
      final ok = await _login();
      if (!ok) return null;
    }
    for (var attempt = 0; attempt < 4; attempt++) {
      final base = _bases[_baseIndex % _bases.length];
      try {
        final request = await client
            .openUrl(method, Uri.parse('$base$path'))
            .timeout(const Duration(seconds: 12));
        request.headers.set('Content-Type', 'application/json');
        request.headers.set('Accept', 'application/json');
        request.headers.set('User-Agent', 'FlClash-EldenVPN/1.0');
        if (_token != null) {
          request.headers.set('Authorization', 'Bearer $_token');
        }
        if (body != null) {
          request.write(jsonEncode(body));
        }
        final response = await request.close().timeout(const Duration(seconds: 15));
        final text = await utf8.decoder
            .bind(response)
            .join()
            .timeout(const Duration(seconds: 15));
        Map<String, dynamic>? data;
        try {
          final decoded = jsonDecode(text);
          if (decoded is Map<String, dynamic>) data = decoded;
        } catch (_) {}
        if (response.statusCode == 401) {
          _token = null;
          if (retryAuth) {
            final ok = await _login();
            if (ok) {
              retryAuth = false;
              continue;
            }
          }
          return {'status': 401, 'data': data};
        }
        if (response.statusCode == 429) {
          await Future<void>.delayed(const Duration(seconds: 3));
          continue;
        }
        if (response.statusCode >= 502 && response.statusCode <= 504) {
          _baseIndex++;
          continue;
        }
        return {'status': response.statusCode, 'data': data};
      } catch (_) {
        _baseIndex++;
        await Future<void>.delayed(const Duration(milliseconds: 300));
      }
    }
    return null;
  }

  Future<bool> _login() async {
    final client = _client;
    if (client == null) return false;
    for (var i = 0; i < _bases.length; i++) {
      final base = _bases[(_baseIndex + i) % _bases.length];
      try {
        final request = await client
            .postUrl(Uri.parse('$base/api/auth/login'))
            .timeout(const Duration(seconds: 12));
        request.headers.set('Content-Type', 'application/json');
        request.headers.set('Accept', 'application/json');
        request.headers.set('User-Agent', 'FlClash-EldenVPN/1.0');
        request.write(jsonEncode({
          'username': eldenVpnUsername,
          'password': eldenVpnPassword,
          'device_id': eldenVpnDeviceId,
          'device_name': 'FlClash EldenVPN',
        }));
        final response = await request.close().timeout(const Duration(seconds: 15));
        final text = await utf8.decoder
            .bind(response)
            .join()
            .timeout(const Duration(seconds: 15));
        if (response.statusCode == 200) {
          final data = jsonDecode(text);
          if (data is Map && data['access_token'] is String) {
            _token = data['access_token'] as String;
            _baseIndex = (_baseIndex + i) % _bases.length;
            return true;
          }
        }
      } catch (_) {}
    }
    return false;
  }

  /// Pulls the latest generated FlClash profile from the updater gist in the
  /// background. Falls back to the embedded template when unreachable.
  Future<void> _refreshTemplateOnce() async {
    if (_refreshingTemplate) return;
    _refreshingTemplate = true;
    final client = _client;
    try {
      if (client == null) return;
      final url = '$_gistUrl?cb=${DateTime.now().millisecondsSinceEpoch}';
      final request = await client
          .getUrl(Uri.parse(url))
          .timeout(const Duration(seconds: 12));
      request.headers.set('User-Agent', 'FlClash-EldenVPN/1.0');
      final response = await request.close().timeout(const Duration(seconds: 20));
      if (response.statusCode == 200) {
        final yaml = await utf8.decoder
            .bind(response)
            .join()
            .timeout(const Duration(seconds: 20));
        if (yaml.contains('proxies:') &&
            yaml.contains('proxy-groups:') &&
            yaml.contains('rules:')) {
          _template = yaml;
        }
      }
    } catch (_) {
    } finally {
      _refreshingTemplate = false;
    }
  }

  String? _extractUuidFromYaml(String yaml) {
    final match = RegExp(r'uuid:\s*"([^"]+)"').firstMatch(yaml);
    return match?.group(1);
  }

  String _applyUuid(String yaml, String uuid) {
    return yaml.replaceAllMapped(
      RegExp(r'(uuid:\s*")[^"]*(")'),
      (m) => '${m[1]}$uuid${m[2]}',
    );
  }
}
