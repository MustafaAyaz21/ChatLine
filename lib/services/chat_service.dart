import 'dart:async';

import 'firebase_rtdb_service.dart';

/// Oda içi sohbet mesajı modeli.
class ChatMessage {
  const ChatMessage({
    required this.id,
    required this.senderId,
    required this.senderName,
    required this.text,
    required this.timestamp,
  });

  final String id;
  final String senderId;
  final String senderName;
  final String text;
  final int timestamp;

  factory ChatMessage.fromMap(String id, Map<dynamic, dynamic> map) {
    return ChatMessage(
      id: id,
      senderId: map['senderId'] as String? ?? '',
      senderName: (map['senderName'] as String?)?.trim().isNotEmpty == true
          ? (map['senderName'] as String).trim()
          : 'Misafir',
      text: map['text'] as String? ?? '',
      timestamp: (map['timestamp'] is num)
          ? (map['timestamp'] as num).round()
          : 0,
    );
  }
}

/// Gerçek zamanlı oda sohbeti servisi (`rooms/{odaKodu}/chat`).
class ChatService {
  ChatService({
    required this.roomCode,
    required this.localPeerId,
    required this.localUserName,
    required this._rtdb,
    this.onMessagesUpdated,
  });

  final String roomCode;
  final String localPeerId;
  final String localUserName;
  final FirebaseRtdbService _rtdb;
  final void Function(List<ChatMessage> messages)? onMessagesUpdated;

  final Map<String, ChatMessage> _messages = {};
  StreamSubscription<FirebaseSseEvent>? _sub;
  bool _disposed = false;

  String get _path => 'rooms/$roomCode/chat';

  List<ChatMessage> get messages {
    final list = _messages.values.toList()
      ..sort((a, b) => a.timestamp.compareTo(b.timestamp));
    return list;
  }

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
    if (event.path == '/') {
      _messages.clear();
      if (data is Map) {
        data.forEach((key, value) {
          if (value is Map) {
            final id = key.toString();
            _messages[id] = ChatMessage.fromMap(id, value);
          }
        });
      }
      onMessagesUpdated?.call(messages);
      return;
    }

    final id = event.path.replaceFirst('/', '');
    if (id.isEmpty) return;

    if (data == null) {
      _messages.remove(id);
    } else if (data is Map) {
      _messages[id] = ChatMessage.fromMap(id, data);
    }
    onMessagesUpdated?.call(messages);
  }

  Future<void> sendMessage(String rawText) async {
    final text = rawText.trim();
    if (text.isEmpty || _disposed) return;

    await _rtdb.push(_path, {
      'senderId': localPeerId,
      'senderName': localUserName,
      'text': text,
      'timestamp': DateTime.now().millisecondsSinceEpoch,
    });
  }

  Future<void> dispose() async {
    if (_disposed) return;
    _disposed = true;
    await _sub?.cancel();
    _sub = null;
  }
}
