import 'dart:async';

import 'firebase_rtdb_service.dart';

/// Birlikte İzle (Watch Party) video kaynağı türü.
enum WatchPartyVideoType {
  youtube,
  direct,
}

/// Firebase RTDB üzerinden senkronize edilen ortak izleme durumu.
class WatchPartyState {
  const WatchPartyState({
    required this.active,
    required this.url,
    required this.videoType,
    required this.isPlaying,
    required this.positionMs,
    required this.updatedAt,
    required this.updatedBy,
  });

  final bool active;
  final String url;
  final WatchPartyVideoType videoType;
  final bool isPlaying;
  final int positionMs;
  final int updatedAt;
  final String updatedBy;

  static const empty = WatchPartyState(
    active: false,
    url: '',
    videoType: WatchPartyVideoType.direct,
    isPlaying: false,
    positionMs: 0,
    updatedAt: 0,
    updatedBy: '',
  );

  /// YouTube linkinden 11 karakterlik video ID'sini çıkarır; değilse `null` döner.
  static String? parseYouTubeId(String rawUrl) {
    final uri = Uri.tryParse(rawUrl.trim());
    if (uri == null) return null;

    final host = uri.host.toLowerCase();
    if (host.contains('youtu.be')) {
      final segments = uri.pathSegments;
      if (segments.isNotEmpty && segments.first.isNotEmpty) {
        return segments.first;
      }
    }

    if (host.contains('youtube.com')) {
      final vParam = uri.queryParameters['v'];
      if (vParam != null && vParam.isNotEmpty) return vParam;

      final segments = uri.pathSegments;
      if (segments.length >= 2 &&
          (segments.first == 'embed' ||
              segments.first == 'shorts' ||
              segments.first == 'live')) {
        return segments[1];
      }
    }

    return null;
  }

  factory WatchPartyState.fromMap(Map<dynamic, dynamic> map) {
    final rawType = map['videoType'] as String? ?? 'direct';
    final rawUrl = (map['url'] as String? ?? '').trim();
    final detectedType = rawType == 'youtube' || parseYouTubeId(rawUrl) != null
        ? WatchPartyVideoType.youtube
        : WatchPartyVideoType.direct;

    return WatchPartyState(
      active: map['active'] as bool? ?? false,
      url: rawUrl,
      videoType: detectedType,
      isPlaying: map['isPlaying'] as bool? ?? false,
      positionMs: (map['positionMs'] is num)
          ? (map['positionMs'] as num).round()
          : 0,
      updatedAt: (map['updatedAt'] is num)
          ? (map['updatedAt'] as num).round()
          : 0,
      updatedBy: map['updatedBy'] as String? ?? '',
    );
  }

  Map<String, dynamic> toMap() => {
        'active': active,
        'url': url,
        'videoType': videoType == WatchPartyVideoType.youtube
            ? 'youtube'
            : 'direct',
        'isPlaying': isPlaying,
        'positionMs': positionMs,
        'updatedAt': updatedAt,
        'updatedBy': updatedBy,
      };
}

/// `rooms/{roomCode}/watchParty` yolunu Firebase RTDB REST + SSE ile eşitleyen servis.
class WatchPartyService {
  WatchPartyService({
    required this.roomCode,
    required this.localPeerId,
    required this._rtdb,
    this.onRemoteStateChanged,
  });

  final String roomCode;
  final String localPeerId;
  final FirebaseRtdbService _rtdb;
  final void Function(WatchPartyState state)? onRemoteStateChanged;

  StreamSubscription<FirebaseSseEvent>? _sub;
  WatchPartyState _state = WatchPartyState.empty;
  bool _disposed = false;

  String get _path => 'rooms/$roomCode/watchParty';
  WatchPartyState get state => _state;

  void startListening() {
    if (_sub != null || _disposed) return;

    _sub = _rtdb.listen(_path).listen(
      (event) {
        if (_disposed) return;
        _applyEvent(event);
      },
      onError: (_) {},
    );
  }

  void _applyEvent(FirebaseSseEvent event) {
    final data = event.data;
    if (event.path == '/' && data == null) {
      _state = WatchPartyState.empty;
      onRemoteStateChanged?.call(_state);
      return;
    }

    if (event.path == '/' && data is Map) {
      final next = WatchPartyState.fromMap(data);
      _state = next;
      if (next.updatedBy != localPeerId) {
        onRemoteStateChanged?.call(next);
      }
      return;
    }

    if (event.isPut || event.isPatch) {
      final field = event.path.replaceFirst('/', '');
      if (field.isEmpty) return;

      final current = _state.toMap();
      if (data is Map && event.isPatch && event.path == '/') {
        data.forEach((k, v) => current[k.toString()] = v);
      } else {
        current[field] = data;
      }

      final next = WatchPartyState.fromMap(current);
      _state = next;
      if (next.updatedBy != localPeerId) {
        onRemoteStateChanged?.call(next);
      }
    }
  }

  /// Yeni video linkini açar ve karşı tarafa bildirir.
  Future<void> openUrl(String rawUrl) async {
    final trimmed = rawUrl.trim();
    if (trimmed.isEmpty) return;

    final type = WatchPartyState.parseYouTubeId(trimmed) != null
        ? WatchPartyVideoType.youtube
        : WatchPartyVideoType.direct;

    final next = WatchPartyState(
      active: true,
      url: trimmed,
      videoType: type,
      isPlaying: true,
      positionMs: 0,
      updatedAt: DateTime.now().millisecondsSinceEpoch,
      updatedBy: localPeerId,
    );
    _state = next;
    await _rtdb.set(_path, next.toMap());
  }

  /// Oynat / durdur komutunu saniyesiyle karşı tarafa gönderir.
  Future<void> syncPlayPause({
    required bool isPlaying,
    required int positionMs,
  }) async {
    final now = DateTime.now().millisecondsSinceEpoch;
    _state = WatchPartyState(
      active: _state.active,
      url: _state.url,
      videoType: _state.videoType,
      isPlaying: isPlaying,
      positionMs: positionMs,
      updatedAt: now,
      updatedBy: localPeerId,
    );
    try {
      await _rtdb.patch(_path, {
        'isPlaying': isPlaying,
        'positionMs': positionMs,
        'updatedAt': now,
        'updatedBy': localPeerId,
      });
    } catch (_) {}
  }

  /// İleri/geri sarma konumunu karşı tarafa gönderir.
  Future<void> syncSeek(int positionMs) async {
    final now = DateTime.now().millisecondsSinceEpoch;
    _state = WatchPartyState(
      active: _state.active,
      url: _state.url,
      videoType: _state.videoType,
      isPlaying: _state.isPlaying,
      positionMs: positionMs,
      updatedAt: now,
      updatedBy: localPeerId,
    );
    try {
      await _rtdb.patch(_path, {
        'positionMs': positionMs,
        'updatedAt': now,
        'updatedBy': localPeerId,
      });
    } catch (_) {}
  }

  /// Ortak izleme oturumunu kapatır.
  Future<void> closeParty() async {
    _state = WatchPartyState.empty;
    try {
      await _rtdb.set(_path, {
        'active': false,
        'url': '',
        'isPlaying': false,
        'positionMs': 0,
        'updatedAt': DateTime.now().millisecondsSinceEpoch,
        'updatedBy': localPeerId,
      });
    } catch (_) {}
  }

  Future<void> dispose() async {
    if (_disposed) return;
    _disposed = true;
    await _sub?.cancel();
    _sub = null;
  }
}
