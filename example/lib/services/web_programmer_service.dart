import 'dart:async';
import 'dart:convert';
import 'dart:developer' as developer;
import 'dart:io';
import 'dart:math';
import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart';
import 'package:shelf/shelf.dart';
import 'package:shelf/shelf_io.dart' as shelf_io;
import 'package:shared_preferences/shared_preferences.dart';
import 'database_service.dart';
import 'scanning_service.dart';

class WebProgrammerService with WidgetsBindingObserver {
  // Singleton pattern
  static WebProgrammerService? _instance;

  HttpServer? _server;
  bool _isRunning = false;
  static const int _port = 8080;
  final DatabaseService _dbService = DatabaseService();
  ScanningService? _scanningService;

  // ---- Security ----
  // The server is reachable from any device on the same network, so:
  //  - a random 6-digit PIN (new each time it is turned on) must be entered once
  //    per browser; it is shown only on the phone;
  //  - the browser then gets a random session cookie (HttpOnly, SameSite=Strict);
  //  - requests must name the phone by IP address or localhost (blocks DNS
  //    rebinding) and, if they say where they came from, come from this server's
  //    own pages (blocks other websites sending changes);
  //  - request bodies are size-limited;
  //  - the server turns itself off after 10 minutes with no use, when the app
  //    goes to the background, and after too many wrong PINs.
  // It is never started automatically; a fresh app start always has it off.
  static const Duration idleTimeout = Duration(minutes: 10);
  static const int _maxJsonBody = 1024 * 1024; // 1 MB
  static const int _maxCsvBody = 4 * 1024 * 1024; // 4 MB
  static const int _pinFailuresBeforeLockout = 5;
  static const Duration _pinLockout = Duration(seconds: 60);
  static const int _pinFailuresBeforeShutdown = 20;
  static const String _cookieName = 'p25session';
  static const String _bodyTooLarge = 'Request body too large';
  static final RegExp _allowedHost =
      RegExp(r'^(\d{1,3}(\.\d{1,3}){3}|localhost|\[::1\])(:\d+)?$');

  final Random _random = Random.secure();
  String? _pin;
  String? _sessionToken;
  Timer? _idleTimer;
  DateTime? _stopsAt;
  int _pinFailures = 0;
  DateTime? _lockedUntil;
  String? _lastStopReason;

  /// Bumped whenever the server state changes (started, stopped, used), so the
  /// screen can redraw.
  final ValueNotifier<int> changes = ValueNotifier<int>(0);

  WebProgrammerService._internal();

  factory WebProgrammerService({ScanningService? scanningService}) {
    _instance ??= WebProgrammerService._internal();
    // Update scanning service reference if provided
    if (scanningService != null) {
      _instance!._scanningService = scanningService;
    }
    return _instance!;
  }

  bool get isRunning => _isRunning;
  int get port => _port;

  /// PIN to enter in the browser (only while running).
  String? get pin => _pin;

  /// When the server will turn itself off if nobody uses it.
  DateTime? get stopsAt => _stopsAt;

  /// Why the server last turned itself off (null if you turned it off).
  String? get lastStopReason => _lastStopReason;

  Future<void> startServer() async {
    if (_isRunning) {
      return;
    }

    try {
      final handler = const Pipeline()
          .addMiddleware(logRequests())
          .addMiddleware(_securityMiddleware)
          .addHandler(_handleRequest);

      _pin = (_random.nextInt(900000) + 100000).toString();
      _sessionToken = _randomToken();
      _pinFailures = 0;
      _lockedUntil = null;
      _lastStopReason = null;

      _server = await shelf_io.serve(
        handler,
        InternetAddress.anyIPv4,
        _port,
      );

      _isRunning = true;
      WidgetsBinding.instance.addObserver(this);
      _touch();
      developer.log('Web Programmer server started on port $_port');
    } catch (e) {
      _pin = null;
      _sessionToken = null;
      developer.log('Failed to start Web Programmer server: $e');
      rethrow;
    }
  }

  Future<void> stopServer({String? reason}) async {
    if (!_isRunning || _server == null) {
      return;
    }

    _idleTimer?.cancel();
    _idleTimer = null;
    WidgetsBinding.instance.removeObserver(this);
    await _server?.close(force: true);
    _server = null;
    _isRunning = false;
    _pin = null;
    _sessionToken = null;
    _stopsAt = null;
    _lastStopReason = reason;
    changes.value++;
    developer.log('Web Programmer server stopped${reason != null ? ' ($reason)' : ''}');
  }

  /// Turn the server off when Pocket25 leaves the screen (another app, home
  /// screen, or the phone's screen turning off).
  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.paused && _isRunning) {
      stopServer(reason: 'Pocket25 went to the background');
    }
  }

  /// Restart the 10-minute idle clock.
  void _touch() {
    _idleTimer?.cancel();
    _stopsAt = DateTime.now().add(idleTimeout);
    _idleTimer = Timer(idleTimeout, () {
      stopServer(reason: 'no use for 10 minutes');
    });
    changes.value++;
  }

  String _randomToken() {
    final bytes = List<int>.generate(32, (_) => _random.nextInt(256));
    return bytes.map((b) => b.toRadixString(16).padLeft(2, '0')).join();
  }

  /// Compare without stopping at the first difference.
  bool _sameSecret(String? a, String? b) {
    if (a == null || b == null || a.length != b.length) return false;
    var diff = 0;
    for (var k = 0; k < a.length; k++) {
      diff |= a.codeUnitAt(k) ^ b.codeUnitAt(k);
    }
    return diff == 0;
  }

  String? _cookie(Request request, String name) {
    final header = request.headers['cookie'];
    if (header == null) return null;
    for (final part in header.split(';')) {
      final kv = part.trim();
      final eq = kv.indexOf('=');
      if (eq > 0 && kv.substring(0, eq) == name) {
        return kv.substring(eq + 1);
      }
    }
    return null;
  }

  static const Map<String, String> _securityHeaders = {
    'X-Frame-Options': 'DENY',
    'X-Content-Type-Options': 'nosniff',
    'Referrer-Policy': 'no-referrer',
    'Cache-Control': 'no-store',
  };

  Response _plain(int status, String message) => Response(
        status,
        body: jsonEncode({'error': message}),
        headers: {'Content-Type': 'application/json', ..._securityHeaders},
      );

  /// Limit a request body to [max] bytes (also when no Content-Length is sent).
  Stream<List<int>> _limitBody(Stream<List<int>> body, int max) async* {
    var total = 0;
    await for (final chunk in body) {
      total += chunk.length;
      if (total > max) {
        throw const FormatException(_bodyTooLarge);
      }
      yield chunk;
    }
  }

  Handler _securityMiddleware(Handler inner) {
    return (Request request) async {
      // 1. The browser must address the phone by IP or localhost. A web page
      //    using a DNS name that points at the phone (DNS rebinding) is refused.
      final host = request.headers['host'] ?? '';
      if (!_allowedHost.hasMatch(host)) {
        return _plain(403, 'Forbidden host');
      }

      // 2. Changes must come from this server's own pages.
      final method = request.method.toUpperCase();
      final changesData = method != 'GET' && method != 'HEAD';
      if (changesData) {
        final origin = request.headers['origin'];
        if (origin != null && origin != 'http://$host') {
          return _plain(403, 'Forbidden origin');
        }
      }

      // 3. Size limit for anything sent to the phone.
      final path = request.url.path;
      final max = path.endsWith('import/csv') ? _maxCsvBody : _maxJsonBody;
      final length = request.contentLength;
      if (length != null && length > max) {
        return _plain(413, 'Request too large');
      }
      if (changesData) {
        request = request.change(body: _limitBody(request.read(), max));
      }

      // 4. PIN login.
      if (path == 'login') {
        return _withHeaders(await _handleLogin(request));
      }
      if (!_sameSecret(_cookie(request, _cookieName), _sessionToken)) {
        if (method == 'GET' && !path.startsWith('api/')) {
          return Response.seeOther('/login', headers: _securityHeaders);
        }
        return _plain(401, 'Enter the PIN shown on the phone first');
      }

      _touch();
      return _withHeaders(await inner(request));
    };
  }

  Response _withHeaders(Response r) => r.change(headers: _securityHeaders);

  Future<Response> _handleLogin(Request request) async {
    if (request.method.toUpperCase() == 'GET') {
      return _loginPage(null);
    }
    if (request.method.toUpperCase() != 'POST') {
      return _plain(405, 'Method not allowed');
    }

    final now = DateTime.now();
    if (_lockedUntil != null && now.isBefore(_lockedUntil!)) {
      final wait = _lockedUntil!.difference(now).inSeconds + 1;
      return _loginPage('Too many wrong PINs. Wait $wait seconds and try again.');
    }

    String entered = '';
    try {
      final form = Uri.splitQueryString(await request.readAsString());
      entered = (form['pin'] ?? '').trim();
    } on FormatException catch (e) {
      if (e.message == _bodyTooLarge) return _plain(413, 'Request too large');
    } catch (_) {}

    if (_sameSecret(entered, _pin)) {
      _pinFailures = 0;
      _lockedUntil = null;
      _touch();
      return Response.seeOther('/', headers: {
        'Set-Cookie': '$_cookieName=$_sessionToken; Path=/; HttpOnly; SameSite=Strict',
      });
    }

    _pinFailures++;
    developer.log('Web Programmer: wrong PIN ($_pinFailures)');
    if (_pinFailures >= _pinFailuresBeforeShutdown) {
      // Answer first, then shut down.
      Timer(const Duration(milliseconds: 200),
          () => stopServer(reason: 'too many wrong PIN attempts'));
      return _loginPage('Too many wrong PINs. The web programmer has been turned off.');
    }
    if (_pinFailures % _pinFailuresBeforeLockout == 0) {
      _lockedUntil = now.add(_pinLockout);
      return _loginPage('Too many wrong PINs. Wait 60 seconds and try again.');
    }
    return _loginPage("Wrong PIN. Check the PIN on the phone's Web Programmer screen.");
  }

  Response _loginPage(String? error) {
    final message = error == null
        ? ''
        : '<p class="err">${const HtmlEscape().convert(error)}</p>';
    return Response.ok(
      '''<!DOCTYPE html>
<html lang="en">
<head>
<meta charset="UTF-8">
<meta name="viewport" content="width=device-width, initial-scale=1.0">
<title>Pocket25 Web Programmer - PIN</title>
<style>
body { font-family: -apple-system, BlinkMacSystemFont, 'Segoe UI', Roboto, sans-serif;
       background: #1a1a2e; color: #eee; display: flex; justify-content: center; padding-top: 15vh; }
.box { background: #16213e; padding: 30px; border-radius: 15px; width: 300px; text-align: center; }
input { font-size: 1.6em; width: 8em; text-align: center; letter-spacing: 0.2em; padding: 8px;
        border-radius: 8px; border: 1px solid #0f3460; background: #0f3460; color: #fff; }
button { margin-top: 16px; font-size: 1.1em; padding: 10px 24px; border: none; border-radius: 8px;
         background: #e94560; color: #fff; }
.err { color: #e57373; }
small { color: #999; }
</style>
</head>
<body>
<div class="box">
<h2>Pocket25 Web Programmer</h2>
<p>Enter the PIN shown on the phone's Web Programmer screen.</p>
$message
<form method="post" action="/login">
<input name="pin" inputmode="numeric" autocomplete="off" maxlength="6" autofocus required>
<br><button type="submit">Open</button>
</form>
<p><small>Turns off after 10 minutes with no use.</small></p>
</div>
</body>
</html>''',
      headers: {'Content-Type': 'text/html; charset=utf-8'},
    );
  }

  Future<Response> _handleRequest(Request request) async {
    final path = request.url.path;
    
    // Serve HTML pages
    if (request.method == 'GET' && path == '') {
      return Response.ok(
        _getIndexPage(),
        headers: {'Content-Type': 'text/html'},
      );
    }

    if (request.method == 'GET' && path == 'manage') {
      return Response.ok(
        _getManagePage(),
        headers: {'Content-Type': 'text/html'},
      );
    }

    if (request.method == 'GET' && path == 'create') {
      return Response.ok(
        _getCreatePage(),
        headers: {'Content-Type': 'text/html'},
      );
    }

    if (request.method == 'GET' && path == 'locked-sites') {
      return Response.ok(
        _getLockedSitesPage(),
        headers: {'Content-Type': 'text/html'},
      );
    }

    // Locked Sites API
    if (request.method == 'GET' && path == 'api/locked-sites') {
      return await _getLockedSitesHandler();
    }

    if (request.method == 'POST' && path == 'api/locked-sites/toggle') {
      return await _toggleSiteLockHandler(request);
    }

    // Systems API
    if (request.method == 'GET' && path == 'api/systems') {
      return await _getSystemsHandler();
    }

    if (request.method == 'GET' && path.startsWith('api/systems/') && 
        !path.contains('/sites') && !path.contains('/talkgroups')) {
      final systemId = int.tryParse(path.split('/').last);
      if (systemId != null) {
        return await _getSystemHandler(systemId);
      }
    }

    if (request.method == 'POST' && path == 'api/systems') {
      return await _addSystemHandler(request);
    }

    if (request.method == 'PUT' && path.startsWith('api/systems/') && 
        !path.contains('/sites') && !path.contains('/talkgroups')) {
      final systemId = int.tryParse(path.split('/').last);
      if (systemId != null) {
        return await _updateSystemHandler(request, systemId);
      }
    }

    if (request.method == 'DELETE' && path.startsWith('api/systems/') && 
        !path.contains('/sites') && !path.contains('/talkgroups')) {
      final systemId = int.tryParse(path.split('/').last);
      if (systemId != null) {
        return await _deleteSystemHandler(systemId);
      }
    }

    // Sites API
    if (request.method == 'GET' && path.startsWith('api/systems/') && 
        path.endsWith('/sites')) {
      final systemId = int.tryParse(path.split('/')[2]);
      if (systemId != null) {
        return await _getSitesHandler(systemId);
      }
    }

    if (request.method == 'POST' && path.startsWith('api/systems/') && 
        path.endsWith('/sites')) {
      final systemId = int.tryParse(path.split('/')[2]);
      if (systemId != null) {
        return await _addSiteHandler(request, systemId);
      }
    }

    if (request.method == 'PUT' && path.contains('/sites/')) {
      final parts = path.split('/');
      final siteId = int.tryParse(parts.last);
      if (siteId != null) {
        return await _updateSiteHandler(request, siteId);
      }
    }

    if (request.method == 'DELETE' && path.contains('/sites/')) {
      final parts = path.split('/');
      final siteId = int.tryParse(parts.last);
      if (siteId != null) {
        return await _deleteSiteHandler(siteId);
      }
    }

    // Talkgroups API
    if (request.method == 'GET' && path.startsWith('api/systems/') && 
        path.endsWith('/talkgroups')) {
      final systemId = int.tryParse(path.split('/')[2]);
      if (systemId != null) {
        return await _getTalkgroupsHandler(systemId);
      }
    }

    if (request.method == 'POST' && path.startsWith('api/systems/') && 
        path.endsWith('/talkgroups')) {
      final systemId = int.tryParse(path.split('/')[2]);
      if (systemId != null) {
        return await _addTalkgroupHandler(request, systemId);
      }
    }

    if (request.method == 'PUT' && path.contains('/talkgroups/')) {
      final parts = path.split('/');
      final systemId = int.tryParse(parts[2]);
      final tgId = int.tryParse(parts.last);
      if (systemId != null && tgId != null) {
        return await _updateTalkgroupHandler(request, systemId, tgId);
      }
    }

    if (request.method == 'DELETE' && path.contains('/talkgroups/')) {
      final parts = path.split('/');
      final tgId = int.tryParse(parts.last);
      if (tgId != null) {
        return await _deleteTalkgroupHandler(tgId);
      }
    }

    // CSV Export/Import API
    if (request.method == 'GET' && path == 'api/systems/export/csv') {
      return await _exportSystemsToCSV();
    }

    if (request.method == 'POST' && path == 'api/systems/import/csv') {
      return await _importSystemsFromCSV(request);
    }

    return Response.notFound('Not Found');
  }

  Future<Response> _getSystemsHandler() async {
    try {
      final systems = await _dbService.getSystems();
      final systemsWithSites = await Future.wait(
        systems.map((system) async {
          final systemId = system['system_id'] as int;
          final sites = await _dbService.getSitesBySystem(systemId);
          
          final sitesWithChannels = await Future.wait(
            sites.map((site) async {
              final siteId = site['site_id'] as int;
              final channels = await _dbService.getControlChannels(siteId);
              return {
                ...site,
                'control_channels': channels,
              };
            }).toList(),
          );
          
          final talkgroups = await _dbService.getTalkgroups(systemId);
          
          return {
            ...system,
            'sites': sitesWithChannels,
            'talkgroups': talkgroups,
          };
        }).toList(),
      );
      
      return Response.ok(
        jsonEncode(systemsWithSites),
        headers: {'Content-Type': 'application/json'},
      );
    } catch (e) {
      return Response.internalServerError(
        body: jsonEncode({'error': e.toString()}),
        headers: {'Content-Type': 'application/json'},
      );
    }
  }

  Future<Response> _getSystemHandler(int systemId) async {
    try {
      final systems = await _dbService.getSystems();
      final system = systems.firstWhere(
        (s) => s['system_id'] == systemId,
        orElse: () => <String, dynamic>{},
      );
      
      if (system.isEmpty) {
        return Response.notFound('System not found');
      }
      
      final sites = await _dbService.getSitesBySystem(systemId);
      final sitesWithChannels = await Future.wait(
        sites.map((site) async {
          final siteId = site['site_id'] as int;
          final channels = await _dbService.getControlChannels(siteId);
          return {
            ...site,
            'control_channels': channels,
          };
        }).toList(),
      );
      
      final talkgroups = await _dbService.getTalkgroups(systemId);
      
      final result = {
        ...system,
        'sites': sitesWithChannels,
        'talkgroups': talkgroups,
      };
      
      return Response.ok(
        jsonEncode(result),
        headers: {'Content-Type': 'application/json'},
      );
    } catch (e) {
      return Response.internalServerError(
        body: jsonEncode({'error': e.toString()}),
        headers: {'Content-Type': 'application/json'},
      );
    }
  }

  Future<Response> _addSystemHandler(Request request) async {
    try {
      final body = await request.readAsString();
      final data = jsonDecode(body) as Map<String, dynamic>;
      
      final systemId = DateTime.now().millisecondsSinceEpoch;
      final systemName = data['system_name'] as String;
      
      await _dbService.insertSystem(systemId, systemName);
      
      // Add sites if provided
      if (data['sites'] != null) {
        final sites = data['sites'] as List;
        for (var i = 0; i < sites.length; i++) {
          final site = sites[i] as Map<String, dynamic>;
          final siteId = systemId + i + 1;
          
          await _dbService.insertSite({
            'site_id': siteId,
            'system_id': systemId,
            'site_number': site['site_number'] ?? (i + 1),
            'site_name': site['site_name'] as String,
            'nac': site['nac'],
            'latitude': site['latitude'],
            'longitude': site['longitude'],
            if (site.containsKey('modulation')) 'modulation': site['modulation'],
          });
          
          // Add control channels for this site
          if (site['control_channels'] != null) {
            final channels = site['control_channels'] as List;
            for (var j = 0; j < channels.length; j++) {
              final channel = channels[j];
              await _dbService.insertControlChannel(
                siteId,
                (channel['frequency'] as num).toDouble(),
                channel['priority'] ?? j,
              );
            }
          }
        }
      }
      
      // Add talkgroups if provided
      if (data['talkgroups'] != null) {
        final talkgroups = data['talkgroups'] as List;
        for (var tg in talkgroups) {
          await _dbService.insertTalkgroup(
            systemId,
            tg['tg_decimal'] as int,
            tg['tg_name'] as String,
          );
        }
      }
      
      return Response.ok(
        jsonEncode({'success': true, 'system_id': systemId}),
        headers: {'Content-Type': 'application/json'},
      );
    } catch (e) {
      return Response.internalServerError(
        body: jsonEncode({'error': e.toString()}),
        headers: {'Content-Type': 'application/json'},
      );
    }
  }

  Future<Response> _updateSystemHandler(Request request, int systemId) async {
    try {
      final body = await request.readAsString();
      final data = jsonDecode(body) as Map<String, dynamic>;
      
      final systemName = data['system_name'] as String;
      await _dbService.insertSystem(systemId, systemName);
      
      return Response.ok(
        jsonEncode({'success': true}),
        headers: {'Content-Type': 'application/json'},
      );
    } catch (e) {
      return Response.internalServerError(
        body: jsonEncode({'error': e.toString()}),
        headers: {'Content-Type': 'application/json'},
      );
    }
  }

  Future<Response> _deleteSystemHandler(int systemId) async {
    try {
      await _dbService.deleteSystem(systemId);
      return Response.ok(
        jsonEncode({'success': true}),
        headers: {'Content-Type': 'application/json'},
      );
    } catch (e) {
      return Response.internalServerError(
        body: jsonEncode({'error': e.toString()}),
        headers: {'Content-Type': 'application/json'},
      );
    }
  }

  // Sites handlers
  Future<Response> _getSitesHandler(int systemId) async {
    try {
      final sites = await _dbService.getSitesBySystem(systemId);
      final sitesWithChannels = await Future.wait(
        sites.map((site) async {
          final siteId = site['site_id'] as int;
          final channels = await _dbService.getControlChannels(siteId);
          return {
            ...site,
            'control_channels': channels,
          };
        }).toList(),
      );
      
      return Response.ok(
        jsonEncode(sitesWithChannels),
        headers: {'Content-Type': 'application/json'},
      );
    } catch (e) {
      return Response.internalServerError(
        body: jsonEncode({'error': e.toString()}),
        headers: {'Content-Type': 'application/json'},
      );
    }
  }

  Future<Response> _addSiteHandler(Request request, int systemId) async {
    try {
      final body = await request.readAsString();
      final data = jsonDecode(body) as Map<String, dynamic>;
      
      final siteId = DateTime.now().millisecondsSinceEpoch;
      
      await _dbService.insertSite({
        'site_id': siteId,
        'system_id': systemId,
        'site_number': data['site_number'],
        'site_name': data['site_name'] as String,
        'nac': data['nac'],
        'latitude': data['latitude'],
        'longitude': data['longitude'],
        if (data.containsKey('modulation')) 'modulation': data['modulation'],
      });
      
      // Add control channels
      if (data['control_channels'] != null) {
        final channels = data['control_channels'] as List;
        for (var i = 0; i < channels.length; i++) {
          final channel = channels[i];
          await _dbService.insertControlChannel(
            siteId,
            (channel['frequency'] as num).toDouble(),
            channel['priority'] ?? i,
          );
        }
      }
      
      return Response.ok(
        jsonEncode({'success': true, 'site_id': siteId}),
        headers: {'Content-Type': 'application/json'},
      );
    } catch (e) {
      return Response.internalServerError(
        body: jsonEncode({'error': e.toString()}),
        headers: {'Content-Type': 'application/json'},
      );
    }
  }

  Future<Response> _updateSiteHandler(Request request, int siteId) async {
    try {
      final body = await request.readAsString();
      final data = jsonDecode(body) as Map<String, dynamic>;
      
      final systemId = await _dbService.getSystemIdForSite(siteId);
      if (systemId == null) {
        return Response.notFound('Site not found');
      }
      
      await _dbService.insertSite({
        'site_id': siteId,
        'system_id': systemId,
        'site_number': data['site_number'],
        'site_name': data['site_name'] as String,
        'nac': data['nac'],
        'latitude': data['latitude'],
        'longitude': data['longitude'],
        if (data.containsKey('modulation')) 'modulation': data['modulation'],
      });
      
      // Update control channels
      if (data['control_channels'] != null) {
        await _dbService.clearControlChannels(siteId);
        final channels = data['control_channels'] as List;
        for (var i = 0; i < channels.length; i++) {
          final channel = channels[i];
          await _dbService.insertControlChannel(
            siteId,
            (channel['frequency'] as num).toDouble(),
            channel['priority'] ?? i,
          );
        }
      }
      
      return Response.ok(
        jsonEncode({'success': true}),
        headers: {'Content-Type': 'application/json'},
      );
    } catch (e) {
      return Response.internalServerError(
        body: jsonEncode({'error': e.toString()}),
        headers: {'Content-Type': 'application/json'},
      );
    }
  }

  Future<Response> _deleteSiteHandler(int siteId) async {
    try {
      final db = await _dbService.database;
      await db.delete('sites', where: 'site_id = ?', whereArgs: [siteId]);
      return Response.ok(
        jsonEncode({'success': true}),
        headers: {'Content-Type': 'application/json'},
      );
    } catch (e) {
      return Response.internalServerError(
        body: jsonEncode({'error': e.toString()}),
        headers: {'Content-Type': 'application/json'},
      );
    }
  }

  // Talkgroups handlers
  Future<Response> _getTalkgroupsHandler(int systemId) async {
    try {
      final talkgroups = await _dbService.getTalkgroups(systemId);
      return Response.ok(
        jsonEncode(talkgroups),
        headers: {'Content-Type': 'application/json'},
      );
    } catch (e) {
      return Response.internalServerError(
        body: jsonEncode({'error': e.toString()}),
        headers: {'Content-Type': 'application/json'},
      );
    }
  }

  Future<Response> _addTalkgroupHandler(Request request, int systemId) async {
    try {
      final body = await request.readAsString();
      final data = jsonDecode(body) as Map<String, dynamic>;
      
      await _dbService.insertTalkgroup(
        systemId,
        data['tg_decimal'] as int,
        data['tg_name'] as String,
      );
      
      return Response.ok(
        jsonEncode({'success': true}),
        headers: {'Content-Type': 'application/json'},
      );
    } catch (e) {
      return Response.internalServerError(
        body: jsonEncode({'error': e.toString()}),
        headers: {'Content-Type': 'application/json'},
      );
    }
  }

  Future<Response> _updateTalkgroupHandler(Request request, int systemId, int tgId) async {
    try {
      final body = await request.readAsString();
      final data = jsonDecode(body) as Map<String, dynamic>;
      
      final db = await _dbService.database;
      await db.update(
        'talkgroups',
        {
          'tg_name': data['tg_name'] as String,
        },
        where: 'id = ? AND system_id = ?',
        whereArgs: [tgId, systemId],
      );
      
      return Response.ok(
        jsonEncode({'success': true}),
        headers: {'Content-Type': 'application/json'},
      );
    } catch (e) {
      return Response.internalServerError(
        body: jsonEncode({'error': e.toString()}),
        headers: {'Content-Type': 'application/json'},
      );
    }
  }

  Future<Response> _deleteTalkgroupHandler(int tgId) async {
    try {
      final db = await _dbService.database;
      await db.delete('talkgroups', where: 'id = ?', whereArgs: [tgId]);
      return Response.ok(
        jsonEncode({'success': true}),
        headers: {'Content-Type': 'application/json'},
      );
    } catch (e) {
      return Response.internalServerError(
        body: jsonEncode({'error': e.toString()}),
        headers: {'Content-Type': 'application/json'},
      );
    }
  }

  Future<Response> _exportSystemsToCSV() async {
    try {
      final systems = await _dbService.getSystems();
      final StringBuffer csvBuffer = StringBuffer();
      
      // CSV Headers
      csvBuffer.writeln('SystemID,SystemName,SiteID,SiteNumber,SiteName,Latitude,Longitude,NAC,ControlFrequency,ControlPriority,TalkgroupID,TalkgroupName,TalkgroupCategory,TalkgroupTag,Modulation');
      
      for (final system in systems) {
        final systemId = system['system_id'] as int;
        final systemName = system['system_name'] as String;
        
        // Get sites for this system
        final sites = await _dbService.getSitesBySystem(systemId);
        
        // Get talkgroups for this system
        final talkgroups = await _dbService.getTalkgroups(systemId);
        
        if (sites.isEmpty && talkgroups.isEmpty) {
          // System with no sites or talkgroups
          csvBuffer.writeln('$systemId,"$systemName",,,,,,,,,,,,,');
        } else {
          // Export sites with their control channels
          for (final site in sites) {
            final siteId = site['site_id'] as int;
            final siteNumber = site['site_number'] ?? '';
            final siteName = _escapeCSV(site['site_name'] as String);
            final latitude = site['latitude'] ?? '';
            final longitude = site['longitude'] ?? '';
            final nac = site['nac'] ?? '';
            final modulation = DatabaseService.normalizeModulation(site['modulation']);
            
            // Get control channels for this site
            final controlChannels = await _dbService.getControlChannels(siteId);
            
            if (controlChannels.isEmpty) {
              // Site with no control channels
              csvBuffer.writeln('$systemId,"$systemName",$siteId,$siteNumber,"$siteName",$latitude,$longitude,"$nac",,,,,,,$modulation');
            } else {
              for (final channel in controlChannels) {
                final frequency = channel['frequency'];
                final priority = channel['priority'] ?? 0;
                csvBuffer.writeln('$systemId,"$systemName",$siteId,$siteNumber,"$siteName",$latitude,$longitude,"$nac",$frequency,$priority,,,,,$modulation');
              }
            }
          }
          
          // Export talkgroups
          for (final tg in talkgroups) {
            final tgDecimal = tg['tg_decimal'];
            final tgName = _escapeCSV(tg['tg_name'] as String);
            final tgCategory = _escapeCSV(tg['tg_category'] as String? ?? '');
            final tgTag = _escapeCSV(tg['tg_tag'] as String? ?? '');
            csvBuffer.writeln('$systemId,"$systemName",,,,,,,,,$tgDecimal,"$tgName","$tgCategory","$tgTag",');
          }
        }
      }
      
      return Response.ok(
        csvBuffer.toString(),
        headers: {
          'Content-Type': 'text/csv',
          'Content-Disposition': 'attachment; filename="pocket25_systems.csv"',
        },
      );
    } catch (e) {
      return Response.internalServerError(
        body: jsonEncode({'error': e.toString()}),
        headers: {'Content-Type': 'application/json'},
      );
    }
  }

  Future<Response> _importSystemsFromCSV(Request request) async {
    try {
      final csvContent = await request.readAsString();
      final lines = const LineSplitter().convert(csvContent);
      
      if (lines.isEmpty) {
        return Response.badRequest(
          body: jsonEncode({'error': 'Empty CSV file'}),
          headers: {'Content-Type': 'application/json'},
        );
      }
      
      // Skip header row
      final dataLines = lines.skip(1);
      
      int systemsAdded = 0;
      int sitesAdded = 0;
      int controlChannelsAdded = 0;
      int talkgroupsAdded = 0;
      
      final Map<int, bool> processedSystems = {};
      final Map<int, bool> processedSites = {};
      
      for (final line in dataLines) {
        if (line.trim().isEmpty) continue;
        
        final fields = _parseCSVLine(line);
        if (fields.length < 14) continue;
        
        try {
          final systemId = int.tryParse(fields[0]);
          final systemName = fields[1];
          
          if (systemId == null || systemName.isEmpty) continue;
          
          // Add system if not already processed
          if (!processedSystems.containsKey(systemId)) {
            await _dbService.insertSystem(systemId, systemName);
            processedSystems[systemId] = true;
            systemsAdded++;
          }
          
          // Add site if present
          if (fields[2].isNotEmpty) {
            final siteId = int.tryParse(fields[2]);
            final siteNumber = int.tryParse(fields[3]);
            final siteName = fields[4];
            final latitude = double.tryParse(fields[5]);
            final longitude = double.tryParse(fields[6]);
            final nac = fields[7];
            // Optional 15th column (Pocket25 LSM patch); older 14-column files keep existing/auto
            final modulation = fields.length > 14 && fields[14].trim().isNotEmpty ? fields[14] : null;
            
            if (siteId != null && siteName.isNotEmpty && !processedSites.containsKey(siteId)) {
              await _dbService.insertSite({
                'site_id': siteId,
                'system_id': systemId,
                'site_number': siteNumber,
                'site_name': siteName,
                'latitude': latitude,
                'longitude': longitude,
                'nac': nac.isNotEmpty ? nac : null,
                if (modulation != null) 'modulation': modulation,
              });
              processedSites[siteId] = true;
              sitesAdded++;
            }
            
            // Add control channel if present
            if (fields[8].isNotEmpty && siteId != null) {
              final frequency = double.tryParse(fields[8]);
              final priority = int.tryParse(fields[9]) ?? 0;
              
              if (frequency != null) {
                await _dbService.insertControlChannel(siteId, frequency, priority);
                controlChannelsAdded++;
              }
            }
          }
          
          // Add talkgroup if present
          if (fields[10].isNotEmpty) {
            final tgDecimal = int.tryParse(fields[10]);
            final tgName = fields[11];
            final tgCategory = fields[12];
            final tgTag = fields[13];
            
            if (tgDecimal != null && tgName.isNotEmpty) {
              await _dbService.insertTalkgroup(
                systemId,
                tgDecimal,
                tgName,
                category: tgCategory.isNotEmpty ? tgCategory : null,
                tag: tgTag.isNotEmpty ? tgTag : null,
              );
              talkgroupsAdded++;
            }
          }
        } catch (e) {
          developer.log('Error processing CSV line: $line - $e');
          continue;
        }
      }
      
      return Response.ok(
        jsonEncode({
          'success': true,
          'systemsAdded': systemsAdded,
          'sitesAdded': sitesAdded,
          'controlChannelsAdded': controlChannelsAdded,
          'talkgroupsAdded': talkgroupsAdded,
        }),
        headers: {'Content-Type': 'application/json'},
      );
    } catch (e) {
      return Response.internalServerError(
        body: jsonEncode({'error': e.toString()}),
        headers: {'Content-Type': 'application/json'},
      );
    }
  }

  String _escapeCSV(String value) {
    // Escape quotes and wrap in quotes if contains comma, quote, or newline
    if (value.contains(',') || value.contains('"') || value.contains('\n')) {
      return '"${value.replaceAll('"', '""')}"';
    }
    return value;
  }

  List<String> _parseCSVLine(String line) {
    final List<String> fields = [];
    StringBuffer currentField = StringBuffer();
    bool inQuotes = false;
    
    for (int i = 0; i < line.length; i++) {
      final char = line[i];
      
      if (char == '"') {
        if (inQuotes && i + 1 < line.length && line[i + 1] == '"') {
          // Escaped quote
          currentField.write('"');
          i++;
        } else {
          // Toggle quote state
          inQuotes = !inQuotes;
        }
      } else if (char == ',' && !inQuotes) {
        fields.add(currentField.toString());
        currentField.clear();
      } else {
        currentField.write(char);
      }
    }
    
    fields.add(currentField.toString());
    return fields;
  }

  String _getIndexPage() {
    return r'''
<!DOCTYPE html>
<html lang="en">
<head>
    <meta charset="UTF-8">
    <meta name="viewport" content="width=device-width, initial-scale=1.0">
    <title>Pocket25 Web Programmer</title>
    <style>
        * {
            margin: 0;
            padding: 0;
            box-sizing: border-box;
        }
        
        body {
            font-family: -apple-system, BlinkMacSystemFont, 'Segoe UI', Roboto, Oxygen, Ubuntu, Cantarell, sans-serif;
            background: linear-gradient(135deg, #1a1a2e 0%, #16213e 100%);
            color: #e0e0e0;
            min-height: 100vh;
            padding: 20px;
        }
        
        .container {
            max-width: 1200px;
            margin: 0 auto;
        }
        
        header {
            text-align: center;
            padding: 40px 20px;
            background: rgba(255, 255, 255, 0.05);
            border-radius: 15px;
            margin-bottom: 30px;
            backdrop-filter: blur(10px);
        }
        
        h1 {
            font-size: 2.5em;
            margin-bottom: 10px;
            background: linear-gradient(45deg, #667eea 0%, #764ba2 100%);
            -webkit-background-clip: text;
            -webkit-text-fill-color: transparent;
            background-clip: text;
        }
        
        .subtitle {
            color: #a0a0a0;
            font-size: 1.1em;
        }
        
        .card {
            background: rgba(255, 255, 255, 0.05);
            border-radius: 15px;
            padding: 30px;
            margin-bottom: 20px;
            backdrop-filter: blur(10px);
            border: 1px solid rgba(255, 255, 255, 0.1);
        }
        
        h2 {
            margin-bottom: 20px;
            color: #667eea;
        }
        
        .form-group {
            margin-bottom: 20px;
        }
        
        label {
            display: block;
            margin-bottom: 8px;
            color: #b0b0b0;
            font-weight: 500;
        }
        
        input, select, textarea {
            width: 100%;
            padding: 12px 15px;
            background: rgba(0, 0, 0, 0.3);
            border: 1px solid rgba(255, 255, 255, 0.2);
            border-radius: 8px;
            color: #e0e0e0;
            font-size: 1em;
            transition: all 0.3s ease;
        }
        
        input:focus, select:focus, textarea:focus {
            outline: none;
            border-color: #667eea;
            box-shadow: 0 0 0 3px rgba(102, 126, 234, 0.1);
        }
        
        button {
            background: linear-gradient(45deg, #667eea 0%, #764ba2 100%);
            color: white;
            padding: 12px 30px;
            border: none;
            border-radius: 8px;
            font-size: 1em;
            font-weight: 600;
            cursor: pointer;
            transition: all 0.3s ease;
            margin-right: 10px;
        }
        
        button:hover {
            transform: translateY(-2px);
            box-shadow: 0 5px 15px rgba(102, 126, 234, 0.4);
        }
        
        button:active {
            transform: translateY(0);
        }
        
        button.secondary {
            background: rgba(255, 255, 255, 0.1);
        }
        
        button.danger {
            background: linear-gradient(45deg, #f44336 0%, #e91e63 100%);
        }
        
        button.small {
            padding: 8px 16px;
            font-size: 0.9em;
        }
        
        .status {
            padding: 15px;
            border-radius: 8px;
            margin-top: 15px;
            display: none;
        }
        
        .status.success {
            background: rgba(76, 175, 80, 0.2);
            border: 1px solid rgba(76, 175, 80, 0.5);
            color: #81c784;
        }
        
        .status.error {
            background: rgba(244, 67, 54, 0.2);
            border: 1px solid rgba(244, 67, 54, 0.5);
            color: #e57373;
        }
        
        .info-box {
            background: rgba(33, 150, 243, 0.2);
            border: 1px solid rgba(33, 150, 243, 0.5);
            padding: 15px;
            border-radius: 8px;
            margin-bottom: 20px;
            color: #64b5f6;
        }
        
        .system-item {
            padding: 20px;
            background: rgba(0, 0, 0, 0.3);
            border-radius: 8px;
            margin-bottom: 15px;
            border: 1px solid rgba(255, 255, 255, 0.1);
        }
        
        .system-header {
            display: flex;
            justify-content: space-between;
            align-items: center;
            margin-bottom: 10px;
        }
        
        .system-name {
            font-size: 1.3em;
            font-weight: bold;
            color: #667eea;
        }
        
        .system-actions {
            display: flex;
            gap: 10px;
        }
        
        .system-details {
            color: #b0b0b0;
            font-size: 0.9em;
            line-height: 1.6;
        }
        
        .site-info {
            margin-top: 10px;
            padding-top: 10px;
            border-top: 1px solid rgba(255, 255, 255, 0.1);
        }
        
        .frequency-tag {
            display: inline-block;
            background: rgba(102, 126, 234, 0.2);
            border: 1px solid rgba(102, 126, 234, 0.5);
            padding: 4px 12px;
            border-radius: 6px;
            font-size: 0.85em;
            margin-right: 8px;
            margin-top: 5px;
        }
    </style>
</head>
<body>
    <div class="container">
        <header>
            <h1>📡 Pocket25 Web Programmer</h1>
            <p class="subtitle">Manage your radio systems remotely</p>
        </header>
        
        <div class="info-box">
            <strong>ℹ️ Note:</strong> Use this interface to manage complete radio system configurations including multiple sites and talkgroup lists.
        </div>
        
        <div class="card">
            <div style="display: flex; justify-content: space-between; align-items: center; margin-bottom: 20px;">
                <h2 style="margin: 0;">Configured Systems</h2>
                <div style="display: flex; gap: 10px;">
                    <button onclick="window.location.href='/locked-sites'">🔒 Locked Sites</button>
                    <button onclick="exportCSV()">📥 Export CSV</button>
                    <button onclick="document.getElementById('csvFile').click()">📤 Import CSV</button>
                    <input type="file" id="csvFile" accept=".csv" style="display: none;" onchange="importCSV(event)">
                    <button onclick="window.location.href='/create'">+ Create New System</button>
                </div>
            </div>
            <div id="systemsList">
                <p style="color: #808080; font-style: italic;">Loading systems...</p>
            </div>
        </div>
    </div>
    
    <script>
        // Show stored text as plain text, never as HTML or script.
        function esc(v) {
            return String(v ?? '').replace(/[&<>"'`]/g, c => ({'&':'&amp;','<':'&lt;','>':'&gt;','"':'&quot;',"'":'&#39;','`':'&#96;'}[c]));
        }
        // A value passed as a JavaScript string argument inside an onclick="..." attribute.
        function jsArg(v) { return esc(JSON.stringify(String(v ?? ''))); }
        // If the session has ended (server restarted with a new PIN), go back to the PIN page.
        if (!window.__p25fetch) {
            window.__p25fetch = window.fetch.bind(window);
            window.fetch = async (...args) => {
                const r = await window.__p25fetch(...args);
                if (r.status === 401) { window.location.href = '/login'; }
                return r;
            };
        }
        async function exportCSV() {
            try {
                const response = await fetch('/api/systems/export/csv');
                if (!response.ok) throw new Error('Export failed');
                
                const blob = await response.blob();
                const url = window.URL.createObjectURL(blob);
                const a = document.createElement('a');
                a.href = url;
                a.download = 'pocket25_systems.csv';
                document.body.appendChild(a);
                a.click();
                window.URL.revokeObjectURL(url);
                document.body.removeChild(a);
                
                alert('Systems exported successfully!');
            } catch (error) {
                alert('Error exporting systems: ' + error.message);
            }
        }
        
        async function importCSV(event) {
            const file = event.target.files[0];
            if (!file) return;
            
            if (!confirm('Import systems from CSV? This will add new systems/sites/talkgroups. Existing data will not be deleted.')) {
                event.target.value = '';
                return;
            }
            
            try {
                const text = await file.text();
                const response = await fetch('/api/systems/import/csv', {
                    method: 'POST',
                    headers: { 'Content-Type': 'text/csv' },
                    body: text
                });
                
                const result = await response.json();
                
                if (result.success) {
                    alert(`Import successful!\n\nSystems: ${result.systemsAdded}\nSites: ${result.sitesAdded}\nControl Channels: ${result.controlChannelsAdded}\nTalkgroups: ${result.talkgroupsAdded}`);
                    loadSystems();
                } else {
                    alert('Error importing CSV: ' + (result.error || 'Unknown error'));
                }
            } catch (error) {
                alert('Error importing CSV: ' + error.message);
            } finally {
                event.target.value = '';
            }
        }
        
        async function deleteSystem(systemId, systemName) {
            if (!confirm(`Delete system "${systemName}" and all its sites/talkgroups? This cannot be undone.`)) return;
            
            try {
                const response = await fetch(`/api/systems/${systemId}`, { method: 'DELETE' });
                if (response.ok) {
                    await loadSystems();
                } else {
                    alert('Failed to delete system');
                }
            } catch (error) {
                alert('Error: ' + error.message);
            }
        }
        
        async function loadSystems() {
            try {
                const response = await fetch('/api/systems');
                const systems = await response.json();
                
                const listDiv = document.getElementById('systemsList');
                if (systems.length === 0) {
                    listDiv.innerHTML = '<p style="color: #808080; font-style: italic;">No systems configured yet.</p>';
                } else {
                    listDiv.innerHTML = systems.map(sys => {
                        const sites = sys.sites || [];
                        const talkgroups = sys.talkgroups || [];
                        
                        return `
                        <div class="system-item">
                            <div class="system-header">
                                <div class="system-name">${esc(sys.system_name)}</div>
                                <div class="system-actions">
                                    <button class="small" onclick='window.location.href="/manage?system=${Number(sys.system_id)}"'>⚙️ Manage</button>
                                    <button class="small danger" onclick="deleteSystem(${Number(sys.system_id)}, ${jsArg(sys.system_name)})">🗑 Delete</button>
                                </div>
                            </div>
                            <div class="system-details">
                                <span style="margin-right: 20px;">📍 <strong>${sites.length}</strong> site${sites.length !== 1 ? 's' : ''}</span>
                                <span>📻 <strong>${talkgroups.length}</strong> talkgroup${talkgroups.length !== 1 ? 's' : ''}</span>
                            </div>
                        </div>
                        `;
                    }).join('');
                }
            } catch (error) {
                console.error('Failed to load systems:', error);
                document.getElementById('systemsList').innerHTML = 
                    '<p style="color: #e57373;">Error loading systems. Please refresh the page.</p>';
            }
        }
        
        // Load systems on page load
        loadSystems();
    </script>
</body>
</html>
''';
  }

  String _getCreatePage() {
    return r'''
<!DOCTYPE html>
<html lang="en">
<head>
    <meta charset="UTF-8">
    <meta name="viewport" content="width=device-width, initial-scale=1.0">
    <title>Create System - Pocket25</title>
    <style>
        * { margin: 0; padding: 0; box-sizing: border-box; }
        body {
            font-family: -apple-system, BlinkMacSystemFont, 'Segoe UI', Roboto, sans-serif;
            background: linear-gradient(135deg, #1a1a2e 0%, #16213e 100%);
            color: #e0e0e0;
            min-height: 100vh;
            padding: 20px;
        }
        .container { max-width: 1200px; margin: 0 auto; }
        .nav { margin-bottom: 20px; }
        .nav a {
            color: #667eea;
            text-decoration: none;
            font-size: 1.1em;
        }
        .nav a:hover { text-decoration: underline; }
        .card {
            background: rgba(255, 255, 255, 0.05);
            border-radius: 15px;
            padding: 30px;
            margin-bottom: 20px;
            backdrop-filter: blur(10px);
            border: 1px solid rgba(255, 255, 255, 0.1);
        }
        h1 { color: #667eea; margin-bottom: 10px; }
        h2 { color: #764ba2; margin-top: 25px; margin-bottom: 15px; }
        .form-group { margin-bottom: 15px; }
        label {
            display: block;
            margin-bottom: 6px;
            color: #b0b0b0;
            font-weight: 500;
        }
        input, textarea {
            width: 100%;
            padding: 10px;
            background: rgba(0, 0, 0, 0.3);
            border: 1px solid rgba(255, 255, 255, 0.2);
            border-radius: 6px;
            color: #e0e0e0;
            font-size: 0.95em;
        }
        input:focus, textarea:focus {
            outline: none;
            border-color: #667eea;
            box-shadow: 0 0 0 3px rgba(102, 126, 234, 0.1);
        }
        button {
            background: linear-gradient(45deg, #667eea 0%, #764ba2 100%);
            color: white;
            padding: 10px 24px;
            border: none;
            border-radius: 6px;
            font-size: 0.95em;
            font-weight: 600;
            cursor: pointer;
            margin-right: 8px;
            margin-top: 8px;
        }
        button:hover { transform: translateY(-2px); box-shadow: 0 5px 15px rgba(102, 126, 234, 0.4); }
        button.secondary { background: rgba(255, 255, 255, 0.1); }
        button.danger { background: linear-gradient(45deg, #f44336 0%, #e91e63 100%); }
        button.small { padding: 6px 14px; font-size: 0.85em; }
        .item-list {
            background: rgba(0, 0, 0, 0.2);
            border-radius: 8px;
            padding: 15px;
            margin-top: 10px;
        }
        .item {
            background: rgba(255, 255, 255, 0.03);
            padding: 10px;
            border-radius: 6px;
            margin-bottom: 8px;
            display: flex;
            justify-content: space-between;
            align-items: center;
        }
        .status {
            padding: 12px;
            border-radius: 6px;
            margin-top: 15px;
            display: none;
        }
        .status.success {
            background: rgba(76, 175, 80, 0.2);
            border: 1px solid rgba(76, 175, 80, 0.5);
            color: #81c784;
        }
        .status.error {
            background: rgba(244, 67, 54, 0.2);
            border: 1px solid rgba(244, 67, 54, 0.5);
            color: #e57373;
        }
    </style>
</head>
<body>
    <div class="container">
        <div class="nav">
            <a href="/">← Back to Systems</a>
        </div>
        
        <div class="card">
            <h1>Create New System</h1>
            
            <div class="form-group">
                <label for="systemName">System Name *</label>
                <input type="text" id="systemName" required placeholder="e.g., City Trunked Radio">
            </div>
            
            <h2>Sites</h2>
            <div id="sitesList" class="item-list">
                <p style="color: #888;">No sites added yet</p>
            </div>
            <button onclick="addSite()">+ Add Site</button>
            
            <h2>Talkgroups</h2>
            <div id="talkgroupsList" class="item-list">
                <p style="color: #888;">No talkgroups added yet</p>
            </div>
            <button onclick="addTalkgroup()">+ Add Talkgroup</button>
            
            <div style="margin-top: 30px; padding-top: 20px; border-top: 1px solid rgba(255,255,255,0.1);">
                <button onclick="saveSystem()">💾 Save System</button>
                <button class="secondary" onclick="window.location.href='/'">Cancel</button>
            </div>
            
            <div id="status" class="status"></div>
        </div>
    </div>
    
    <script>
        // Show stored text as plain text, never as HTML or script.
        function esc(v) {
            return String(v ?? '').replace(/[&<>"'`]/g, c => ({'&':'&amp;','<':'&lt;','>':'&gt;','"':'&quot;',"'":'&#39;','`':'&#96;'}[c]));
        }
        // A value passed as a JavaScript string argument inside an onclick="..." attribute.
        function jsArg(v) { return esc(JSON.stringify(String(v ?? ''))); }
        // If the session has ended (server restarted with a new PIN), go back to the PIN page.
        if (!window.__p25fetch) {
            window.__p25fetch = window.fetch.bind(window);
            window.fetch = async (...args) => {
                const r = await window.__p25fetch(...args);
                if (r.status === 401) { window.location.href = '/login'; }
                return r;
            };
        }
        let sites = [];
        let talkgroups = [];
        
        function addSite() {
            const siteName = prompt('Enter site name:');
            if (!siteName) return;
            
            const frequency = prompt('Enter control channel frequency (MHz):');
            if (!frequency) return;
            
            const nac = prompt('Enter NAC (optional):');
            
            sites.push({
                site_name: siteName,
                nac: nac || null,
                control_channels: [{ frequency: parseFloat(frequency), priority: 0 }]
            });
            
            renderSites();
        }
        
        function removeSite(index) {
            sites.splice(index, 1);
            renderSites();
        }
        
        function renderSites() {
            const list = document.getElementById('sitesList');
            if (sites.length === 0) {
                list.innerHTML = '<p style="color: #888;">No sites added yet</p>';
                return;
            }
            
            list.innerHTML = sites.map((site, i) => `
                <div class="item">
                    <div>
                        <strong>${esc(site.site_name)}</strong><br>
                        <small>${esc(site.control_channels[0].frequency)} MHz ${site.nac ? '| NAC: ' + esc(site.nac) : ''}</small>
                    </div>
                    <button class="small danger" onclick="removeSite(${i})">Remove</button>
                </div>
            `).join('');
        }
        
        function addTalkgroup() {
            const decimal = prompt('Enter talkgroup decimal ID:');
            if (!decimal) return;
            
            const name = prompt('Enter talkgroup name:');
            if (!name) return;
            
            talkgroups.push({
                tg_decimal: parseInt(decimal),
                tg_name: name
            });
            
            renderTalkgroups();
        }
        
        function removeTalkgroup(index) {
            talkgroups.splice(index, 1);
            renderTalkgroups();
        }
        
        function renderTalkgroups() {
            const list = document.getElementById('talkgroupsList');
            if (talkgroups.length === 0) {
                list.innerHTML = '<p style="color: #888;">No talkgroups added yet</p>';
                return;
            }
            
            list.innerHTML = talkgroups.map((tg, i) => `
                <div class="item">
                    <div><strong>${esc(tg.tg_decimal)}</strong> - ${esc(tg.tg_name)}</div>
                    <button class="small danger" onclick="removeTalkgroup(${i})">Remove</button>
                </div>
            `).join('');
        }
        
        async function saveSystem() {
            const systemName = document.getElementById('systemName').value.trim();
            if (!systemName) {
                alert('Please enter a system name');
                return;
            }
            
            if (sites.length === 0) {
                if (!confirm('No sites added. Continue anyway?')) return;
            }
            
            const statusDiv = document.getElementById('status');
            statusDiv.style.display = 'none';
            
            try {
                const response = await fetch('/api/systems', {
                    method: 'POST',
                    headers: { 'Content-Type': 'application/json' },
                    body: JSON.stringify({
                        system_name: systemName,
                        sites: sites,
                        talkgroups: talkgroups
                    })
                });
                
                if (response.ok) {
                    statusDiv.className = 'status success';
                    statusDiv.textContent = '✓ System created successfully!';
                    statusDiv.style.display = 'block';
                    
                    setTimeout(() => {
                        window.location.href = '/';
                    }, 1500);
                } else {
                    throw new Error('Failed to create system');
                }
            } catch (error) {
                statusDiv.className = 'status error';
                statusDiv.textContent = '✗ Error: ' + error.message;
                statusDiv.style.display = 'block';
            }
        }
    </script>
</body>
</html>
''';
  }

  String _getManagePage() {
    return r'''
<!DOCTYPE html>
<html lang="en">
<head>
    <meta charset="UTF-8">
    <meta name="viewport" content="width=device-width, initial-scale=1.0">
    <title>Manage System - Pocket25</title>
    <style>
        * { margin: 0; padding: 0; box-sizing: border-box; }
        body {
            font-family: -apple-system, BlinkMacSystemFont, 'Segoe UI', Roboto, sans-serif;
            background: linear-gradient(135deg, #1a1a2e 0%, #16213e 100%);
            color: #e0e0e0;
            min-height: 100vh;
            padding: 20px;
        }
        .container { max-width: 1400px; margin: 0 auto; }
        .nav { margin-bottom: 20px; }
        .nav a {
            color: #667eea;
            text-decoration: none;
            font-size: 1.1em;
        }
        .nav a:hover { text-decoration: underline; }
        .card {
            background: rgba(255, 255, 255, 0.05);
            border-radius: 15px;
            padding: 30px;
            margin-bottom: 20px;
            backdrop-filter: blur(10px);
            border: 1px solid rgba(255, 255, 255, 0.1);
        }
        h1 { color: #667eea; margin-bottom: 20px; }
        h2 { color: #764ba2; margin-bottom: 15px; }
        button {
            background: linear-gradient(45deg, #667eea 0%, #764ba2 100%);
            color: white;
            padding: 10px 24px;
            border: none;
            border-radius: 6px;
            font-size: 0.95em;
            font-weight: 600;
            cursor: pointer;
            margin-right: 8px;
            margin-top: 8px;
        }
        button:hover { transform: translateY(-2px); box-shadow: 0 5px 15px rgba(102, 126, 234, 0.4); }
        button.secondary { background: rgba(255, 255, 255, 0.1); }
        button.danger { background: linear-gradient(45deg, #f44336 0%, #e91e63 100%); }
        button.small { padding: 6px 14px; font-size: 0.85em; }
        .item {
            background: rgba(0, 0, 0, 0.2);
            padding: 15px;
            border-radius: 8px;
            margin-bottom: 12px;
            display: flex;
            justify-content: space-between;
            align-items: center;
        }
        .frequency-tag {
            display: inline-block;
            background: rgba(102, 126, 234, 0.2);
            border: 1px solid rgba(102, 126, 234, 0.5);
            padding: 3px 10px;
            border-radius: 4px;
            font-size: 0.8em;
            margin-right: 6px;
        }
    </style>
</head>
<body>
    <div class="container">
        <div class="nav">
            <a href="/">← Back to Systems</a>
        </div>
        
        <div class="card">
            <h1 id="systemName">Loading...</h1>
            
            <h2>Sites</h2>
            <div id="sitesList">Loading...</div>
            <button onclick="addSite()">+ Add Site</button>
            
            <h2>Talkgroups</h2>
            <div id="talkgroupsList">Loading...</div>
            <button onclick="addTalkgroup()">+ Add Talkgroup</button>
        </div>
    </div>
    
    <script>
        // Show stored text as plain text, never as HTML or script.
        function esc(v) {
            return String(v ?? '').replace(/[&<>"'`]/g, c => ({'&':'&amp;','<':'&lt;','>':'&gt;','"':'&quot;',"'":'&#39;','`':'&#96;'}[c]));
        }
        // A value passed as a JavaScript string argument inside an onclick="..." attribute.
        function jsArg(v) { return esc(JSON.stringify(String(v ?? ''))); }
        // If the session has ended (server restarted with a new PIN), go back to the PIN page.
        if (!window.__p25fetch) {
            window.__p25fetch = window.fetch.bind(window);
            window.fetch = async (...args) => {
                const r = await window.__p25fetch(...args);
                if (r.status === 401) { window.location.href = '/login'; }
                return r;
            };
        }
        const urlParams = new URLSearchParams(window.location.search);
        const systemId = urlParams.get('system');
        let currentSystem = null;
        
        if (!systemId) {
            alert('No system specified');
            window.location.href = '/';
        }
        
        async function loadSystem() {
            try {
                const response = await fetch(`/api/systems/${systemId}`);
                currentSystem = await response.json();
                
                document.getElementById('systemName').textContent = currentSystem.system_name;
                renderSites();
                renderTalkgroups();
            } catch (error) {
                alert('Error loading system: ' + error.message);
            }
        }
        
        function renderSites() {
            const sites = currentSystem.sites || [];
            const list = document.getElementById('sitesList');
            
            if (sites.length === 0) {
                list.innerHTML = '<p style="color: #888;">No sites configured</p>';
                return;
            }
            
            list.innerHTML = sites.map(site => {
                const channels = site.control_channels || [];
                return `
                    <div class="item">
                        <div>
                            <strong style="font-size: 1.1em;">${esc(site.site_name)}</strong><br>
                            <small style="color: #888;">${site.nac ? 'NAC: ' + esc(site.nac) + ' | ' : ''}${channels.length} channel(s) | Modulation: ${({lsm: 'LSM (simulcast)', c4fm: 'C4FM'})[site.modulation] || 'Auto'}</small><br>
                            ${channels.map(ch => `<span class="frequency-tag">${esc(ch.frequency)} MHz</span>`).join('')}
                        </div>
                        <div>
                            <button class="small" onclick="editSite(${Number(site.site_id)})">Edit</button>
                            <button class="small danger" onclick="deleteSite(${Number(site.site_id)}, ${jsArg(site.site_name)})">Delete</button>
                        </div>
                    </div>
                `;
            }).join('');
        }
        
        function renderTalkgroups() {
            const talkgroups = currentSystem.talkgroups || [];
            const list = document.getElementById('talkgroupsList');
            
            if (talkgroups.length === 0) {
                list.innerHTML = '<p style="color: #888;">No talkgroups configured</p>';
                return;
            }
            
            list.innerHTML = talkgroups.map(tg => `
                <div class="item">
                    <div><strong>${esc(tg.tg_decimal)}</strong> - ${esc(tg.tg_name)}</div>
                    <div>
                        <button class="small" onclick="editTalkgroup(${Number(tg.id)}, ${Number(tg.tg_decimal)}, ${jsArg(tg.tg_name)})">Edit</button>
                        <button class="small danger" onclick="deleteTalkgroup(${Number(tg.id)})">Delete</button>
                    </div>
                </div>
            `).join('');
        }
        
        async function addSite() {
            const siteName = prompt('Enter site name:');
            if (!siteName) return;
            
            const frequency = prompt('Enter control channel frequency (MHz):');
            if (!frequency) return;
            
            const nac = prompt('Enter NAC (optional):');
            
            try {
                const response = await fetch(`/api/systems/${systemId}/sites`, {
                    method: 'POST',
                    headers: { 'Content-Type': 'application/json' },
                    body: JSON.stringify({
                        site_name: siteName,
                        nac: nac || null,
                        control_channels: [{ frequency: parseFloat(frequency), priority: 0 }]
                    })
                });
                
                if (response.ok) {
                    await loadSystem();
                } else {
                    alert('Failed to add site');
                }
            } catch (error) {
                alert('Error: ' + error.message);
            }
        }
        
        async function editSite(siteId) {
            const site = currentSystem.sites.find(s => s.site_id === siteId);
            if (!site) return;
            
            const editForm = document.createElement('div');
            editForm.style.cssText = 'position: fixed; top: 0; left: 0; width: 100%; height: 100%; background: rgba(0,0,0,0.8); display: flex; align-items: center; justify-content: center; z-index: 1000;';
            
            editForm.innerHTML = `
                <div style="background: #16213e; padding: 30px; border-radius: 15px; max-width: 600px; width: 90%; max-height: 80vh; overflow-y: auto;">
                    <h2 style="color: #667eea; margin-bottom: 20px;">Edit Site</h2>
                    
                    <label style="display: block; margin-bottom: 10px; color: #e0e0e0;">
                        Site Name:
                        <input type="text" id="edit_site_name" value="${esc(site.site_name)}" 
                               style="width: 100%; padding: 8px; margin-top: 5px; background: rgba(255,255,255,0.1); border: 1px solid rgba(255,255,255,0.2); border-radius: 5px; color: #e0e0e0;">
                    </label>
                    
                    <label style="display: block; margin-bottom: 10px; color: #e0e0e0;">
                        Site Number:
                        <input type="number" id="edit_site_number" value="${esc(site.site_number || '')}" 
                               style="width: 100%; padding: 8px; margin-top: 5px; background: rgba(255,255,255,0.1); border: 1px solid rgba(255,255,255,0.2); border-radius: 5px; color: #e0e0e0;">
                    </label>
                    
                    <label style="display: block; margin-bottom: 10px; color: #e0e0e0;">
                        NAC:
                        <input type="text" id="edit_nac" value="${esc(site.nac || '')}" 
                               style="width: 100%; padding: 8px; margin-top: 5px; background: rgba(255,255,255,0.1); border: 1px solid rgba(255,255,255,0.2); border-radius: 5px; color: #e0e0e0;">
                    </label>
                    
                    <label style="display: block; margin-bottom: 10px; color: #e0e0e0;">
                        Modulation:
                        <select id="edit_modulation"
                                style="width: 100%; padding: 8px; margin-top: 5px; background: #2a2a3e; border: 1px solid rgba(255,255,255,0.2); border-radius: 5px; color: #e0e0e0;">
                            <option value="auto" ${(site.modulation || 'auto') === 'auto' ? 'selected' : ''}>Auto (default)</option>
                            <option value="c4fm" ${site.modulation === 'c4fm' ? 'selected' : ''}>C4FM (standard P25 Phase 1)</option>
                            <option value="lsm" ${site.modulation === 'lsm' ? 'selected' : ''}>LSM / CQPSK (P25 simulcast)</option>
                        </select>
                        <small style="color: #888;">Choose LSM for simulcast sites that won't lock or show constant CRC errors.</small>
                    </label>
                    
                    <label style="display: block; margin-bottom: 10px; color: #e0e0e0;">
                        Latitude:
                        <input type="number" step="any" id="edit_latitude" value="${esc(site.latitude || '')}" 
                               style="width: 100%; padding: 8px; margin-top: 5px; background: rgba(255,255,255,0.1); border: 1px solid rgba(255,255,255,0.2); border-radius: 5px; color: #e0e0e0;">
                    </label>
                    
                    <label style="display: block; margin-bottom: 20px; color: #e0e0e0;">
                        Longitude:
                        <input type="number" step="any" id="edit_longitude" value="${esc(site.longitude || '')}" 
                               style="width: 100%; padding: 8px; margin-top: 5px; background: rgba(255,255,255,0.1); border: 1px solid rgba(255,255,255,0.2); border-radius: 5px; color: #e0e0e0;">
                    </label>
                    
                    <h3 style="color: #764ba2; margin-bottom: 10px;">Control Channels</h3>
                    <div id="edit_control_channels"></div>
                    <button onclick="addControlChannelRow()" style="margin: 10px 0;">+ Add Channel</button>
                    
                    <div style="margin-top: 20px; display: flex; gap: 10px;">
                        <button onclick="saveSiteEdit(${Number(siteId)})">Save</button>
                        <button class="secondary" onclick="closeEditForm()">Cancel</button>
                    </div>
                </div>
            `;
            
            document.body.appendChild(editForm);
            
            // Populate control channels
            const channelsDiv = document.getElementById('edit_control_channels');
            site.control_channels.forEach((ch, index) => {
                addControlChannelRow(ch.frequency, ch.priority, index);
            });
            
            // If no channels, add one empty row
            if (site.control_channels.length === 0) {
                addControlChannelRow();
            }
        }
        
        function addControlChannelRow(frequency = '', priority = 0, index = null) {
            const channelsDiv = document.getElementById('edit_control_channels');
            if (!channelsDiv) return;
            
            const rowIndex = index !== null ? index : channelsDiv.children.length;
            const row = document.createElement('div');
            row.style.cssText = 'display: flex; gap: 10px; margin-bottom: 10px; align-items: center;';
            row.innerHTML = `
                <input type="number" step="any" placeholder="Frequency (MHz)" value="${esc(frequency)}" 
                       class="cc_freq" data-index="${rowIndex}"
                       style="flex: 1; padding: 8px; background: rgba(255,255,255,0.1); border: 1px solid rgba(255,255,255,0.2); border-radius: 5px; color: #e0e0e0;">
                <input type="number" placeholder="Priority" value="${esc(priority)}" 
                       class="cc_priority" data-index="${rowIndex}"
                       style="width: 80px; padding: 8px; background: rgba(255,255,255,0.1); border: 1px solid rgba(255,255,255,0.2); border-radius: 5px; color: #e0e0e0;">
                <button class="small danger" onclick="this.parentElement.remove()">✕</button>
            `;
            channelsDiv.appendChild(row);
        }
        
        function closeEditForm() {
            const modal = document.querySelector('[style*="position: fixed"]');
            if (modal) modal.remove();
        }
        
        async function saveSiteEdit(siteId) {
            const siteName = document.getElementById('edit_site_name').value.trim();
            const siteNumber = document.getElementById('edit_site_number').value.trim();
            const nac = document.getElementById('edit_nac').value.trim();
            const modulationEl = document.getElementById('edit_modulation');
            const modulation = modulationEl ? modulationEl.value : 'auto';
            const latitude = document.getElementById('edit_latitude').value.trim();
            const longitude = document.getElementById('edit_longitude').value.trim();
            
            if (!siteName) {
                alert('Site name is required');
                return;
            }
            
            // Collect control channels
            const freqInputs = document.querySelectorAll('.cc_freq');
            const priorityInputs = document.querySelectorAll('.cc_priority');
            const controlChannels = [];
            
            for (let i = 0; i < freqInputs.length; i++) {
                const freq = parseFloat(freqInputs[i].value);
                const priority = parseInt(priorityInputs[i].value) || 0;
                if (!isNaN(freq) && freq > 0) {
                    controlChannels.push({ frequency: freq, priority: priority });
                }
            }
            
            if (controlChannels.length === 0) {
                alert('At least one control channel is required');
                return;
            }
            
            try {
                const response = await fetch(`/api/systems/${systemId}/sites/${siteId}`, {
                    method: 'PUT',
                    headers: { 'Content-Type': 'application/json' },
                    body: JSON.stringify({
                        site_name: siteName,
                        site_number: siteNumber ? parseInt(siteNumber) : null,
                        nac: nac || null,
                        latitude: latitude ? parseFloat(latitude) : null,
                        longitude: longitude ? parseFloat(longitude) : null,
                        modulation: modulation,
                        control_channels: controlChannels
                    })
                });
                
                if (response.ok) {
                    closeEditForm();
                    await loadSystem();
                } else {
                    const error = await response.json();
                    alert('Failed to update site: ' + (error.error || 'Unknown error'));
                }
            } catch (error) {
                alert('Error: ' + error.message);
            }
        }
        
        async function deleteSite(siteId, siteName) {
            if (!confirm(`Delete site "${siteName}"?`)) return;
            
            try {
                const response = await fetch(`/api/systems/${systemId}/sites/${siteId}`, { method: 'DELETE' });
                if (response.ok) {
                    await loadSystem();
                } else {
                    alert('Failed to delete site');
                }
            } catch (error) {
                alert('Error: ' + error.message);
            }
        }
        
        async function addTalkgroup() {
            const decimal = prompt('Enter talkgroup decimal ID:');
            if (!decimal) return;
            
            const name = prompt('Enter talkgroup name:');
            if (!name) return;
            
            try {
                const response = await fetch(`/api/systems/${systemId}/talkgroups`, {
                    method: 'POST',
                    headers: { 'Content-Type': 'application/json' },
                    body: JSON.stringify({
                        tg_decimal: parseInt(decimal),
                        tg_name: name
                    })
                });
                
                if (response.ok) {
                    await loadSystem();
                } else {
                    alert('Failed to add talkgroup');
                }
            } catch (error) {
                alert('Error: ' + error.message);
            }
        }
        
        async function editTalkgroup(tgId, decimal, name) {
            const newName = prompt('Enter new talkgroup name:', name);
            if (!newName || newName === name) return;
            
            try {
                const response = await fetch(`/api/systems/${systemId}/talkgroups/${tgId}`, {
                    method: 'PUT',
                    headers: { 'Content-Type': 'application/json' },
                    body: JSON.stringify({ tg_name: newName })
                });
                
                if (response.ok) {
                    await loadSystem();
                } else {
                    alert('Failed to update talkgroup');
                }
            } catch (error) {
                alert('Error: ' + error.message);
            }
        }
        
        async function deleteTalkgroup(tgId) {
            if (!confirm('Delete this talkgroup?')) return;
            
            try {
                const response = await fetch(`/api/systems/${systemId}/talkgroups/${tgId}`, { method: 'DELETE' });
                if (response.ok) {
                    await loadSystem();
                } else {
                    alert('Failed to delete talkgroup');
                }
            } catch (error) {
                alert('Error: ' + error.message);
            }
        }
        
        loadSystem();
    </script>
</body>
</html>
''';
  }

  // Locked Sites Handlers
  Future<Response> _getLockedSitesHandler() async {
    try {
      final systems = await _dbService.getSystems();
      final lockedSites = <Map<String, dynamic>>[];
      
      // Load locked sites directly from SharedPreferences
      final prefs = await SharedPreferences.getInstance();
      final lockedKeys = prefs.getStringList('locked_sites') ?? [];
      final lockedSet = lockedKeys.toSet();
      
      developer.log('Locked site keys from prefs: $lockedKeys');

      for (final system in systems) {
        final sites = await _dbService.getSitesBySystem(system['system_id'] as int);
        for (final site in sites) {
          final systemId = system['system_id'] as int;
          final siteId = site['site_id'] as int;
          final siteKey = '${systemId}_$siteId';
          
          if (lockedSet.contains(siteKey)) {
            lockedSites.add({
              'system_id': systemId,
              'system_name': system['system_name'],
              'site_id': siteId,
              'site_name': site['site_name'],
            });
          }
        }
      }

      return Response.ok(
        jsonEncode({'locked_sites': lockedSites}),
        headers: {'Content-Type': 'application/json'},
      );
    } catch (e) {
      developer.log('Error getting locked sites: $e');
      return Response.ok(
        jsonEncode({'locked_sites': [], 'warning': e.toString()}),
        headers: {'Content-Type': 'application/json'},
      );
    }
  }

  Future<Response> _toggleSiteLockHandler(Request request) async {
    try {
      final body = jsonDecode(await request.readAsString());
      final systemId = body['system_id'] as int?;
      final siteId = body['site_id'] as int?;

      if (systemId == null || siteId == null) {
        return Response.ok(
          jsonEncode({'error': 'system_id and site_id required'}),
          headers: {'Content-Type': 'application/json'},
        );
      }

      // Load from SharedPreferences, toggle, and save back
      final prefs = await SharedPreferences.getInstance();
      final lockedKeys = prefs.getStringList('locked_sites') ?? [];
      final lockedSet = lockedKeys.toSet();
      final siteKey = '${systemId}_$siteId';
      
      if (lockedSet.contains(siteKey)) {
        lockedSet.remove(siteKey);
        developer.log('Web unlocked site: $siteKey');
      } else {
        lockedSet.add(siteKey);
        developer.log('Web locked site: $siteKey');
      }
      
      await prefs.setStringList('locked_sites', lockedSet.toList());
      
      // Also update scanning service if available
      if (_scanningService != null) {
        await _scanningService!.loadLockedSites(); // Reload from prefs
      }

      return Response.ok(
        jsonEncode({'success': true}),
        headers: {'Content-Type': 'application/json'},
      );
    } catch (e) {
      developer.log('Error toggling site lock: $e');
      return Response.ok(
        jsonEncode({'error': e.toString()}),
        headers: {'Content-Type': 'application/json'},
      );
    }
  }

  String _getLockedSitesPage() {
    return r'''
<!DOCTYPE html>
<html lang="en">
<head>
    <meta charset="UTF-8">
    <meta name="viewport" content="width=device-width, initial-scale=1.0">
    <title>Locked Sites - Pocket25</title>
    <style>
        * {
            margin: 0;
            padding: 0;
            box-sizing: border-box;
        }
        
        body {
            font-family: -apple-system, BlinkMacSystemFont, 'Segoe UI', Roboto, Oxygen, Ubuntu, Cantarell, sans-serif;
            background: linear-gradient(135deg, #1a1a2e 0%, #16213e 100%);
            color: #e0e0e0;
            min-height: 100vh;
            padding: 20px;
        }
        
        .container {
            max-width: 1200px;
            margin: 0 auto;
        }
        
        header {
            text-align: center;
            padding: 40px 20px;
            background: rgba(255, 255, 255, 0.05);
            border-radius: 15px;
            margin-bottom: 30px;
            backdrop-filter: blur(10px);
        }
        
        h1 {
            font-size: 2.5em;
            margin-bottom: 10px;
            background: linear-gradient(45deg, #667eea 0%, #764ba2 100%);
            -webkit-background-clip: text;
            -webkit-text-fill-color: transparent;
            background-clip: text;
        }
        
        .subtitle {
            color: #a0a0a0;
            font-size: 1.1em;
        }
        
        .card {
            background: rgba(255, 255, 255, 0.05);
            border-radius: 15px;
            padding: 30px;
            margin-bottom: 20px;
            backdrop-filter: blur(10px);
            border: 1px solid rgba(255, 255, 255, 0.1);
        }
        
        h2 {
            margin-bottom: 20px;
            color: #667eea;
        }
        
        button {
            background: linear-gradient(45deg, #667eea 0%, #764ba2 100%);
            color: white;
            padding: 12px 30px;
            border: none;
            border-radius: 8px;
            font-size: 1em;
            font-weight: 600;
            cursor: pointer;
            transition: all 0.3s ease;
            margin-right: 10px;
        }
        
        button:hover {
            transform: translateY(-2px);
            box-shadow: 0 5px 15px rgba(102, 126, 234, 0.4);
        }
        
        button.small {
            padding: 8px 15px;
            font-size: 0.85em;
        }
        
        button.danger {
            background: linear-gradient(45deg, #e53935 0%, #d32f2f 100%);
        }
        
        button.success {
            background: linear-gradient(45deg, #43a047 0%, #388e3c 100%);
        }
        
        .nav-buttons {
            display: flex;
            gap: 10px;
            justify-content: center;
            margin-top: 20px;
            flex-wrap: wrap;
        }
        
        .info-box {
            background: rgba(33, 150, 243, 0.2);
            border: 1px solid rgba(33, 150, 243, 0.5);
            padding: 15px;
            border-radius: 8px;
            margin-bottom: 20px;
            color: #64b5f6;
        }
        
        .site-grid {
            display: grid;
            gap: 15px;
        }
        
        .site-item {
            padding: 20px;
            background: rgba(0, 0, 0, 0.3);
            border-radius: 8px;
            border: 1px solid rgba(255, 255, 255, 0.1);
            display: flex;
            justify-content: space-between;
            align-items: center;
        }
        
        .site-item.locked {
            border-left: 4px solid #e53935;
        }
        
        .site-item.unlocked {
            border-left: 4px solid #43a047;
        }
        
        .site-info h3 {
            color: #667eea;
            margin-bottom: 5px;
        }
        
        .site-item.locked .site-info h3 {
            color: #e57373;
        }
        
        .site-details {
            color: #b0b0b0;
            font-size: 0.9em;
        }
        
        .empty-message {
            text-align: center;
            color: #808080;
            padding: 40px;
            font-style: italic;
        }
        
        .section-divider {
            margin: 30px 0 20px 0;
            padding-top: 20px;
            border-top: 1px solid rgba(255, 255, 255, 0.1);
        }
    </style>
</head>
<body>
    <div class="container">
        <header>
            <h1>🔒 Locked Sites</h1>
            <p class="subtitle">Manage which sites GPS hopping will skip</p>
            <div class="nav-buttons">
                <button onclick="window.location.href='/'">🏠 Home</button>
                <button onclick="window.location.href='/manage'">⚙️ Manage Systems</button>
                <button onclick="window.location.href='/create'">➕ Create System</button>
                <button onclick="location.reload()">🔄 Refresh</button>
            </div>
        </header>
        
        <div class="card">
            <div class="info-box">
                <strong>About Site Locking:</strong> When GPS hopping is enabled, locked sites will be skipped during automatic site switching. You can still manually tune to locked sites, but the scanner won't auto-switch to them based on GPS location.
            </div>
            
            <div id="lockedSection">
                <h2>🔒 Locked Sites</h2>
                <div id="lockedSitesGrid" class="site-grid">
                    <p class="empty-message">Loading...</p>
                </div>
            </div>
            
            <div class="section-divider">
                <h2>🔓 Unlocked Sites</h2>
                <div id="unlockedSitesGrid" class="site-grid">
                    <p class="empty-message">Loading...</p>
                </div>
            </div>
        </div>
    </div>

    <script>
        // Show stored text as plain text, never as HTML or script.
        function esc(v) {
            return String(v ?? '').replace(/[&<>"'`]/g, c => ({'&':'&amp;','<':'&lt;','>':'&gt;','"':'&quot;',"'":'&#39;','`':'&#96;'}[c]));
        }
        // A value passed as a JavaScript string argument inside an onclick="..." attribute.
        function jsArg(v) { return esc(JSON.stringify(String(v ?? ''))); }
        // If the session has ended (server restarted with a new PIN), go back to the PIN page.
        if (!window.__p25fetch) {
            window.__p25fetch = window.fetch.bind(window);
            window.fetch = async (...args) => {
                const r = await window.__p25fetch(...args);
                if (r.status === 401) { window.location.href = '/login'; }
                return r;
            };
        }
        let allSites = [];
        let lockedSiteKeys = new Set();

        async function loadSites() {
            try {
                const systemsResp = await fetch('/api/systems');
                if (!systemsResp.ok) throw new Error('Failed to load systems');
                const systemsData = await systemsResp.json();
                const systems = Array.isArray(systemsData) ? systemsData : (systemsData.systems || []);
                
                const lockedResp = await fetch('/api/locked-sites');
                if (!lockedResp.ok) throw new Error('Failed to load locked sites');
                const lockedData = await lockedResp.json();
                
                if (lockedData.error) throw new Error(lockedData.error);
                
                lockedSiteKeys.clear();
                if (lockedData && lockedData.locked_sites) {
                    lockedData.locked_sites.forEach(site => {
                        lockedSiteKeys.add(`${site.system_id}_${site.site_id}`);
                    });
                }

                allSites = [];
                for (const system of systems) {
                    const sites = system.sites || [];
                    sites.forEach(site => {
                        allSites.push({
                            system_id: system.system_id,
                            system_name: system.system_name,
                            site_id: site.site_id,
                            site_name: site.site_name
                        });
                    });
                }

                renderSites();
            } catch (error) {
                console.error('Error loading sites:', error);
                document.getElementById('lockedSitesGrid').innerHTML = 
                    `<p class="empty-message" style="color: #e57373;">Error: ${esc(error.message)}</p>`;
                document.getElementById('unlockedSitesGrid').innerHTML = '';
            }
        }

        function renderSites() {
            const lockedGrid = document.getElementById('lockedSitesGrid');
            const unlockedGrid = document.getElementById('unlockedSitesGrid');
            
            const lockedSites = allSites.filter(s => lockedSiteKeys.has(`${s.system_id}_${s.site_id}`));
            const unlockedSites = allSites.filter(s => !lockedSiteKeys.has(`${s.system_id}_${s.site_id}`));
            
            if (lockedSites.length === 0) {
                lockedGrid.innerHTML = '<p class="empty-message">No locked sites</p>';
            } else {
                lockedGrid.innerHTML = lockedSites.map(site => renderSiteCard(site, true)).join('');
            }
            
            if (unlockedSites.length === 0) {
                unlockedGrid.innerHTML = '<p class="empty-message">No unlocked sites</p>';
            } else {
                unlockedGrid.innerHTML = unlockedSites.map(site => renderSiteCard(site, false)).join('');
            }
        }
        
        function renderSiteCard(site, isLocked) {
            return `
                <div class="site-item ${isLocked ? 'locked' : 'unlocked'}">
                    <div class="site-info">
                        <h3>${isLocked ? '🔒' : '🔓'} ${esc(site.site_name)}</h3>
                        <div class="site-details">
                            System: ${esc(site.system_name)} • Site ID: ${esc(site.site_id)}
                        </div>
                    </div>
                    <button class="small ${isLocked ? 'success' : 'danger'}" 
                            onclick="toggleSiteLock(${Number(site.system_id)}, ${Number(site.site_id)})">
                        ${isLocked ? '🔓 Unlock' : '🔒 Lock'}
                    </button>
                </div>
            `;
        }

        async function toggleSiteLock(systemId, siteId) {
            try {
                const response = await fetch('/api/locked-sites/toggle', {
                    method: 'POST',
                    headers: { 'Content-Type': 'application/json' },
                    body: JSON.stringify({ system_id: systemId, site_id: siteId })
                });

                const data = await response.json();
                
                if (data.error) {
                    alert(data.error);
                    return;
                }
                
                if (data.success) {
                    await loadSites();
                } else {
                    alert('Failed to toggle site lock');
                }
            } catch (error) {
                alert('Error: ' + error.message);
            }
        }

        loadSites();
    </script>
</body>
</html>
''';
  }
}
