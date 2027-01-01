import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:fl_clash/common/eldenvpn_config.dart';
import 'package:fl_clash/plugins/app.dart' show readDeviceNames;
import 'package:shared_preferences/shared_preferences.dart';

/// Local HTTP server embedded in FlClash.
///
/// Serves a fresh Clash profile at http://127.0.0.1:18080/flclash.yaml.
/// Credentials are entered in the app (Profiles -> EldenVPN Login) and stored
/// in SharedPreferences. Every request logs in to the EldenVPN panel, fetches
/// the current VLESS UUID from /api/server-config and injects it into the
/// cached profile template, so rotations of the panel UUID are handled inside
/// FlClash.
class EldenVpnServer {
  EldenVpnServer._();

  static final EldenVpnServer instance = EldenVpnServer._();

  static const List<String> _bases = [
    'https://app2.skytunnel.ir',
    'https://app.eldenvpn.net',
    'https://app3.eldenvpn.xyz',
  ];

  static const String _gistUrl =
      'https://gist.githubusercontent.com/russellzparadox/70d4dc01c07dac9a364019e8a624cf66/raw/flclash.yaml';

  static const String _prefUser = 'eldenvpn_user';
  static const String _prefPass = 'eldenvpn_pass';
  static const String _prefDevice = 'eldenvpn_device_id';
  static const String _prefDeviceName = 'eldenvpn_device_name';
  static const String _prefLiveUuid = 'eldenvpn_live_uuid';

  HttpClient? _client;
  HttpClient? _proxyClient;
  HttpClient? _healthClient;
  HttpServer? _server;
  Timer? _templateTimer;
  String? _token;
  int _baseIndex = 0;
  String _template = '';
  String? _lastUuid;
  String? _lastYaml;
  int? _port;
  String _username = '';
  String _password = '';
  String _deviceId = '';
  String _deviceName = '';
  bool _credsLoaded = false;
  DateTime _lastUuidFetch = DateTime.fromMillisecondsSinceEpoch(0);
  bool _refreshingTemplate = false;
  int? _proxyPort;
  String _proxyCredential = '';
  Future<String?>? _liveUuidInFlight;
  DateTime _lastLiveAttempt = DateTime.fromMillisecondsSinceEpoch(0);
  bool _liveUuidKnown = false;

  int? get port => _port;
  String get profileUrl => 'http://127.0.0.1:${_port ?? 18080}/flclash.yaml';
  String get hostCredential => _proxyCredential;

  void setProxyConfig(int? port, String credential) {
    _proxyPort = port;
    _proxyCredential = credential;
  }
  String get statusUrl => 'http://127.0.0.1:${_port ?? 18080}/health';
  bool get hasToken => _token != null;
  String? get lastUuid => _lastUuid;
  bool get liveUuidKnown => _liveUuidKnown;

  /// Creates the direct [HttpClient] before FlClash installs its core proxy
  /// [HttpOverrides], and loads the embedded profile template.
  Future<void> init() async {
    _client = HttpClient()..connectionTimeout = const Duration(seconds: 4);
    _proxyClient = HttpClient()..connectionTimeout = const Duration(seconds: 4);
    _healthClient = HttpClient()..connectionTimeout = const Duration(seconds: 4);
    try {
      _template = utf8.decode(base64Decode(eldenVpnTemplateB64));
      _lastUuid = _extractUuidFromYaml(_template) ?? eldenVpnSeedUuid;
      _lastYaml = _applyUuid(_template, _lastUuid!);
    } catch (_) {}
    await _loadCreds();
  }

  Future<void> _loadCreds() async {
    if (_credsLoaded) return;
    try {
      final prefs = await SharedPreferences.getInstance();
      _username = prefs.getString(_prefUser) ?? '';
      _password = prefs.getString(_prefPass) ?? '';
      _deviceId = prefs.getString(_prefDevice) ?? '';
      if (_deviceId.isEmpty) {
        _deviceId = _newDeviceId();
        await prefs.setString(_prefDevice, _deviceId);
      }
      final cachedUuid = prefs.getString(_prefLiveUuid) ?? '';
      if (cachedUuid.isNotEmpty) {
        _liveUuidKnown = true;
        if (cachedUuid != _lastUuid) {
          _lastUuid = cachedUuid;
          if (_template.isNotEmpty) {
            _lastYaml = _applyUuid(_template, cachedUuid);
          }
        }
      }
      _deviceName = prefs.getString(_prefDeviceName) ?? '';
      if (_deviceName.isEmpty) {
        try {
          final names = await readDeviceNames();
          _deviceName = names.firstWhere(
            (name) => name.trim().isNotEmpty,
            orElse: () => 'Android',
          );
        } catch (_) {
          _deviceName = 'Android';
        }
        await prefs.setString(_prefDeviceName, _deviceName);
      }
    } catch (_) {}
    _credsLoaded = true;
  }

  Future<void> _saveLiveUuid(String uuid) async {
    if (uuid.isEmpty) return;
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(_prefLiveUuid, uuid);
    } catch (_) {}
  }

  String _newDeviceId() {
    final rng = Random.secure();
    final bytes = List<int>.generate(16, (_) => rng.nextInt(256));
    bytes[6] = (bytes[6] & 0x0f) | 0x40;
    bytes[8] = (bytes[8] & 0x3f) | 0x80;
    String hex(int b) => b.toRadixString(16).padLeft(2, '0');
    final h = bytes.map(hex).join();
    return '${h.substring(0, 8)}-${h.substring(8, 12)}-${h.substring(12, 16)}-${h.substring(16, 20)}-${h.substring(20)}';
  }

  Future<bool> hasCredentials() async {
    await _loadCreds();
    return _username.isNotEmpty && _password.isNotEmpty;
  }

  Future<String> savedUsername() async {
    await _loadCreds();
    return _username;
  }

  /// Validates a username/password against the panel, stores it in
  /// SharedPreferences and tries to fetch the current UUID.
  Future<Map<String, dynamic>> loginAndSave(String username, String password) async {
    _username = username.trim();
    _password = password;
    _token = null;
    _baseIndex = 0;
    if (_deviceId.isEmpty) _deviceId = _newDeviceId();
    if (_client == null) {
      _client = HttpClient()..connectionTimeout = const Duration(seconds: 4);
    }
    _proxyClient ??= HttpClient()
      ..connectionTimeout = const Duration(seconds: 4);
    final ok = await _login();
    if (!ok) {
      return {
        'ok': false,
        'error': 'Login failed. Check the username and password.',
      };
    }
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(_prefUser, _username);
      await prefs.setString(_prefPass, _password);
      await prefs.setString(_prefDevice, _deviceId);
    } catch (_) {}
    _credsLoaded = true;
    String? uuid;
    try {
      uuid = await _fetchLiveUuid();
    } catch (_) {}
    if (uuid != null && uuid.isNotEmpty) {
      _liveUuidKnown = true;
      _lastUuid = uuid;
      _lastUuidFetch = DateTime.now();
      _lastYaml = _applyUuid(_template, uuid);
      unawaited(_saveLiveUuid(uuid));
      return {'ok': true, 'uuid': uuid};
    }
    return {
      'ok': true,
      'uuid': _lastUuid,
      'warning': 'Logged in, but the server config endpoint did not return a config yet. '
          'The app will retry automatically when FlClash updates the profile.',
    };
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
          'hasLiveUuid': _liveUuidKnown,
          'hasToken': _token != null,
          'hasCredentials': _username.isNotEmpty && _password.isNotEmpty,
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
    await _loadCreds();
    var uuid = _lastUuid;
    final now = DateTime.now();
    if (_username.isNotEmpty &&
        _password.isNotEmpty &&
        now.difference(_lastLiveAttempt).inMilliseconds >= 2000) {
      _lastLiveAttempt = now;
      try {
        final live = await _fetchLiveUuidShared();
        if (live != null && live.isNotEmpty) {
          uuid = live;
          _liveUuidKnown = true;
          _lastUuid = live;
          _lastUuidFetch = DateTime.now();
          unawaited(_saveLiveUuid(live));
        }
      } catch (_) {}
    }
    if (!_liveUuidKnown) return null;
    if (_template.isEmpty) return _lastYaml;
    if (uuid != null && uuid.isNotEmpty) {
      final yaml = _applyUuid(_template, uuid);
      _lastYaml = yaml;
      return yaml;
    }
    return _lastYaml;
  }

  /// Forces a fresh /api/server-config lookup and injects the live UUID into
  /// the cached profile template. Returns the live UUID, or the cached one if
  /// the panel could not be reached.
  Future<String?> refreshLiveUuid() async {
    await _loadCreds();
    if (_username.isEmpty || _password.isEmpty) return null;
    _lastLiveAttempt = DateTime.now();
    try {
      final live = await _fetchLiveUuidShared();
      if (live != null && live.isNotEmpty) {
        _liveUuidKnown = true;
        _lastUuid = live;
        _lastUuidFetch = DateTime.now();
        if (_template.isNotEmpty) {
          _lastYaml = _applyUuid(_template, live);
        }
        unawaited(_saveLiveUuid(live));
        return live;
      }
    } catch (_) {}
    return _liveUuidKnown ? _lastUuid : null;
  }

  Future<String?> _fetchLiveUuidShared() {
    final running = _liveUuidInFlight;
    if (running != null) return running;
    final future = _fetchLiveUuid().whenComplete(() {
      _liveUuidInFlight = null;
    });
    _liveUuidInFlight = future;
    return future;
  }

  Future<Map<String, dynamic>?> _apiPreferProxy(
    String path,
    String method,
    Map<String, dynamic>? body,
  ) async {
    if (_proxyPort != null && _proxyPort! > 0) {
      final proxied = await _api(
        path,
        method,
        body,
        proxyPort: _proxyPort,
        proxyCredential: _proxyCredential,
      );
      if (proxied != null) return proxied;
    }
    return _api(path, method, body);
  }

  Future<String?> _fetchLiveUuid() async {
    final result = await _apiPreferProxy(
      '/api/server-config',
      'POST',
      {'server_id': eldenVpnFirstServerId, 'device_id': _deviceId},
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

  HttpClient _clientFor({int? proxyPort, String? proxyCredential}) {
    if (proxyPort == null) {
      final client = _client!;
      client.findProxy = (uri) => 'DIRECT';
      return client;
    }
    final client = _proxyClient ??= HttpClient()
      ..connectionTimeout = const Duration(seconds: 4);
    final auth = (proxyCredential != null && proxyCredential.isNotEmpty)
        ? '$proxyCredential@'
        : '';
    client.findProxy = (uri) => 'PROXY ${auth}127.0.0.1:$proxyPort';
    return client;
  }

  Future<Map<String, dynamic>?> _api(
    String path,
    String method,
    Map<String, dynamic>? body, {
    bool retryAuth = true,
    int? proxyPort,
    String? proxyCredential,
  }) async {
    if (_client == null) return null;
    final client = _clientFor(
      proxyPort: proxyPort,
      proxyCredential: proxyCredential,
    );
    if (_username.isEmpty || _password.isEmpty) return null;
    if (_token == null) {
      final ok = await _login(
        proxyPort: proxyPort,
        proxyCredential: proxyCredential,
      );
      if (!ok) return null;
    }
    for (var attempt = 0; attempt < 4; attempt++) {
      final base = _bases[_baseIndex % _bases.length];
      try {
        final request = await client
            .openUrl(method, Uri.parse('$base$path'))
            .timeout(const Duration(seconds: 4));
        request.headers.set('Content-Type', 'application/json');
        request.headers.set('Accept', 'application/json');
        request.headers.set('User-Agent', 'FlClash-EldenVPN/1.0');
        if (_token != null) {
          request.headers.set('Authorization', 'Bearer $_token');
        }
        if (body != null) {
          request.write(jsonEncode(body));
        }
        final response = await request.close().timeout(const Duration(seconds: 6));
        final text = await utf8.decoder
            .bind(response)
            .join()
            .timeout(const Duration(seconds: 6));
        Map<String, dynamic>? data;
        try {
          final decoded = jsonDecode(text);
          if (decoded is Map<String, dynamic>) data = decoded;
        } catch (_) {}
        if (response.statusCode == 401) {
          _token = null;
          if (retryAuth) {
            final ok = await _login(
              proxyPort: proxyPort,
              proxyCredential: proxyCredential,
            );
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
        if (response.statusCode == 503 && text.contains('subscription_unavailable')) {
          return {'status': 503, 'data': data};
        }
        if (response.statusCode == 503 && text.contains('server_busy')) {
          await Future<void>.delayed(const Duration(milliseconds: 400));
          _baseIndex++;
          continue;
        }
        if (response.statusCode >= 502 && response.statusCode <= 504) {
          _baseIndex++;
          continue;
        }
        return {'status': response.statusCode, 'data': data};
      } catch (error) {
        if (proxyPort != null && error is SocketException) {
          return null;
        }
        _baseIndex++;
        await Future<void>.delayed(const Duration(milliseconds: 200));
      }
    }
    return null;
  }

  Future<bool> _login({int? proxyPort, String? proxyCredential}) async {
    if (_client == null) return false;
    final client = _clientFor(
      proxyPort: proxyPort,
      proxyCredential: proxyCredential,
    );
    if (_username.isEmpty || _password.isEmpty) return false;
    for (var i = 0; i < _bases.length; i++) {
      final base = _bases[(_baseIndex + i) % _bases.length];
      try {
        final request = await client
            .postUrl(Uri.parse('$base/api/auth/login'))
            .timeout(const Duration(seconds: 4));
        request.headers.set('Content-Type', 'application/json');
        request.headers.set('Accept', 'application/json');
        request.headers.set('User-Agent', 'FlClash-EldenVPN/1.0');
        request.write(jsonEncode({
          'username': _username,
          'password': _password,
          'device_id': _deviceId,
          'device_name': _deviceName.isEmpty ? 'Android' : _deviceName,
        }));
        final response = await request.close().timeout(const Duration(seconds: 6));
        final text = await utf8.decoder
            .bind(response)
            .join()
            .timeout(const Duration(seconds: 6));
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

  String get deviceIdValue => _deviceId;

  String get deviceNameValue => _deviceName.isEmpty ? 'Android' : _deviceName;

  Future<void> ensureCredentials() => _loadCreds();

  Future<Map<String, dynamic>?> rawApi(
    String path,
    String method,
    Map<String, dynamic>? body, {
    int? proxyPort,
    String? proxyCredential,
  }) => _api(
    path,
    method,
    body,
    proxyPort: proxyPort,
    proxyCredential: proxyCredential,
  );

  /// Mirrors the official app's tunnelAlive probe: an HTTP request through
  /// the core mixed port to a 204 endpoint, with an HTTPS fallback.
  Future<bool> tunnelAlive() async {
    final port = _proxyPort;
    final client = _healthClient;
    if (port == null || port <= 0 || client == null) return false;
    final auth = _proxyCredential.isNotEmpty ? '$_proxyCredential@' : '';
    client.findProxy = (uri) => 'PROXY ${auth}127.0.0.1:$port';
    Future<bool> probe(String url) async {
      try {
        final request = await client
            .getUrl(Uri.parse(url))
            .timeout(const Duration(seconds: 5));
        request.headers.set('Connection', 'close');
        final response = await request.close().timeout(
          const Duration(seconds: 5),
        );
        await response.drain<void>();
        return response.statusCode == 204 || response.statusCode == 200;
      } catch (_) {
        return false;
      }
    }

    if (await probe('http://www.gstatic.com/generate_204')) return true;
    return probe('https://cp.cloudflare.com/generate_204');
  }

  Future<Map<String, dynamic>?> _apiWithOptionalProxy(
    String path,
    String method,
    Map<String, dynamic>? body, {
    int? proxyPort,
    String? proxyCredential,
  }) async {
    if (proxyPort != null && proxyPort > 0) {
      final proxied = await _api(
        path,
        method,
        body,
        proxyPort: proxyPort,
        proxyCredential: proxyCredential,
      );
      if (proxied != null) return proxied;
    }
    return _api(path, method, body);
  }

  /// Reads the account panel summary: online devices count and limit, plus
  /// the bound device list when available.
  Future<Map<String, dynamic>?> fetchAccount({
    int? proxyPort,
    String? proxyCredential,
  }) async {
    await _loadCreds();
    if (_username.isEmpty || _password.isEmpty) return null;
    final result = await _apiWithOptionalProxy(
      '/api/me',
      'GET',
      null,
      proxyPort: proxyPort,
      proxyCredential: proxyCredential,
    );
    if (result == null || result['status'] != 200) return null;
    final raw = result['data'];
    if (raw is! Map) return null;
    final data = Map<String, dynamic>.from(raw);
    final devices = await _apiWithOptionalProxy(
      '/api/me/devices?cursor=0',
      'GET',
      null,
      proxyPort: proxyPort,
      proxyCredential: proxyCredential,
    );
    if (devices != null && devices['status'] == 200) {
      final deviceData = devices['data'];
      if (deviceData is Map && deviceData['devices'] is List) {
        data['device_list'] = deviceData['devices'];
      }
    }
    return data;
  }

  Future<bool> revokeDevice(int id, {int? proxyPort, String? proxyCredential}) async {
    await _loadCreds();
    if (_username.isEmpty || _password.isEmpty) return false;
    final result = await _apiWithOptionalProxy(
      '/api/me/devices/$id/revoke',
      'POST',
      null,
      proxyPort: proxyPort,
      proxyCredential: proxyCredential,
    );
    if (result == null) return false;
    final status = result['status'];
    return status == 200 || status == 204;
  }

  void applyLiveUuid(String uuid) {
    if (uuid.isEmpty) return;
    final now = DateTime.now();
    _liveUuidKnown = true;
    _lastUuid = uuid;
    _lastUuidFetch = now;
    _lastLiveAttempt = now;
    if (_template.isNotEmpty) {
      _lastYaml = _applyUuid(_template, uuid);
    }
    unawaited(_saveLiveUuid(uuid));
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
