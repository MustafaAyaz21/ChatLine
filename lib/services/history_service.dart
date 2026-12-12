import 'dart:convert';

import 'package:shared_preferences/shared_preferences.dart';

/// Yerel oda ve izleme geçmişi kaydı.
class HistoryEntry {
  const HistoryEntry({
    required this.title,
    required this.roomCode,
    required this.timestamp,
  });

  final String title;
  final String roomCode;
  final int timestamp;

  Map<String, dynamic> toJson() => {
        'title': title,
        'roomCode': roomCode,
        'timestamp': timestamp,
      };

  factory HistoryEntry.fromJson(Map<String, dynamic> json) {
    return HistoryEntry(
      title: json['title'] as String? ?? 'Oda oturumu',
      roomCode: json['roomCode'] as String? ?? '',
      timestamp: (json['timestamp'] is num)
          ? (json['timestamp'] as num).round()
          : 0,
    );
  }
}

/// Cihaz üzerinde tutulan basit oda/izleme geçmişi servisi.
class HistoryService {
  HistoryService._();

  static const String _prefKey = 'chatline_history';
  static const int _maxEntries = 30;

  static Future<List<HistoryEntry>> load() async {
    final prefs = await SharedPreferences.getInstance();
    final raw = prefs.getString(_prefKey);
    if (raw == null || raw.isEmpty) return const [];

    try {
      final decoded = jsonDecode(raw);
      if (decoded is! List) return const [];
      return decoded
          .whereType<Map<String, dynamic>>()
          .map(HistoryEntry.fromJson)
          .toList();
    } catch (_) {
      return const [];
    }
  }

  static Future<void> add({
    required String title,
    required String roomCode,
  }) async {
    final existing = List<HistoryEntry>.from(await load());
    existing.insert(
      0,
      HistoryEntry(
        title: title,
        roomCode: roomCode,
        timestamp: DateTime.now().millisecondsSinceEpoch,
      ),
    );
    final trimmed = existing.take(_maxEntries).toList();
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(
      _prefKey,
      jsonEncode(trimmed.map((e) => e.toJson()).toList()),
    );
  }
}
