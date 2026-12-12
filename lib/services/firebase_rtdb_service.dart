import 'dart:async';
import 'dart:convert';
import 'dart:math';

import 'package:http/http.dart' as http;

import '../config/firebase_config.dart';

/// Firebase Realtime Database SSE (Server-Sent Events) olayı.
class FirebaseSseEvent {
  final String event;
  final String path;
  final dynamic data;

  const FirebaseSseEvent({
    required this.event,
    required this.path,
    this.data,
  });

  bool get isPut => event == 'put';
  bool get isPatch => event == 'patch';

  @override
  String toString() => 'FirebaseSseEvent(event: $event, path: $path, data: $data)';
}

/// Hem Windows hem Android'de aynı kodla çalışan,
/// `http` tabanlı Firebase Realtime Database REST + SSE servisi.
class FirebaseRtdbService {
  FirebaseRtdbService({
    String? baseUrl,
    String? authToken,
    http.Client? client,
  })  : _baseUrl = _normalizeBaseUrl(baseUrl ?? FirebaseConfig.databaseUrl),
        _authToken = authToken ?? FirebaseConfig.authToken,
        _client = client ?? http.Client();

  final String _baseUrl;
  final String? _authToken;
  final http.Client _client;
  final List<_SseSubscription> _activeStreams = [];
  bool _disposed = false;

  static String _normalizeBaseUrl(String url) {
    final trimmed = url.trim();
    return trimmed.endsWith('/')
        ? trimmed.substring(0, trimmed.length - 1)
        : trimmed;
  }

  Uri _buildUri(String path, {Map<String, String>? extraQuery}) {
    final cleanPath = path.startsWith('/') ? path.substring(1) : path;
    final query = <String, String>{
      if (_authToken != null && _authToken.isNotEmpty) 'auth': _authToken,
      ...?extraQuery,
    };
    return Uri.parse('$_baseUrl/$cleanPath.json').replace(
      queryParameters: query.isEmpty ? null : query,
    );
  }

  void _ensureNotDisposed() {
    if (_disposed) {
      throw StateError('FirebaseRtdbService kapatıldı.');
    }
  }

  /// Belirtilen yoldaki veriyi okur (REST GET).
  Future<dynamic> get(String path) async {
    _ensureNotDisposed();
    final response = await _client.get(_buildUri(path));
    _throwIfHttpError(response, 'GET', path);
    return jsonDecode(response.body);
  }

  /// Belirtilen yola veri yazar / üzerine yazar (REST PUT).
  Future<void> set(String path, dynamic data) async {
    _ensureNotDisposed();
    final response = await _client.put(
      _buildUri(path),
      headers: const {'Content-Type': 'application/json'},
      body: jsonEncode(data),
    );
    _throwIfHttpError(response, 'PUT', path);
  }

  /// Belirtilen yoldaki alanları kısmi olarak günceller (REST PATCH).
  Future<void> patch(String path, Map<String, dynamic> data) async {
    _ensureNotDisposed();
    final response = await _client.patch(
      _buildUri(path),
      headers: const {'Content-Type': 'application/json'},
      body: jsonEncode(data),
    );
    _throwIfHttpError(response, 'PATCH', path);
  }

  /// Belirtilen yolun altına benzersiz anahtarla yeni kayıt ekler (REST POST).
  /// Firebase'in ürettiği `name` anahtarını döndürür.
  Future<String> push(String path, dynamic data) async {
    _ensureNotDisposed();
    final response = await _client.post(
      _buildUri(path),
      headers: const {'Content-Type': 'application/json'},
      body: jsonEncode(data),
    );
    _throwIfHttpError(response, 'POST', path);
    final decoded = jsonDecode(response.body) as Map<String, dynamic>;
    return decoded['name'] as String;
  }

  /// Belirtilen yoldaki veriyi siler (REST DELETE).
  Future<void> delete(String path) async {
    _ensureNotDisposed();
    final response = await _client.delete(_buildUri(path));
    _throwIfHttpError(response, 'DELETE', path);
  }

  /// Belirtilen yolu SSE üzerinden gerçek zamanlı dinler.
  ///
  /// - `keep-alive` olaylarını yoksayar.
  /// - Akış koparsa üstel geri çekilme (exponential backoff) ile otomatik yeniden bağlanır.
  /// - Dinleyici iptal edildiğinde HTTP akışını temiz şekilde kapatır.
  Stream<FirebaseSseEvent> listen(
    String path, {
    Duration initialReconnectDelay = const Duration(seconds: 1),
    Duration maxReconnectDelay = const Duration(seconds: 15),
  }) {
    _ensureNotDisposed();

    late final _SseSubscription sub;
    final controller = StreamController<FirebaseSseEvent>(
      onCancel: () async {
        sub.cancel();
        _activeStreams.remove(sub);
      },
    );

    sub = _SseSubscription(
      uri: _buildUri(path),
      controller: controller,
      initialReconnectDelay: initialReconnectDelay,
      maxReconnectDelay: maxReconnectDelay,
    );
    _activeStreams.add(sub);
    unawaited(sub.start());

    return controller.stream;
  }

  void _throwIfHttpError(http.Response response, String method, String path) {
    if (response.statusCode < 200 || response.statusCode >= 300) {
      throw FirebaseRtdbException(
        method: method,
        path: path,
        statusCode: response.statusCode,
        body: response.body,
      );
    }
  }

  /// Tüm aktif SSE dinlemelerini ve HTTP istemcisini kapatır.
  void dispose() {
    if (_disposed) return;
    _disposed = true;
    for (final sub in List<_SseSubscription>.from(_activeStreams)) {
      sub.cancel();
    }
    _activeStreams.clear();
    _client.close();
  }
}

class _SseSubscription {
  _SseSubscription({
    required this.uri,
    required this.controller,
    required this.initialReconnectDelay,
    required this.maxReconnectDelay,
  });

  final Uri uri;
  final StreamController<FirebaseSseEvent> controller;
  final Duration initialReconnectDelay;
  final Duration maxReconnectDelay;

  bool _cancelled = false;
  http.Client? _streamClient;
  int _attempt = 0;

  Future<void> start() async {
    while (!_cancelled && !controller.isClosed) {
      try {
        await _connectOnce();
      } catch (error, stackTrace) {
        if (_cancelled || controller.isClosed) break;
        if (!controller.isClosed) {
          controller.addError(error, stackTrace);
        }
      }

      if (_cancelled || controller.isClosed) break;

      final delay = _nextBackoffDelay();
      _attempt++;
      await Future<void>.delayed(delay);
    }
  }

  Future<void> _connectOnce() async {
    final client = http.Client();
    _streamClient = client;

    try {
      final request = http.Request('GET', uri)
        ..headers['Accept'] = 'text/event-stream'
        ..headers['Cache-Control'] = 'no-cache';

      final response = await client.send(request);
      if (response.statusCode < 200 || response.statusCode >= 300) {
        throw FirebaseRtdbException(
          method: 'SSE',
          path: uri.path,
          statusCode: response.statusCode,
          body: await response.stream.bytesToString(),
        );
      }

      // Bağlantı kurulduğunda backoff sayacını sıfırla.
      _attempt = 0;

      String? currentEvent;
      final dataBuffer = StringBuffer();

      await for (final line in response.stream
          .transform(utf8.decoder)
          .transform(const LineSplitter())) {
        if (_cancelled || controller.isClosed) return;

        // Boş satır SSE olay bloğunun sonunu işaret eder.
        if (line.isEmpty) {
          _dispatchEvent(currentEvent, dataBuffer.toString());
          currentEvent = null;
          dataBuffer.clear();
          continue;
        }

        if (line.startsWith('event:')) {
          currentEvent = line.substring(6).trim();
        } else if (line.startsWith('data:')) {
          if (dataBuffer.isNotEmpty) {
            dataBuffer.writeln();
          }
          dataBuffer.write(line.substring(5).trim());
        }
      }
    } finally {
      client.close();
      if (identical(_streamClient, client)) {
        _streamClient = null;
      }
    }
  }

  void _dispatchEvent(String? eventName, String rawData) {
    if (eventName == null || eventName.isEmpty) return;

    // keep-alive olaylarını yoksay.
    if (eventName == 'keep-alive') return;

    if (eventName == 'cancel' || eventName == 'auth_revoked') {
      if (!controller.isClosed) {
        controller.addError(
          FirebaseRtdbException(
            method: 'SSE',
            path: uri.path,
            statusCode: eventName == 'auth_revoked' ? 401 : 403,
            body: 'SSE olayı: $eventName ($rawData)',
          ),
        );
      }
      return;
    }

    if (rawData.isEmpty) return;

    final decoded = jsonDecode(rawData);
    if (decoded is Map<String, dynamic>) {
      final path = decoded['path'] as String? ?? '/';
      if (!controller.isClosed) {
        controller.add(
          FirebaseSseEvent(
            event: eventName,
            path: path,
            data: decoded['data'],
          ),
        );
      }
    }
  }

  Duration _nextBackoffDelay() {
    final factor = pow(2, min(_attempt, 6)).toInt();
    final ms = min(
      initialReconnectDelay.inMilliseconds * factor,
      maxReconnectDelay.inMilliseconds,
    );
    return Duration(milliseconds: ms);
  }

  void cancel() {
    _cancelled = true;
    _streamClient?.close();
    _streamClient = null;
  }
}

/// Firebase REST / SSE isteklerinde oluşan hata.
class FirebaseRtdbException implements Exception {
  const FirebaseRtdbException({
    required this.method,
    required this.path,
    required this.statusCode,
    required this.body,
  });

  final String method;
  final String path;
  final int statusCode;
  final String body;

  @override
  String toString() =>
      'FirebaseRtdbException($method $path -> HTTP $statusCode): $body';
}
