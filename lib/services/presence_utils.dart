import 'firebase_rtdb_service.dart';

/// Sunucu katılımcı canlılık (heartbeat) ve hayalet temizleme yardımcıları.
class PresenceUtils {
  PresenceUtils._();

  /// Aktif katılımcının `lastSeen` değerini güncelleme aralığı.
  static const Duration heartbeatInterval = Duration(seconds: 10);

  /// Bu süreden uzun süredir sinyal vermeyen katılımcı hayalet (stale) kabul edilir.
  static const int staleTimeoutMs = 35000;

  /// Verilen katılımcı haritasındaki `lastSeen` (yoksa `joinedAt`) süresini kontrol eder.
  static bool isStale(Map<dynamic, dynamic> map, {int? nowMs}) {
    final now = nowMs ?? DateTime.now().millisecondsSinceEpoch;
    final rawLastSeen = map['lastSeen'];
    final rawJoinedAt = map['joinedAt'];

    final timestamp = rawLastSeen is num
        ? rawLastSeen.round()
        : (rawJoinedAt is num ? rawJoinedAt.round() : 0);

    if (timestamp <= 0) return true;
    return (now - timestamp) > staleTimeoutMs;
  }

  /// Firebase'de süresi dolmuş katılımcıları ve onlara ait bayat
  /// `signaling/pairs` kayıtlarını temizler.
  static Future<Set<String>> pruneStale({
    required FirebaseRtdbService rtdb,
    required String roomCode,
    required Map<dynamic, dynamic> rawParticipants,
    String? ignorePeerId,
  }) async {
    final now = DateTime.now().millisecondsSinceEpoch;
    final deadPeerIds = <String>{};

    rawParticipants.forEach((key, value) {
      final peerId = key.toString();
      if (peerId == ignorePeerId) return;
      if (value is! Map || isStale(value, nowMs: now)) {
        deadPeerIds.add(peerId);
      }
    });

    if (deadPeerIds.isEmpty) return const {};

    for (final deadId in deadPeerIds) {
      try {
        await rtdb.delete('rooms/$roomCode/participants/$deadId');
      } catch (_) {}
    }

    // Ölü katılımcılara ait bayat WebRTC sinyalleşme çiftlerini de temizle.
    try {
      final rawPairs = await rtdb.get('rooms/$roomCode/signaling/pairs');
      if (rawPairs is Map) {
        for (final key in rawPairs.keys) {
          final pairKey = key.toString();
          final parts = pairKey.split('__');
          if (parts.any(deadPeerIds.contains)) {
            try {
              await rtdb.delete('rooms/$roomCode/signaling/pairs/$pairKey');
            } catch (_) {}
          }
        }
      }
    } catch (_) {}

    return deadPeerIds;
  }
}
