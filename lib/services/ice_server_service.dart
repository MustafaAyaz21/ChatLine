import 'dart:convert';

import 'package:http/http.dart' as http;

import '../config/ice_config.dart';

/// `flutter_webrtc` için Google STUN + Cloudflare Realtime TURN
/// ICE sunucu listesini üreten ve önbelleğe alan servis.
class IceServerService {
  IceServerService({
    http.Client? client,
    String? workerUrl,
    String? turnKeyId,
    String? turnApiToken,
    int? ttlSeconds,
  })  : _client = client ?? http.Client(),
        _workerUrl = workerUrl ?? IceConfig.cloudflareWorkerUrl,
        _turnKeyId = turnKeyId ?? IceConfig.cloudflareTurnKeyId,
        _turnApiToken = turnApiToken ?? IceConfig.cloudflareTurnApiToken,
        _ttlSeconds = ttlSeconds ?? IceConfig.turnCredentialTtlSeconds;

  final http.Client _client;
  final String _workerUrl;
  final String _turnKeyId;
  final String _turnApiToken;
  final int _ttlSeconds;

  List<Map<String, dynamic>>? _cachedServers;
  DateTime? _cacheExpiresAt;

  /// Yalnızca Google STUN içeren temel ICE yapılandırması.
  List<Map<String, dynamic>> get stunOnlyServers => [
        {'urls': IceConfig.googleStunUrls},
      ];

  bool get _hasWorker => _workerUrl.startsWith('https://');

  bool get _hasDirectCredentials =>
      _turnKeyId.isNotEmpty &&
      _turnApiToken.isNotEmpty &&
      !_turnKeyId.contains('BURAYA-TURN-KEY-ID') &&
      !_turnApiToken.contains('BURAYA-TURN-API-TOKEN');

  /// `RTCPeerConnection` yapılandırmasında doğrudan kullanılabilecek
  /// `iceServers` listesini döndürür.
  ///
  /// Cloudflare yapılandırılmamışsa veya istek başarısız olursa
  /// otomatik olarak yalnızca Google STUN listesine düşer.
  Future<List<Map<String, dynamic>>> getIceServers({
    bool forceRefresh = false,
  }) async {
    if (!forceRefresh &&
        _cachedServers != null &&
        _cacheExpiresAt != null &&
        DateTime.now().isBefore(_cacheExpiresAt!)) {
      return _cachedServers!;
    }

    final servers = <Map<String, dynamic>>[...stunOnlyServers];

    if (_hasWorker || _hasDirectCredentials) {
      try {
        final turnServers = await _fetchCloudflareTurnServers();
        if (turnServers.isNotEmpty) {
          servers.addAll(turnServers);
          // Süre dolmadan 5 dakika önce yenilenmesi için önbelleğe al.
          final cacheDuration = _ttlSeconds > 600
              ? Duration(seconds: _ttlSeconds - 300)
              : Duration(seconds: (_ttlSeconds ~/ 2).clamp(10, 300));
          _cachedServers = servers;
          _cacheExpiresAt = DateTime.now().add(cacheDuration);
        }
      } catch (_) {
        // Ağ veya API hatasında Google STUN ile devam et.
        return stunOnlyServers;
      }
    }

    return servers;
  }

  /// `createPeerConnection(...)` için hazır configuration map'i döndürür.
  Future<Map<String, dynamic>> buildRtcConfiguration({
    bool forceRefresh = false,
  }) async {
    final iceServers = await getIceServers(forceRefresh: forceRefresh);
    return {
      'iceServers': iceServers,
      'sdpSemantics': 'unified-plan',
    };
  }

  Future<List<Map<String, dynamic>>> _fetchCloudflareTurnServers() async {
    final Uri uri;
    final Map<String, String> headers;

    if (_hasWorker) {
      uri = Uri.parse(_workerUrl);
      headers = const {'Content-Type': 'application/json'};
    } else {
      uri = Uri.parse(
        'https://rtc.live.cloudflare.com/v1/turn/keys/$_turnKeyId/credentials/generate',
      );
      headers = {
        'Authorization': 'Bearer $_turnApiToken',
        'Content-Type': 'application/json',
      };
    }

    final response = await _client
        .post(
          uri,
          headers: headers,
          body: jsonEncode({'ttl': _ttlSeconds}),
        )
        .timeout(const Duration(seconds: 8));

    if (response.statusCode < 200 || response.statusCode >= 300) {
      throw IceServerException(
        statusCode: response.statusCode,
        body: response.body,
      );
    }

    final decoded = jsonDecode(response.body) as Map<String, dynamic>;
    final rawIceServers = decoded['iceServers'];

    if (rawIceServers is Map<String, dynamic>) {
      return [rawIceServers];
    }
    if (rawIceServers is List) {
      return rawIceServers
          .whereType<Map<String, dynamic>>()
          .toList(growable: false);
    }

    return const [];
  }

  void clearCache() {
    _cachedServers = null;
    _cacheExpiresAt = null;
  }

  void dispose() {
    _client.close();
  }
}

/// Cloudflare TURN kimlik bilgisi alınamadığında fırlatılan hata.
class IceServerException implements Exception {
  const IceServerException({
    required this.statusCode,
    required this.body,
  });

  final int statusCode;
  final String body;

  @override
  String toString() => 'IceServerException(HTTP $statusCode): $body';
}
