import 'dart:async';

import 'package:media_kit/media_kit.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'firebase_rtdb_service.dart';

/// Ortak çalma sırasındaki tek bir parça veya radyo akışı.
class MusicTrack {
  const MusicTrack({
    required this.id,
    required this.title,
    required this.url,
    required this.addedBy,
  });

  final String id;
  final String title;
  final String url;
  final String addedBy;

  Map<String, dynamic> toMap() => {
        'id': id,
        'title': title,
        'url': url,
        'addedBy': addedBy,
      };

  factory MusicTrack.fromMap(Map<dynamic, dynamic> map) {
    final url = (map['url'] as String? ?? '').trim();
    final rawTitle = (map['title'] as String? ?? '').trim();
    return MusicTrack(
      id: map['id'] as String? ?? '',
      title: rawTitle.isNotEmpty ? rawTitle : _deriveTitleFromUrl(url),
      url: url,
      addedBy: (map['addedBy'] as String? ?? 'Misafir').trim(),
    );
  }

  static String _deriveTitleFromUrl(String url) {
    final uri = Uri.tryParse(url);
    if (uri != null && uri.pathSegments.isNotEmpty) {
      final last = uri.pathSegments.last;
      if (last.isNotEmpty) return last;
    }
    return 'Ses parçası';
  }
}

/// Firebase RTDB üzerinden senkronize edilen Müzik Botu durumu.
class MusicBotState {
  const MusicBotState({
    required this.isPlaying,
    required this.currentIndex,
    required this.positionMs,
    required this.updatedAt,
    required this.updatedBy,
    required this.queue,
  });

  final bool isPlaying;
  final int currentIndex;
  final int positionMs;
  final int updatedAt;
  final String updatedBy;
  final List<MusicTrack> queue;

  static const empty = MusicBotState(
    isPlaying: false,
    currentIndex: 0,
    positionMs: 0,
    updatedAt: 0,
    updatedBy: '',
    queue: [],
  );

  MusicTrack? get currentTrack {
    if (queue.isEmpty) return null;
    final idx = currentIndex.clamp(0, queue.length - 1);
    return queue[idx];
  }

  factory MusicBotState.fromMap(Map<dynamic, dynamic> map) {
    final rawQueue = map['queue'];
    final tracks = <MusicTrack>[];
    if (rawQueue is List) {
      for (final item in rawQueue) {
        if (item is Map) tracks.add(MusicTrack.fromMap(item));
      }
    } else if (rawQueue is Map) {
      for (final item in rawQueue.values) {
        if (item is Map) tracks.add(MusicTrack.fromMap(item));
      }
    }

    return MusicBotState(
      isPlaying: map['isPlaying'] as bool? ?? false,
      currentIndex: (map['currentIndex'] is num)
          ? (map['currentIndex'] as num).round()
          : 0,
      positionMs: (map['positionMs'] is num)
          ? (map['positionMs'] as num).round()
          : 0,
      updatedAt: (map['updatedAt'] is num)
          ? (map['updatedAt'] as num).round()
          : 0,
      updatedBy: map['updatedBy'] as String? ?? '',
      queue: tracks,
    );
  }

  Map<String, dynamic> toMap() => {
        'isPlaying': isPlaying,
        'currentIndex': currentIndex,
        'positionMs': positionMs,
        'updatedAt': updatedAt,
        'updatedBy': updatedBy,
        'queue': queue.map((t) => t.toMap()).toList(),
      };
}

/// Uygulama içi senkronize Müzik Botu (`rooms/{odaKodu}/music`).
///
/// - `media_kit` kullanarak hem Windows hem Android'de çalar.
/// - Her cihaz kendi ses seviyesini (%0–%100) bağımsız ayarlar.
/// - Oynat, durdur, ileri/geri sar, sonraki/önceki parça komutları
///   Firebase RTDB SSE üzerinden anında eşitlenir.
class MusicBotService {
  MusicBotService({
    required this.roomCode,
    required this.localPeerId,
    required this.localUserName,
    required this._rtdb,
    this.onStateChanged,
    this.onProgressChanged,
  });

  static const String _prefVolumeKey = 'chatline_music_bot_volume';

  final String roomCode;
  final String localPeerId;
  final String localUserName;
  final FirebaseRtdbService _rtdb;
  final void Function(MusicBotState state)? onStateChanged;
  final void Function(Duration position, Duration duration)? onProgressChanged;

  Player? _player;
  StreamSubscription<FirebaseSseEvent>? _sseSub;
  StreamSubscription<Duration>? _posSub;
  StreamSubscription<Duration>? _durSub;
  StreamSubscription<bool>? _completedSub;

  MusicBotState _state = MusicBotState.empty;
  String? _loadedTrackId;
  double _localVolume = 0.45;
  Duration _position = Duration.zero;
  Duration _duration = Duration.zero;
  bool _applyingRemote = false;
  bool _disposed = false;

  String get _path => 'rooms/$roomCode/music';
  MusicBotState get state => _state;
  double get localVolume => _localVolume;
  Duration get position => _position;
  Duration get duration => _duration;

  Future<void> initialize() async {
    final prefs = await SharedPreferences.getInstance();
    _localVolume = (prefs.getDouble(_prefVolumeKey) ?? 0.45).clamp(0.0, 1.0);

    _sseSub = _rtdb.listen(_path).listen(
      (event) {
        if (_disposed) return;
        unawaited(_handleSseEvent(event));
      },
      onError: (_) {},
    );
  }

  Future<Player> _ensurePlayer() async {
    if (_player != null) return _player!;

    final player = Player();
    await player.setVolume(_localVolume * 100.0);
    _player = player;

    _posSub = player.stream.position.listen((pos) {
      _position = pos;
      onProgressChanged?.call(_position, _duration);
    });
    _durSub = player.stream.duration.listen((dur) {
      _duration = dur;
      onProgressChanged?.call(_position, _duration);
    });
    _completedSub = player.stream.completed.listen((done) {
      if (!done || _disposed || _applyingRemote) return;
      if (_state.queue.length > 1 &&
          _state.currentIndex + 1 < _state.queue.length) {
        unawaited(next());
      }
    });

    return player;
  }

  Future<void> _handleSseEvent(FirebaseSseEvent event) async {
    final data = event.data;

    if (event.path == '/' && data == null) {
      _state = MusicBotState.empty;
      _loadedTrackId = null;
      await _player?.stop();
      onStateChanged?.call(_state);
      return;
    }

    MusicBotState next;
    if (event.path == '/' && data is Map) {
      next = MusicBotState.fromMap(data);
    } else if (event.isPut || event.isPatch) {
      final raw = await _rtdb.get(_path);
      if (raw is! Map) {
        _state = MusicBotState.empty;
        _loadedTrackId = null;
        await _player?.stop();
        onStateChanged?.call(_state);
        return;
      }
      next = MusicBotState.fromMap(raw);
    } else {
      return;
    }

    _state = next;
    onStateChanged?.call(next);
    await _syncPlayerToState(next);
  }

  Future<void> _syncPlayerToState(MusicBotState state) async {
    final track = state.currentTrack;
    if (track == null || track.url.isEmpty) {
      _loadedTrackId = null;
      await _player?.stop();
      return;
    }

    _applyingRemote = true;
    try {
      final player = await _ensurePlayer();
      if (_loadedTrackId != track.id) {
        _loadedTrackId = track.id;
        await player.open(Media(track.url), play: state.isPlaying);
      }

      final targetPos = Duration(milliseconds: state.positionMs);
      if (state.positionMs > 0 &&
          (_position - targetPos).inMilliseconds.abs() > 3000) {
        await player.seek(targetPos);
      }

      if (state.isPlaying) {
        await player.play();
      } else {
        await player.pause();
      }
    } catch (_) {
      // Hatalı link veya ağ kesintisi durumunda uygulamayı çökertme.
    } finally {
      Future<void>.delayed(const Duration(milliseconds: 450), () {
        _applyingRemote = false;
      });
    }
  }

  /// Kişiye özel bot ses seviyesini değiştirir (`0.0` – `1.0`).
  Future<void> setLocalVolume(double volume) async {
    final clamped = volume.clamp(0.0, 1.0);
    _localVolume = clamped;
    await _player?.setVolume(clamped * 100.0);
    final prefs = await SharedPreferences.getInstance();
    await prefs.setDouble(_prefVolumeKey, clamped);
  }

  /// Ortak sıraya yeni parça veya canlı radyo linki ekler.
  Future<void> addTrack({
    required String url,
    String title = '',
  }) async {
    final trimmedUrl = url.trim();
    if (trimmedUrl.isEmpty) return;

    final track = MusicTrack(
      id: '${DateTime.now().millisecondsSinceEpoch}_${trimmedUrl.hashCode}',
      title: title.trim(),
      url: trimmedUrl,
      addedBy: localUserName,
    );

    final updatedQueue = List<MusicTrack>.from(_state.queue)..add(track);
    final wasEmpty = _state.queue.isEmpty;

    final next = MusicBotState(
      isPlaying: wasEmpty ? true : _state.isPlaying,
      currentIndex: wasEmpty ? 0 : _state.currentIndex,
      positionMs: wasEmpty ? 0 : _position.inMilliseconds,
      updatedAt: DateTime.now().millisecondsSinceEpoch,
      updatedBy: localPeerId,
      queue: updatedQueue,
    );

    _state = next;
    onStateChanged?.call(next);
    await _rtdb.set(_path, next.toMap());
    await _syncPlayerToState(next);
  }

  Future<void> selectTrack(int index) async {
    if (index < 0 || index >= _state.queue.length) return;
    final next = MusicBotState(
      isPlaying: true,
      currentIndex: index,
      positionMs: 0,
      updatedAt: DateTime.now().millisecondsSinceEpoch,
      updatedBy: localPeerId,
      queue: _state.queue,
    );
    _state = next;
    onStateChanged?.call(next);
    await _rtdb.set(_path, next.toMap());
    await _syncPlayerToState(next);
  }

  Future<void> removeTrack(int index) async {
    if (index < 0 || index >= _state.queue.length) return;
    final updatedQueue = List<MusicTrack>.from(_state.queue)..removeAt(index);
    final nextIndex = updatedQueue.isEmpty
        ? 0
        : (_state.currentIndex >= updatedQueue.length
            ? updatedQueue.length - 1
            : _state.currentIndex);

    final next = MusicBotState(
      isPlaying: updatedQueue.isNotEmpty && _state.isPlaying,
      currentIndex: nextIndex,
      positionMs: index == _state.currentIndex ? 0 : _position.inMilliseconds,
      updatedAt: DateTime.now().millisecondsSinceEpoch,
      updatedBy: localPeerId,
      queue: updatedQueue,
    );
    _state = next;
    onStateChanged?.call(next);
    await _rtdb.set(_path, next.toMap());
    await _syncPlayerToState(next);
  }

  Future<void> togglePlayPause() async {
    if (_state.queue.isEmpty) return;
    final nextPlaying = !_state.isPlaying;
    final posMs = _position.inMilliseconds;

    final next = MusicBotState(
      isPlaying: nextPlaying,
      currentIndex: _state.currentIndex,
      positionMs: posMs,
      updatedAt: DateTime.now().millisecondsSinceEpoch,
      updatedBy: localPeerId,
      queue: _state.queue,
    );
    _state = next;
    onStateChanged?.call(next);
    await _rtdb.patch(_path, {
      'isPlaying': nextPlaying,
      'positionMs': posMs,
      'updatedAt': next.updatedAt,
      'updatedBy': localPeerId,
    });
    await _syncPlayerToState(next);
  }

  Future<void> seek(int positionMs) async {
    if (_state.queue.isEmpty) return;
    _position = Duration(milliseconds: positionMs);
    await _player?.seek(_position);
    await _rtdb.patch(_path, {
      'positionMs': positionMs,
      'updatedAt': DateTime.now().millisecondsSinceEpoch,
      'updatedBy': localPeerId,
    });
  }

  Future<void> next() async {
    if (_state.queue.isEmpty) return;
    final nextIdx = (_state.currentIndex + 1) % _state.queue.length;
    await selectTrack(nextIdx);
  }

  Future<void> previous() async {
    if (_state.queue.isEmpty) return;
    final prevIdx =
        (_state.currentIndex - 1 + _state.queue.length) % _state.queue.length;
    await selectTrack(prevIdx);
  }

  Future<void> dispose() async {
    if (_disposed) return;
    _disposed = true;
    await _sseSub?.cancel();
    await _posSub?.cancel();
    await _durSub?.cancel();
    await _completedSub?.cancel();
    final player = _player;
    _player = null;
    if (player != null) {
      await player.dispose();
    }
  }
}
