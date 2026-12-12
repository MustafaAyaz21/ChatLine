import 'dart:async';
import 'dart:io' show Platform;

import 'package:flutter_webrtc/flutter_webrtc.dart';

import 'firebase_rtdb_service.dart';
import 'ice_server_service.dart';

/// WebRTC `getStats()` üzerinden hesaplanan anlık ağ istatistikleri.
class ConnectionStats {
  const ConnectionStats({
    required this.uploadKBps,
    required this.downloadKBps,
    required this.pingMs,
  });

  /// Saniyede gönderilen toplam veri (KB/sn).
  final double uploadKBps;

  /// Saniyede alınan toplam veri (KB/sn).
  final double downloadKBps;

  /// Gidiş-dönüş gecikmesi (ms).
  final int? pingMs;

  static const empty = ConnectionStats(
    uploadKBps: 0,
    downloadKBps: 0,
    pingMs: null,
  );
}

/// Yayın ve ses kalitesi kademeleri.
enum StreamQualityMode {
  /// 480p · 15 FPS · ~350 kbps video, 20 kbps ses (mobil veri tasarrufu).
  low,

  /// 720p · 30 FPS · 1.2–1.8 Mbps video, 48 kbps ses.
  standard,

  /// 1080p · 30/60 FPS · 2.5–4.5 Mbps video, 64 kbps ses.
  high,
}

/// P2P ses/video bağlantı durumları.
enum VoiceConnectionState {
  idle,
  connecting,
  connected,
  reconnecting,
  failed,
}

class _PeerSession {
  _PeerSession({
    required this.remotePeerId,
    required this.isCaller,
    required this.pairKey,
  });

  final String remotePeerId;
  final bool isCaller;
  final String pairKey;
  final Completer<void> ready = Completer<void>();

  RTCPeerConnection? pc;
  RTCRtpSender? audioSender;
  RTCRtpSender? cameraSender;
  final List<RTCRtpSender> screenSenders = [];

  StreamSubscription<FirebaseSseEvent>? signalSub;
  StreamSubscription<FirebaseSseEvent>? remoteCandidatesSub;

  bool remoteDescriptionSet = false;
  bool renegotiatePending = false;
  int lastHandledOfferCreatedAt = 0;
  int lastHandledAnswerCreatedAt = 0;

  final List<RTCIceCandidate> pendingRemoteCandidates = [];
  final Set<String> processedCandidateKeys = {};

  VoiceConnectionState state = VoiceConnectionState.connecting;
  final Set<MediaStreamTrack> remoteAudioTracks = {};
  MediaStream? remoteCameraStream;
  MediaStream? remoteScreenStream;
  String? remoteCameraStreamId;
  String? remoteScreenStreamId;
}

/// `flutter_webrtc` ve Firebase RTDB (REST + SSE) kullanarak
/// en fazla 5 kişilik **full mesh** P2P ses, kamera ve ekran paylaşımı servisi.
///
/// Her iki katılımcı çifti kendi sinyalleşme yolunu kullanır:
/// `rooms/{odaKodu}/signaling/pairs/{kucukPeerId}__{buyukPeerId}`
class WebRtcVoiceService {
  WebRtcVoiceService({
    required this.roomCode,
    required this.localPeerId,
    required this._rtdb,
    IceServerService? iceServerService,
    this.maxAudioBitrateBps = 48000,
    this.maxSenderBitrateBps = 64000,
    this.onStateChanged,
    this.onError,
    this.onLocalScreenStreamChanged,
    this.onRemoteScreenStreamsChanged,
    this.onLocalCameraStreamChanged,
    this.onRemoteCameraStreamsChanged,
    this.onStatsUpdated,
    this.onSpeakingPeersChanged,
    this.onMicTestLevelChanged,
  }) : _iceServerService = iceServerService ?? IceServerService();

  final String roomCode;
  final String localPeerId;
  final FirebaseRtdbService _rtdb;
  final IceServerService _iceServerService;

  /// Opus hedef maksimum ortalama bitrate değeri (bps). Varsayılan: 48 kbps.
  final int maxAudioBitrateBps;

  /// `RTCRtpSender.setParameters()` için maksimum ses bitrate sınırı (bps). Varsayılan: 64 kbps.
  final int maxSenderBitrateBps;

  final void Function(VoiceConnectionState state)? onStateChanged;
  final void Function(String message)? onError;
  final void Function(MediaStream? stream)? onLocalScreenStreamChanged;
  final void Function(Map<String, MediaStream> streams)?
      onRemoteScreenStreamsChanged;
  final void Function(MediaStream? stream)? onLocalCameraStreamChanged;
  final void Function(Map<String, MediaStream> streams)?
      onRemoteCameraStreamsChanged;
  final void Function(ConnectionStats stats)? onStatsUpdated;
  final void Function(Set<String> speakingPeerIds)? onSpeakingPeersChanged;
  final void Function(double level)? onMicTestLevelChanged;

  final Map<String, _PeerSession> _sessions = {};
  final Map<String, double> _peerVolumes = {};
  final Set<String> _connectingPeers = {};
  Future<void>? _initAudioFuture;
  Set<String> _speakingPeerIds = {};
  Timer? _speakingTimer;

  // Yerel mikrofon testi (in-memory loopback — internet/Firebase kullanmaz).
  RTCPeerConnection? _testSenderPc;
  RTCPeerConnection? _testReceiverPc;
  MediaStreamTrack? _testPlaybackTrack;
  Timer? _testLevelTimer;
  bool _isMicTesting = false;
  double _micTestVolume = 1.0;

  MediaStream? _localAudioStream;
  MediaStreamTrack? _localAudioTrack;
  MediaStream? _localCameraStream;
  MediaStream? _localScreenStream;

  bool _micEnabled = true;
  bool _deafened = false;
  bool _noiseSuppression = true;
  bool _echoCancellation = true;
  bool _camEnabled = false;
  bool _isScreenSharing = false;
  StreamQualityMode _qualityMode = StreamQualityMode.standard;
  int _cameraHeight = 720;
  int _cameraFps = 30;
  int _screenHeight = 720;
  int _screenFps = 30;
  String? _selectedMicDeviceId;
  String? _selectedCameraDeviceId;
  String? _selectedAudioOutputDeviceId;
  bool _disposed = false;

  Timer? _statsTimer;
  int _lastBytesSent = 0;
  int _lastBytesReceived = 0;
  DateTime? _lastStatsTimestamp;

  VoiceConnectionState _aggregateState = VoiceConnectionState.idle;
  VoiceConnectionState get state => _aggregateState;
  bool get micEnabled => _micEnabled;
  bool get isMicTesting => _isMicTesting;
  double get micTestVolume => _micTestVolume;
  bool get deafened => _deafened;
  bool get noiseSuppression => _noiseSuppression;
  bool get echoCancellation => _echoCancellation;
  bool get camEnabled => _camEnabled;
  bool get isScreenSharing => _isScreenSharing;
  StreamQualityMode get qualityMode => _qualityMode;
  bool get lowDataMode => _qualityMode == StreamQualityMode.low;
  String? get selectedMicDeviceId => _selectedMicDeviceId;
  String? get selectedCameraDeviceId => _selectedCameraDeviceId;
  String? get selectedAudioOutputDeviceId => _selectedAudioOutputDeviceId;
  int get peerCount => _sessions.length;

  String _pairKey(String a, String b) =>
      a.compareTo(b) < 0 ? '${a}__$b' : '${b}__$a';

  String _pairRoot(String pairKey) => 'rooms/$roomCode/signaling/pairs/$pairKey';
  String _offerPath(String pairKey) => '${_pairRoot(pairKey)}/offer';
  String _answerPath(String pairKey) => '${_pairRoot(pairKey)}/answer';
  String _candidatesPath(String pairKey, String peerId) =>
      '${_pairRoot(pairKey)}/candidates/$peerId';

  void _emitAggregateState() {
    if (_disposed) return;

    final VoiceConnectionState next;
    if (_sessions.isEmpty) {
      next = VoiceConnectionState.idle;
    } else if (_sessions.values
        .any((s) => s.state == VoiceConnectionState.connected)) {
      next = VoiceConnectionState.connected;
    } else if (_sessions.values
        .any((s) => s.state == VoiceConnectionState.connecting)) {
      next = VoiceConnectionState.connecting;
    } else if (_sessions.values
        .any((s) => s.state == VoiceConnectionState.reconnecting)) {
      next = VoiceConnectionState.reconnecting;
    } else if (_sessions.values
        .any((s) => s.state == VoiceConnectionState.failed)) {
      next = VoiceConnectionState.failed;
    } else {
      next = VoiceConnectionState.idle;
    }

    if (_aggregateState != next) {
      _aggregateState = next;
      onStateChanged?.call(next);
    }

    if (next == VoiceConnectionState.connected) {
      _startStatsPolling();
      _startSpeakingPolling();
    } else if (_sessions.isEmpty) {
      _stopStatsPolling();
      _stopSpeakingPolling();
    }
  }

  void _emitRemoteCameraStreams() {
    final map = <String, MediaStream>{};
    for (final entry in _sessions.entries) {
      final stream = entry.value.remoteCameraStream;
      if (stream != null) {
        map[entry.key] = stream;
      }
    }
    onRemoteCameraStreamsChanged?.call(map);
  }

  void _emitRemoteScreenStreams() {
    final map = <String, MediaStream>{};
    for (final entry in _sessions.entries) {
      final stream = entry.value.remoteScreenStream;
      if (stream != null) {
        map[entry.key] = stream;
      }
    }
    onRemoteScreenStreamsChanged?.call(map);
  }

  /// Odadaki güncel karşı katılımcı listesiyle mesh bağlantılarını eşitler.
  /// Yeni katılanlara bağlanır, ayrılanların bağlantısını temizler.
  Future<void> syncPeers(List<String> remotePeerIds) async {
    if (_disposed) return;

    final targetSet = remotePeerIds.where((id) => id != localPeerId).toSet();

    // Ayrılan katılımcıları kapat.
    final removedIds =
        _sessions.keys.where((id) => !targetSet.contains(id)).toList();
    for (final removedId in removedIds) {
      await _closeSession(removedId, clearRemoteData: true);
    }

    // Yeni katılımcılara bağlan.
    for (final remotePeerId in targetSet) {
      if (!_sessions.containsKey(remotePeerId) &&
          !_connectingPeers.contains(remotePeerId)) {
        unawaited(_connectToPeer(remotePeerId));
      }
    }
  }

  /// Belirli bir katılımcının Firebase'deki kamera/ekran stream ID bilgilerini günceller.
  void updateRemoteStreamIdsForPeer(
    String remotePeerId, {
    String? cameraStreamId,
    String? screenStreamId,
  }) {
    final session = _sessions[remotePeerId];
    if (session == null) return;

    final prevCamId = session.remoteCameraStreamId;
    final prevScreenId = session.remoteScreenStreamId;
    session.remoteCameraStreamId = cameraStreamId;
    session.remoteScreenStreamId = screenStreamId;

    var camChanged = false;
    var screenChanged = false;

    // Eğer stream ID SDP'den sonra ulaştıysa yanlış sınıflandırılmış akışı düzelt.
    if (cameraStreamId != null &&
        session.remoteScreenStream?.id == cameraStreamId) {
      session.remoteCameraStream = session.remoteScreenStream;
      session.remoteScreenStream = null;
      camChanged = true;
      screenChanged = true;
    } else if (screenStreamId != null &&
        session.remoteCameraStream?.id == screenStreamId) {
      session.remoteScreenStream = session.remoteCameraStream;
      session.remoteCameraStream = null;
      camChanged = true;
      screenChanged = true;
    }

    if (cameraStreamId == null &&
        prevCamId != null &&
        session.remoteCameraStream != null) {
      session.remoteCameraStream = null;
      camChanged = true;
    }
    if (screenStreamId == null &&
        prevScreenId != null &&
        session.remoteScreenStream != null) {
      session.remoteScreenStream = null;
      screenChanged = true;
    }

    if (camChanged) _emitRemoteCameraStreams();
    if (screenChanged) _emitRemoteScreenStreams();
  }

  Future<void> _connectToPeer(String remotePeerId) async {
    if (_disposed || _connectingPeers.contains(remotePeerId)) return;
    _connectingPeers.add(remotePeerId);

    final session = _PeerSession(
      remotePeerId: remotePeerId,
      isCaller: localPeerId.compareTo(remotePeerId) < 0,
      pairKey: _pairKey(localPeerId, remotePeerId),
    );
    _sessions[remotePeerId] = session;
    _emitAggregateState();

    try {
      await _initLocalAudio();
      await _createPeerConnectionForSession(session);
      _listenToSessionSignaling(session);

      if (session.isCaller) {
        await _createAndSendOffer(session);
      }
    } catch (e) {
      if (!session.ready.isCompleted) {
        session.ready.complete();
      }
      session.state = VoiceConnectionState.failed;
      _emitAggregateState();
      onError?.call('Ses bağlantısı başlatılamadı: $e');
    } finally {
      _connectingPeers.remove(remotePeerId);
    }
  }

  /// Gelen tüm sesleri susturur/açar (Discord tarzı Sağırlaştır / Deafen).
  Future<void> setDeafened(bool deafened) async {
    _deafened = deafened;
    for (final entry in _sessions.entries) {
      final vol = deafened ? 0.0 : (_peerVolumes[entry.key] ?? 1.0);
      for (final track in entry.value.remoteAudioTracks) {
        try {
          await Helper.setVolume(vol, track);
        } catch (_) {}
      }
    }
  }

  /// Belirli bir katılımcının yerel duyma ses seviyesini döndürür (`0.0` – `5.0`).
  double getPeerVolume(String remotePeerId) =>
      _peerVolumes[remotePeerId] ?? 1.0;

  /// Belirli bir katılımcının bizdeki ses yüksekliğini ayarlar (`0.0` = %0, `5.0` = %500).
  Future<void> setPeerVolume(String remotePeerId, double volume) async {
    final clamped = volume.clamp(0.0, 5.0);
    _peerVolumes[remotePeerId] = clamped;

    final tracks = _sessions[remotePeerId]?.remoteAudioTracks;
    if (tracks != null && !_deafened) {
      for (final track in tracks) {
        try {
          await Helper.setVolume(clamped, track);
        } catch (_) {}
      }
    }
  }

  /// Yerel mikrofonu kendi kulaklığına anlık geri vererek test eder
  /// (internet veya Firebase trafiği kullanmaz).
  Future<bool> startMicTest() async {
    if (_disposed || _isMicTesting) return _isMicTesting;

    try {
      await _initLocalAudio();
      final audioTrack = _localAudioTrack;
      final audioStream = _localAudioStream;
      if (audioTrack == null || audioStream == null) {
        throw StateError('Mikrofon ses izi alınamadı.');
      }

      final wasEnabled = audioTrack.enabled;
      audioTrack.enabled = true;

      final loopbackConfig = <String, dynamic>{
        'iceServers': const [],
        'sdpSemantics': 'unified-plan',
      };
      final senderPc = await createPeerConnection(loopbackConfig);
      final receiverPc = await createPeerConnection(loopbackConfig);
      _testSenderPc = senderPc;
      _testReceiverPc = receiverPc;

      senderPc.onIceCandidate = (candidate) {
        if (candidate.candidate != null) {
          unawaited(receiverPc.addCandidate(candidate).catchError((_) {}));
        }
      };
      receiverPc.onIceCandidate = (candidate) {
        if (candidate.candidate != null) {
          unawaited(senderPc.addCandidate(candidate).catchError((_) {}));
        }
      };
      receiverPc.onTrack = (event) {
        if (event.track.kind == 'audio') {
          _testPlaybackTrack = event.track;
          unawaited(
            Helper.setVolume(_micTestVolume, event.track).catchError((_) {}),
          );
        }
      };

      await senderPc.addTrack(audioTrack, audioStream);

      final offer = await senderPc.createOffer({
        'offerToReceiveAudio': false,
        'offerToReceiveVideo': false,
      });
      await senderPc.setLocalDescription(offer);
      await receiverPc.setRemoteDescription(offer);

      final answer = await receiverPc.createAnswer({
        'offerToReceiveAudio': true,
        'offerToReceiveVideo': false,
      });
      await receiverPc.setLocalDescription(answer);
      await senderPc.setRemoteDescription(answer);

      _isMicTesting = true;
      _micEnabled = wasEnabled ? _micEnabled : true;

      _testLevelTimer?.cancel();
      _testLevelTimer = Timer.periodic(
        const Duration(milliseconds: 120),
        (_) => unawaited(_pollMicTestLevel()),
      );

      return true;
    } catch (e) {
      await stopMicTest();
      onError?.call('Mikrofon testi başlatılamadı: $e');
      return false;
    }
  }

  /// Mikrofon testi dinleme ses seviyesini ayarlar (`0.0` – `2.0`).
  Future<void> setMicTestVolume(double volume) async {
    final clamped = volume.clamp(0.0, 2.0);
    _micTestVolume = clamped;
    final track = _testPlaybackTrack;
    if (track != null) {
      try {
        await Helper.setVolume(clamped, track);
      } catch (_) {}
    }
  }

  /// Aktif mikrofon testini durdurur.
  Future<void> stopMicTest() async {
    _testLevelTimer?.cancel();
    _testLevelTimer = null;
    _isMicTesting = false;
    _testPlaybackTrack = null;

    final sPc = _testSenderPc;
    final rPc = _testReceiverPc;
    _testSenderPc = null;
    _testReceiverPc = null;

    if (sPc != null) {
      try {
        await sPc.close();
      } catch (_) {}
    }
    if (rPc != null) {
      try {
        await rPc.close();
      } catch (_) {}
    }

    onMicTestLevelChanged?.call(0.0);
  }

  Future<void> _pollMicTestLevel() async {
    final pc = _testSenderPc;
    if (!_isMicTesting || pc == null || _disposed) return;

    try {
      final reports = await pc.getStats();
      double level = 0.0;
      for (final report in reports) {
        if (report.type == 'media-source' && report.values['kind'] == 'audio') {
          final v = _asDouble(report.values['audioLevel']) ?? 0.0;
          if (v > level) level = v;
        }
      }
      if (!_disposed && _isMicTesting) {
        // Görsel çubuğun net tepki vermesi için hafif ölçekle (0.0 – 1.0).
        onMicTestLevelChanged?.call((level * 3.2).clamp(0.0, 1.0));
      }
    } catch (_) {}
  }

  /// Yerel mikrofonu önceden hazırlar (karşı taraf odaya katılmadan önce).
  Future<void> ensureLocalAudioReady() async {
    if (_disposed) return;
    try {
      await _initLocalAudio();
    } catch (_) {}
  }

  /// Yerel mikrofonu tüm aktif eşler için açar veya kapatır.
  Future<void> setMicEnabled(bool enabled) async {
    _micEnabled = enabled;
    final track = _localAudioTrack;
    if (track != null) {
      track.enabled = enabled;
    }
    try {
      await _rtdb.patch(
        'rooms/$roomCode/participants/$localPeerId',
        {'micEnabled': enabled},
      );
    } catch (_) {}
  }

  /// Başlangıçta (mikrofon açılmadan önce) tercih edilen ses ayarlarını
  /// eşzamanlı yarış (race) oluşturmadan tanımlar.
  void configureInitialAudio({
    String? micDeviceId,
    String? cameraDeviceId,
    bool? noiseSuppression,
    bool? echoCancellation,
  }) {
    if (micDeviceId != null && micDeviceId.isNotEmpty) {
      _selectedMicDeviceId = micDeviceId;
    }
    if (cameraDeviceId != null && cameraDeviceId.isNotEmpty) {
      _selectedCameraDeviceId = cameraDeviceId;
    }
    if (noiseSuppression != null) _noiseSuppression = noiseSuppression;
    if (echoCancellation != null) _echoCancellation = echoCancellation;
  }

  /// Kullanılabilir kamera (`videoinput`) cihazlarını listeler.
  Future<List<MediaDeviceInfo>> getVideoInputDevices() async {
    try {
      final devices = await navigator.mediaDevices.enumerateDevices();
      return devices.where((d) => d.kind == 'videoinput').toList();
    } catch (_) {
      return const [];
    }
  }

  /// Kullanılabilir hoparlör / kulaklık (`audiooutput`) cihazlarını listeler.
  Future<List<MediaDeviceInfo>> getAudioOutputDevices() async {
    try {
      final devices = await navigator.mediaDevices.enumerateDevices();
      return devices.where((d) => d.kind == 'audiooutput').toList();
    } catch (_) {
      return const [];
    }
  }

  /// Ses çıkış (kulaklık / hoparlör) cihazını değiştirir.
  Future<bool> setAudioOutputDevice(String deviceId) async {
    if (_disposed) return false;
    _selectedAudioOutputDeviceId = deviceId;
    try {
      await Helper.selectAudioOutput(deviceId);
      return true;
    } catch (e) {
      onError?.call('Ses çıkışı değiştirilemedi: $e');
      return false;
    }
  }

  /// Seçili kamera cihazını değiştirir; kamera açıksa yayını kesmeden günceller.
  Future<bool> setVideoInputDevice(String deviceId) async {
    if (_disposed) return false;
    _selectedCameraDeviceId = deviceId;

    if (!_camEnabled) return true;

    try {
      final (idealW, idealH, idealFps) = switch (_qualityMode) {
        StreamQualityMode.low => (640, 480, 15),
        StreamQualityMode.standard => (1280, 720, 30),
        StreamQualityMode.high => (1920, 1080, 30),
      };

      final newStream = await navigator.mediaDevices.getUserMedia({
        'audio': false,
        'video': {
          'deviceId': {'exact': deviceId},
          'width': {'ideal': idealW},
          'height': {'ideal': idealH},
          'frameRate': {'ideal': idealFps, 'max': 60},
        },
      });

      final newTracks = newStream.getVideoTracks();
      if (newTracks.isEmpty) {
        await _disposeStream(newStream);
        return false;
      }

      final newTrack = newTracks.first;
      for (final session in _sessions.values) {
        final sender = session.cameraSender;
        if (sender != null) {
          try {
            await sender.replaceTrack(newTrack);
          } catch (_) {}
        }
      }

      final oldStream = _localCameraStream;
      _localCameraStream = newStream;
      onLocalCameraStreamChanged?.call(newStream);

      if (oldStream != null) {
        await _disposeStream(oldStream);
      }

      try {
        await _rtdb.patch(
          'rooms/$roomCode/participants/$localPeerId',
          {'camStreamId': newStream.id},
        );
      } catch (_) {}
      return true;
    } catch (e) {
      onError?.call('Kamera değiştirilemedi: $e');
      return false;
    }
  }

  /// Kullanılabilir mikrofon (ses giriş) cihazlarını listeler.
  Future<List<MediaDeviceInfo>> getAudioInputDevices() async {
    try {
      final devices = await navigator.mediaDevices.enumerateDevices();
      return devices.where((d) => d.kind == 'audioinput').toList();
    } catch (_) {
      return const [];
    }
  }

  /// Gürültü bastırma / yankı engelleme ayarlarını canlı olarak değiştirir.
  Future<bool> setAudioProcessing({
    bool? noiseSuppression,
    bool? echoCancellation,
  }) async {
    if (_disposed) return false;
    if (noiseSuppression != null) _noiseSuppression = noiseSuppression;
    if (echoCancellation != null) _echoCancellation = echoCancellation;

    if (_localAudioTrack == null) return true;

    try {
      final micId = _selectedMicDeviceId;
      if (Platform.isWindows && micId != null && micId.isNotEmpty) {
        try {
          await Helper.selectAudioInput(micId);
        } catch (_) {}
      }

      final audioConstraints = <String, dynamic>{
        'echoCancellation': _echoCancellation,
        'noiseSuppression': _noiseSuppression,
        'autoGainControl': true,
        'channelCount': 1,
        if (!Platform.isWindows && micId != null && micId.isNotEmpty)
          'deviceId': {'exact': micId},
      };

      final newStream = await navigator.mediaDevices.getUserMedia({
        'audio': audioConstraints,
        'video': false,
      });
      final newTracks = newStream.getAudioTracks();
      if (newTracks.isEmpty) {
        await _disposeStream(newStream);
        return false;
      }

      final newTrack = newTracks.first;
      newTrack.enabled = _micEnabled;

      for (final session in _sessions.values) {
        final sender = session.audioSender;
        if (sender != null) {
          try {
            await sender.replaceTrack(newTrack);
          } catch (_) {}
        }
      }

      final oldTrack = _localAudioTrack;
      final oldStream = _localAudioStream;
      _localAudioTrack = newTrack;
      _localAudioStream = newStream;

      if (oldTrack != null) {
        try {
          await oldTrack.stop();
        } catch (_) {}
      }
      if (oldStream != null) {
        try {
          await oldStream.dispose();
        } catch (_) {}
      }
      return true;
    } catch (e) {
      onError?.call('Ses filtresi uygulanamadı: $e');
      return false;
    }
  }

  /// Seçili mikrofon cihazını değiştirir; aktif görüşmeyi kesmeden sesi aktarır.
  Future<bool> setAudioInputDevice(String deviceId) async {
    if (_disposed) return false;
    _selectedMicDeviceId = deviceId;

    try {
      if (Platform.isWindows) {
        await Helper.selectAudioInput(deviceId);
      }

      final audioConstraints = <String, dynamic>{
        'echoCancellation': _echoCancellation,
        'noiseSuppression': _noiseSuppression,
        'autoGainControl': true,
        'channelCount': 1,
        if (Platform.isWindows)
          'optional': [
            {'sourceId': deviceId},
          ]
        else
          'deviceId': {'exact': deviceId},
      };

      final newStream = await navigator.mediaDevices.getUserMedia({
        'audio': audioConstraints,
        'video': false,
      });

      final newTracks = newStream.getAudioTracks();
      if (newTracks.isEmpty) {
        await _disposeStream(newStream);
        return false;
      }

      final newTrack = newTracks.first;
      newTrack.enabled = _micEnabled;

      for (final session in _sessions.values) {
        final sender = session.audioSender;
        if (sender != null) {
          try {
            await sender.replaceTrack(newTrack);
          } catch (_) {}
        }
      }

      final oldTrack = _localAudioTrack;
      final oldStream = _localAudioStream;
      _localAudioTrack = newTrack;
      _localAudioStream = newStream;

      if (oldTrack != null) {
        try {
          await oldTrack.stop();
        } catch (_) {}
      }
      if (oldStream != null) {
        try {
          await oldStream.dispose();
        } catch (_) {}
      }
      return true;
    } catch (e) {
      onError?.call('Mikrofon değiştirilemedi: $e');
      return false;
    }
  }

  /// 3 kademeli yayın ve ses kalitesini tüm aktif eşlerde uygular.
  Future<void> setQualityMode(StreamQualityMode mode) async {
    _qualityMode = mode;
    for (final session in _sessions.values) {
      await _applySessionSenderParameters(session);
    }
  }

  /// Tasarruf Modunu (Düşük Veri) tüm aktif eşlerde açar veya kapatır.
  Future<void> setLowDataMode(bool enabled) async {
    await setQualityMode(
      enabled ? StreamQualityMode.low : StreamQualityMode.standard,
    );
  }

  Future<void> _applySessionSenderParameters(_PeerSession session) async {
    await _applyAudioSenderBitrateLimit(session);
    final camSender = session.cameraSender;
    if (camSender != null) {
      await _applyVideoSenderLimit(camSender, isScreen: false);
    }
    for (final sender in session.screenSenders) {
      if (sender.track?.kind == 'video') {
        await _applyVideoSenderLimit(sender, isScreen: true);
      }
    }
  }

  Future<void> _applyAudioSenderBitrateLimit(_PeerSession session) async {
    final sender = session.audioSender;
    if (sender == null || _disposed) return;

    try {
      final params = sender.parameters;
      final encodings = params.encodings;
      if (encodings == null || encodings.isEmpty) return;

      final targetBitrate = switch (_qualityMode) {
        StreamQualityMode.low => 20000,
        StreamQualityMode.standard => 48000,
        StreamQualityMode.high => 64000,
      };
      for (final encoding in encodings) {
        encoding.maxBitrate = targetBitrate;
      }
      await sender.setParameters(params);
    } catch (_) {}
  }

  int _bitrateForResolution(int height, int fps, {required bool isScreen}) {
    final base = switch (height) {
      480 => isScreen ? 700000 : 500000,
      1080 => isScreen ? 4500000 : 2800000,
      _ => isScreen ? 2000000 : 1200000,
    };
    return fps >= 60 ? (base * 1.35).round() : base;
  }

  Future<void> _applyVideoSenderLimit(
    RTCRtpSender sender, {
    required bool isScreen,
  }) async {
    if (_disposed) return;

    try {
      final params = sender.parameters;
      final encodings = params.encodings;
      if (encodings == null || encodings.isEmpty) return;

      final h = isScreen ? _screenHeight : _cameraHeight;
      final fps = isScreen ? _screenFps : _cameraFps;
      final bitrate = _bitrateForResolution(h, fps, isScreen: isScreen);

      for (final encoding in encodings) {
        encoding.maxBitrate = bitrate;
        encoding.maxFramerate = fps;
        encoding.scaleResolutionDownBy =
            (isScreen && h <= 480) ? 2.0 : 1.0;
      }
      await sender.setParameters(params);
    } catch (_) {}
  }

  /// Yerel kamerayı seçilen çözünürlük ve FPS ile açıp tüm aktif eşlere gönderir.
  Future<bool> startCamera({
    int height = 720,
    int fps = 30,
  }) async {
    if (_disposed || _camEnabled) return _camEnabled;

    _cameraHeight = height;
    _cameraFps = fps;
    final idealW = switch (height) {
      480 => 640,
      1080 => 1920,
      _ => 1280,
    };

    try {
      final videoConstraints = <String, dynamic>{
        'width': <String, dynamic>{'ideal': idealW},
        'height': <String, dynamic>{'ideal': height},
        'frameRate': <String, dynamic>{'ideal': fps, 'max': 60},
        if (_selectedCameraDeviceId != null &&
            _selectedCameraDeviceId!.isNotEmpty)
          'deviceId': {'exact': _selectedCameraDeviceId}
        else
          'facingMode': 'user',
      };

      final stream = await navigator.mediaDevices.getUserMedia(<String, dynamic>{
        'audio': false,
        'video': videoConstraints,
      });

      if (_disposed) {
        await _disposeStream(stream);
        return false;
      }

      final videoTracks = stream.getVideoTracks();
      if (videoTracks.isEmpty) {
        await _disposeStream(stream);
        throw StateError('Kamera görüntü izi alınamadı.');
      }

      _localCameraStream = stream;
      _camEnabled = true;

      // Kendi kamera görüntüsünü bekletmeden hemen arayüzde göster.
      onLocalCameraStreamChanged?.call(stream);

      try {
        await _rtdb.patch(
          'rooms/$roomCode/participants/$localPeerId',
          {'camEnabled': true, 'camStreamId': stream.id},
        );
      } catch (_) {}

      for (final session in _sessions.values) {
        final pc = session.pc;
        if (pc != null) {
          final sender = await pc.addTrack(videoTracks.first, stream);
          session.cameraSender = sender;
          await _applyVideoSenderLimit(sender, isScreen: false);
          await _renegotiateOffer(session);
        }
      }

      return true;
    } catch (e) {
      onError?.call('Kamera açılamadı: $e');
      return false;
    }
  }

  /// Yerel kamerayı kapatır ve tüm aktif eşlerden kaldırır.
  Future<void> stopCamera() async {
    if (!_camEnabled && _localCameraStream == null) return;

    _camEnabled = false;
    final stream = _localCameraStream;
    _localCameraStream = null;

    for (final session in _sessions.values) {
      final pc = session.pc;
      final sender = session.cameraSender;
      session.cameraSender = null;
      if (pc != null && sender != null) {
        try {
          await pc.removeTrack(sender);
        } catch (_) {}
        await _renegotiateOffer(session);
      }
    }

    if (stream != null) {
      await _disposeStream(stream);
    }

    onLocalCameraStreamChanged?.call(null);

    try {
      await _rtdb.patch(
        'rooms/$roomCode/participants/$localPeerId',
        {'camEnabled': false, 'camStreamId': null},
      );
    } catch (_) {}
  }

  /// Windows masaüstünde paylaşılabilir ekran ve pencere listesini döndürür.
  Future<List<DesktopCapturerSource>> getDesktopCaptureSources() async {
    if (!Platform.isWindows) return const [];
    return desktopCapturer.getSources(
      types: [SourceType.Screen, SourceType.Window],
      thumbnailSize: ThumbnailSize(320, 180),
    );
  }

  /// Ekran paylaşımını seçilen çözünürlük ve FPS ile başlatır.
  Future<bool> startScreenShare({
    DesktopCapturerSource? source,
    bool includeSystemAudio = true,
    int height = 720,
    int fps = 30,
  }) async {
    if (_disposed || _isScreenSharing) return _isScreenSharing;

    _screenHeight = height;
    _screenFps = fps;

    if (Platform.isAndroid) {
      onError?.call(
        'Android 14+ sürümünde ekran paylaşımı geçici olarak kapalıdır; lütfen Birlikte İzle veya PC ekran paylaşımını kullanın.',
      );
      return false;
    }

    try {
      final Map<String, dynamic> constraints;
      if (Platform.isWindows) {
        final selectedId = source?.id;
        constraints = <String, dynamic>{
          'video': selectedId != null
              ? <String, dynamic>{
                  'deviceId': <String, dynamic>{'exact': selectedId},
                  'mandatory': <String, dynamic>{'frameRate': fps},
                }
              : true,
          'audio': includeSystemAudio,
        };
      } else {
        constraints = <String, dynamic>{'video': true, 'audio': false};
      }

      MediaStream stream;
      try {
        stream = await navigator.mediaDevices.getDisplayMedia(constraints);
      } catch (_) {
        if (Platform.isWindows && includeSystemAudio) {
          final videoOnlyConstraints = Map<String, dynamic>.from(constraints)
            ..['audio'] = false;
          stream = await navigator.mediaDevices
              .getDisplayMedia(videoOnlyConstraints);
        } else {
          rethrow;
        }
      }

      if (_disposed) {
        await _disposeStream(stream);
        return false;
      }

      _localScreenStream = stream;
      _isScreenSharing = true;

      for (final track in stream.getVideoTracks()) {
        track.onEnded = () => unawaited(stopScreenShare());
      }

      // Yerel paylaşım önizlemesini hemen aç ve streamId'yi önce bildir.
      onLocalScreenStreamChanged?.call(stream);

      try {
        await _rtdb.patch(
          'rooms/$roomCode/participants/$localPeerId',
          {'screenSharing': true, 'screenStreamId': stream.id},
        );
      } catch (_) {}

      for (final session in _sessions.values) {
        await _attachScreenStreamToSession(session, stream);
      }

      return true;
    } catch (e) {
      onError?.call('Ekran paylaşımı başlatılamadı: $e');
      return false;
    }
  }

  /// Aktif ekran paylaşımını durdurur ve tüm aktif eşlerden kaldırır.
  Future<void> stopScreenShare() async {
    if (!_isScreenSharing && _localScreenStream == null) return;

    _isScreenSharing = false;
    final stream = _localScreenStream;
    _localScreenStream = null;

    for (final session in _sessions.values) {
      final pc = session.pc;
      if (pc != null && session.screenSenders.isNotEmpty) {
        for (final sender in List<RTCRtpSender>.from(session.screenSenders)) {
          try {
            await pc.removeTrack(sender);
          } catch (_) {}
        }
        session.screenSenders.clear();
        await _renegotiateOffer(session);
      } else {
        session.screenSenders.clear();
      }
    }

    if (stream != null) {
      await _disposeStream(stream);
    }

    onLocalScreenStreamChanged?.call(null);

    try {
      await _rtdb.patch(
        'rooms/$roomCode/participants/$localPeerId',
        {'screenSharing': false, 'screenStreamId': null},
      );
    } catch (_) {}
  }

  Future<void> _attachScreenStreamToSession(
    _PeerSession session,
    MediaStream stream,
  ) async {
    final pc = session.pc;
    if (pc == null || _disposed) return;

    for (final track in stream.getTracks()) {
      final sender = await pc.addTrack(track, stream);
      session.screenSenders.add(sender);
      if (track.kind == 'video') {
        await _applyVideoSenderLimit(sender, isScreen: true);
      }
    }
    await _renegotiateOffer(session);
  }

  Future<void> _initLocalAudio() async {
    if (_localAudioStream != null && _localAudioTrack != null) {
      _localAudioTrack!.enabled = _micEnabled;
      return;
    }

    // Eşzamanlı çağrılarda aynı mikrofonu iki kez açmayı engelle.
    final pending = _initAudioFuture;
    if (pending != null) {
      await pending;
      if (_localAudioTrack != null) {
        _localAudioTrack!.enabled = _micEnabled;
      }
      return;
    }

    final future = _openLocalAudioOnce();
    _initAudioFuture = future;
    try {
      await future;
    } finally {
      _initAudioFuture = null;
    }
  }

  Future<void> _openLocalAudioOnce() async {
    final micId = _selectedMicDeviceId;

    // flutter_webrtc 0.12.x Windows'ta deviceId {'exact': ...} yok sayar;
    // gerçek giriş cihazını getUserMedia öncesi selectAudioInput ile seç.
    if (Platform.isWindows && micId != null && micId.isNotEmpty) {
      try {
        await Helper.selectAudioInput(micId);
      } catch (_) {}
    }

    final baseAudio = <String, dynamic>{
      'echoCancellation': _echoCancellation,
      'noiseSuppression': _noiseSuppression,
      'autoGainControl': true,
      'channelCount': 1,
    };

    MediaStream stream;
    if (!Platform.isWindows && micId != null && micId.isNotEmpty) {
      try {
        stream = await navigator.mediaDevices.getUserMedia(<String, dynamic>{
          'audio': {
            ...baseAudio,
            'deviceId': {'exact': micId},
          },
          'video': false,
        });
      } catch (_) {
        _selectedMicDeviceId = null;
        stream = await navigator.mediaDevices.getUserMedia(<String, dynamic>{
          'audio': baseAudio,
          'video': false,
        });
      }
    } else if (Platform.isWindows && micId != null && micId.isNotEmpty) {
      try {
        stream = await navigator.mediaDevices.getUserMedia(<String, dynamic>{
          'audio': {
            ...baseAudio,
            'optional': [
              {'sourceId': micId},
            ],
          },
          'video': false,
        });
      } catch (_) {
        _selectedMicDeviceId = null;
        stream = await navigator.mediaDevices.getUserMedia(<String, dynamic>{
          'audio': baseAudio,
          'video': false,
        });
      }
    } else {
      stream = await navigator.mediaDevices.getUserMedia(<String, dynamic>{
        'audio': baseAudio,
        'video': false,
      });
    }
    _localAudioStream = stream;

    final audioTracks = stream.getAudioTracks();
    if (audioTracks.isEmpty) {
      throw StateError('Mikrofon ses izi alınamadı.');
    }

    _localAudioTrack = audioTracks.first;
    _localAudioTrack!.enabled = _micEnabled;

    if (Platform.isAndroid) {
      try {
        await Helper.setSpeakerphoneOn(true);
      } catch (_) {}
    }
  }

  Future<void> _createPeerConnectionForSession(_PeerSession session) async {
    await _initLocalAudio();
    final config = await _iceServerService.buildRtcConfiguration();
    final pc = await createPeerConnection(config);

    // Event dinleyicilerini addTrack'ten önce bağla.
    pc.onTrack = (RTCTrackEvent event) {
      if (_disposed) return;

      if (event.track.kind == 'audio') {
        session.remoteAudioTracks.add(event.track);
        final vol = _deafened ? 0.0 : (_peerVolumes[session.remotePeerId] ?? 1.0);
        unawaited(
          Helper.setVolume(vol, event.track).catchError((_) {}),
        );
        return;
      }

      if (event.track.kind != 'video') return;
      final stream = event.streams.isNotEmpty ? event.streams.first : null;
      if (stream == null) return;

      final isCamera = session.remoteCameraStreamId != null &&
          stream.id == session.remoteCameraStreamId;
      final isScreen = session.remoteScreenStreamId != null &&
          stream.id == session.remoteScreenStreamId;

      if (isCamera ||
          (!isScreen &&
              session.remoteScreenStream == null &&
              session.remoteCameraStreamId != null)) {
        session.remoteCameraStream = stream;
        _emitRemoteCameraStreams();

        event.track.onEnded = () {
          if (_disposed) return;
          if (session.remoteCameraStream?.id == stream.id) {
            session.remoteCameraStream = null;
            _emitRemoteCameraStreams();
          }
        };
      } else {
        session.remoteScreenStream = stream;
        _emitRemoteScreenStreams();

        event.track.onEnded = () {
          if (_disposed) return;
          if (session.remoteScreenStream?.id == stream.id) {
            session.remoteScreenStream = null;
            _emitRemoteScreenStreams();
          }
        };
      }
    };

    pc.onRemoveStream = (MediaStream stream) {
      if (_disposed) return;
      if (session.remoteScreenStream?.id == stream.id) {
        session.remoteScreenStream = null;
        _emitRemoteScreenStreams();
      }
      if (session.remoteCameraStream?.id == stream.id) {
        session.remoteCameraStream = null;
        _emitRemoteCameraStreams();
      }
    };

    pc.onIceCandidate = (RTCIceCandidate candidate) {
      if (_disposed || candidate.candidate == null) return;
      unawaited(_sendIceCandidate(session, candidate));
    };

    pc.onConnectionState = (RTCPeerConnectionState state) {
      if (_disposed) return;
      switch (state) {
        case RTCPeerConnectionState.RTCPeerConnectionStateConnected:
          session.state = VoiceConnectionState.connected;
          unawaited(_applySessionSenderParameters(session));
          _emitAggregateState();
          break;
        case RTCPeerConnectionState.RTCPeerConnectionStateConnecting:
          session.state = VoiceConnectionState.connecting;
          _emitAggregateState();
          break;
        case RTCPeerConnectionState.RTCPeerConnectionStateDisconnected:
          session.state = VoiceConnectionState.reconnecting;
          _emitAggregateState();
          break;
        case RTCPeerConnectionState.RTCPeerConnectionStateFailed:
          session.state = VoiceConnectionState.failed;
          _emitAggregateState();
          break;
        case RTCPeerConnectionState.RTCPeerConnectionStateClosed:
        case RTCPeerConnectionState.RTCPeerConnectionStateNew:
          break;
      }
    };

    pc.onIceConnectionState = (RTCIceConnectionState state) {
      if (_disposed) return;
      if (state == RTCIceConnectionState.RTCIceConnectionStateConnected ||
          state == RTCIceConnectionState.RTCIceConnectionStateCompleted) {
        session.state = VoiceConnectionState.connected;
        unawaited(_applySessionSenderParameters(session));
        _emitAggregateState();
      } else if (state ==
          RTCIceConnectionState.RTCIceConnectionStateDisconnected) {
        session.state = VoiceConnectionState.reconnecting;
        _emitAggregateState();
      } else if (state == RTCIceConnectionState.RTCIceConnectionStateFailed) {
        session.state = VoiceConnectionState.failed;
        _emitAggregateState();
      }
    };

    // Tüm yerel ses/kamera/ekran izleri eklendikten sonra session.pc'yi yayınla
    // ve ready kilidini aç (offer gelirse sessiz answer oluşmasını engeller).
    final audioStream = _localAudioStream;
    final audioTrack = _localAudioTrack;
    if (audioStream != null && audioTrack != null) {
      session.audioSender = await pc.addTrack(audioTrack, audioStream);
    }

    final camStream = _localCameraStream;
    if (camStream != null && _camEnabled) {
      final camTracks = camStream.getVideoTracks();
      if (camTracks.isNotEmpty) {
        session.cameraSender = await pc.addTrack(camTracks.first, camStream);
      }
    }

    final screenStream = _localScreenStream;
    if (screenStream != null && _isScreenSharing) {
      session.screenSenders.clear();
      for (final screenTrack in screenStream.getTracks()) {
        final sender = await pc.addTrack(screenTrack, screenStream);
        session.screenSenders.add(sender);
      }
    }

    session.pc = pc;
    if (!session.ready.isCompleted) {
      session.ready.complete();
    }
  }

  void _listenToSessionSignaling(_PeerSession session) {
    session.signalSub = _rtdb.listen(_pairRoot(session.pairKey)).listen(
      (event) {
        if (_disposed || session.pc == null) return;
        unawaited(_handleSignalingEvent(session, event));
      },
      onError: (_) {},
    );

    session.remoteCandidatesSub = _rtdb
        .listen(_candidatesPath(session.pairKey, session.remotePeerId))
        .listen(
      (event) {
        if (_disposed || session.pc == null) return;
        unawaited(_handleRemoteCandidateEvent(session, event));
      },
      onError: (_) {},
    );
  }

  Future<void> _handleSignalingEvent(
    _PeerSession session,
    FirebaseSseEvent event,
  ) async {
    if (!event.isPut && !event.isPatch) return;
    final path = event.path;
    final data = event.data;

    if (path == '/' && data is Map) {
      if (data['offer'] is Map) {
        await _handleOffer(session, data['offer'] as Map);
      }
      if (data['answer'] is Map) {
        await _handleAnswer(session, data['answer'] as Map);
      }
      return;
    }

    if (path == '/offer' && data is Map) {
      await _handleOffer(session, data);
    } else if (path == '/answer' && data is Map) {
      await _handleAnswer(session, data);
    }
  }

  Future<void> _createAndSendOffer(_PeerSession session) async {
    final pc = session.pc;
    if (pc == null || _disposed) return;

    await _safeDelete(_offerPath(session.pairKey));
    await _safeDelete(_answerPath(session.pairKey));
    await _safeDelete(_candidatesPath(session.pairKey, localPeerId));

    await _renegotiateOffer(session);
  }

  Future<void> _renegotiateOffer(_PeerSession session) async {
    final pc = session.pc;
    if (pc == null || _disposed) return;

    // Çakışmayı (glare) önlemek için yalnızca kararlı (stable) durumda offer gönder;
    // aksi halde bekleyen yeniden müzakere bayrağını işaretle.
    if (pc.signalingState != null &&
        pc.signalingState != RTCSignalingState.RTCSignalingStateStable) {
      session.renegotiatePending = true;
      return;
    }

    try {
      final offer = await pc.createOffer({
        'offerToReceiveAudio': true,
        'offerToReceiveVideo': true,
      });
      final tunedSdp = tuneOpusSdp(
        offer.sdp ?? '',
        maxAverageBitrateBps: maxAudioBitrateBps,
      );
      final tunedOffer = RTCSessionDescription(tunedSdp, offer.type);

      await pc.setLocalDescription(tunedOffer);
      await _rtdb.set(_offerPath(session.pairKey), {
        'sdp': tunedOffer.sdp,
        'type': tunedOffer.type,
        'from': localPeerId,
        'createdAt': DateTime.now().millisecondsSinceEpoch,
      });
    } catch (e) {
      onError?.call('Bağlantı eşitlemesi başarısız: $e');
    }
  }

  Future<void> _handleOffer(
    _PeerSession session,
    Map<dynamic, dynamic> offerMap,
  ) async {
    if (_disposed || offerMap['from'] != session.remotePeerId) return;

    final createdAt = offerMap['createdAt'] is int
        ? offerMap['createdAt'] as int
        : 0;
    if (createdAt != 0 && createdAt <= session.lastHandledOfferCreatedAt) {
      return;
    }

    final sdp = offerMap['sdp'];
    final type = offerMap['type'];
    if (sdp is! String || type is! String) return;

    final previous = session.lastHandledOfferCreatedAt;
    session.lastHandledOfferCreatedAt = createdAt == 0 ? 1 : createdAt;

    // addTrack tamamlanmadan offer işlenirse sessiz answer oluşmasını engelle.
    await session.ready.future;
    final pc = session.pc;
    if (_disposed || pc == null) return;

    try {
      if (!session.remoteDescriptionSet) {
        await _safeDelete(_candidatesPath(session.pairKey, localPeerId));
      }

      if (pc.signalingState ==
          RTCSignalingState.RTCSignalingStateHaveLocalOffer) {
        // Çakışma anında küçük peerId (caller) öncelikli olsun; callee rollback yapsın.
        if (session.isCaller) return;
        try {
          await pc.setLocalDescription(RTCSessionDescription('', 'rollback'));
        } catch (_) {}
      }

      await pc.setRemoteDescription(RTCSessionDescription(sdp, type));
      session.remoteDescriptionSet = true;
      await _flushPendingCandidates(session);

      final answer = await pc.createAnswer({
        'offerToReceiveAudio': true,
        'offerToReceiveVideo': true,
      });
      final tunedSdp = tuneOpusSdp(
        answer.sdp ?? '',
        maxAverageBitrateBps: maxAudioBitrateBps,
      );
      final tunedAnswer = RTCSessionDescription(tunedSdp, answer.type);

      await pc.setLocalDescription(tunedAnswer);
      await _rtdb.set(_answerPath(session.pairKey), {
        'sdp': tunedAnswer.sdp,
        'type': tunedAnswer.type,
        'from': localPeerId,
        'createdAt': DateTime.now().millisecondsSinceEpoch,
      });

      // Yeni katılan taraf (caller) bağlantıyı açmadan önce yerel kamera/ekran
      // zaten açıksa, sonradan katılanın kesin görmesi için yeniden müzakere et.
      if (_camEnabled || _isScreenSharing) {
        unawaited(
          Future<void>.delayed(
            const Duration(milliseconds: 600),
            () {
              if (!_disposed &&
                  session.pc != null &&
                  (_camEnabled || _isScreenSharing)) {
                return _renegotiateOffer(session);
              }
              return null;
            },
          ),
        );
      }
    } catch (e) {
      session.lastHandledOfferCreatedAt = previous;
      session.state = VoiceConnectionState.failed;
      _emitAggregateState();
      onError?.call('Ses daveti yanıtlanamadı: $e');
    }
  }

  Future<void> _handleAnswer(
    _PeerSession session,
    Map<dynamic, dynamic> answerMap,
  ) async {
    if (_disposed || answerMap['from'] != session.remotePeerId) return;

    final createdAt = answerMap['createdAt'] is int
        ? answerMap['createdAt'] as int
        : 0;
    if (createdAt != 0 && createdAt <= session.lastHandledAnswerCreatedAt) {
      return;
    }

    final sdp = answerMap['sdp'];
    final type = answerMap['type'];
    final pc = session.pc;
    if (sdp is! String || type is! String || pc == null) return;

    if (pc.signalingState != null &&
        pc.signalingState !=
            RTCSignalingState.RTCSignalingStateHaveLocalOffer) {
      return;
    }

    final previous = session.lastHandledAnswerCreatedAt;
    session.lastHandledAnswerCreatedAt = createdAt == 0 ? 1 : createdAt;

    try {
      await pc.setRemoteDescription(RTCSessionDescription(sdp, type));
      session.remoteDescriptionSet = true;
      await _flushPendingCandidates(session);

      if (session.renegotiatePending) {
        session.renegotiatePending = false;
        unawaited(_renegotiateOffer(session));
      }
    } catch (e) {
      session.lastHandledAnswerCreatedAt = previous;
      session.state = VoiceConnectionState.failed;
      _emitAggregateState();
      onError?.call('Ses yanıtı işlenemedi: $e');
    }
  }

  Future<void> _handleRemoteCandidateEvent(
    _PeerSession session,
    FirebaseSseEvent event,
  ) async {
    if (!event.isPut && !event.isPatch) return;
    final data = event.data;
    if (data == null) return;

    if (event.path == '/' && data is Map) {
      for (final entry in data.entries) {
        if (entry.value is Map) {
          await _addCandidateOnce(
            session,
            entry.key.toString(),
            entry.value as Map,
          );
        }
      }
      return;
    }

    final key = event.path.replaceFirst('/', '');
    if (key.isNotEmpty && data is Map) {
      await _addCandidateOnce(session, key, data);
    }
  }

  Future<void> _addCandidateOnce(
    _PeerSession session,
    String key,
    Map<dynamic, dynamic> map,
  ) async {
    if (session.processedCandidateKeys.contains(key)) return;
    session.processedCandidateKeys.add(key);

    final candidateStr = map['candidate'];
    if (candidateStr is! String || candidateStr.isEmpty) return;

    final candidate = RTCIceCandidate(
      candidateStr,
      map['sdpMid'] as String?,
      map['sdpMLineIndex'] is int ? map['sdpMLineIndex'] as int : null,
    );

    if (!session.remoteDescriptionSet || session.pc == null) {
      session.pendingRemoteCandidates.add(candidate);
      return;
    }

    try {
      await session.pc!.addCandidate(candidate);
    } catch (_) {}
  }

  Future<void> _flushPendingCandidates(_PeerSession session) async {
    final pc = session.pc;
    if (pc == null || session.pendingRemoteCandidates.isEmpty) return;

    final list = List<RTCIceCandidate>.from(session.pendingRemoteCandidates);
    session.pendingRemoteCandidates.clear();
    for (final candidate in list) {
      try {
        await pc.addCandidate(candidate);
      } catch (_) {}
    }
  }

  Future<void> _sendIceCandidate(
    _PeerSession session,
    RTCIceCandidate candidate,
  ) async {
    try {
      await _rtdb.push(_candidatesPath(session.pairKey, localPeerId), {
        'candidate': candidate.candidate,
        'sdpMid': candidate.sdpMid,
        'sdpMLineIndex': candidate.sdpMLineIndex,
      });
    } catch (_) {}
  }

  void _startSpeakingPolling() {
    if (_speakingTimer != null) return;
    _speakingTimer = Timer.periodic(
      const Duration(milliseconds: 250),
      (_) => unawaited(_pollSpeakingLevels()),
    );
  }

  void _stopSpeakingPolling() {
    _speakingTimer?.cancel();
    _speakingTimer = null;
    if (_speakingPeerIds.isNotEmpty) {
      _speakingPeerIds = {};
      onSpeakingPeersChanged?.call(const {});
    }
  }

  Future<void> _pollSpeakingLevels() async {
    if (_disposed || _sessions.isEmpty) return;

    const threshold = 0.015;
    final nextSpeaking = <String>{};

    for (final session in List<_PeerSession>.from(_sessions.values)) {
      final pc = session.pc;
      if (pc == null) continue;
      try {
        final reports = await pc.getStats();
        for (final report in reports) {
          final values = report.values;
          final type = report.type;

          // Yerel mikrofon ses seviyesi
          if (_micEnabled &&
              type == 'media-source' &&
              values['kind'] == 'audio') {
            final level = _asDouble(values['audioLevel']) ?? 0;
            if (level > threshold) {
              nextSpeaking.add(localPeerId);
            }
          }

          // Karşı taraf ses seviyesi
          if (type == 'inbound-rtp' &&
              (values['kind'] == 'audio' || values['mediaType'] == 'audio')) {
            final level = _asDouble(values['audioLevel']) ?? 0;
            if (level > threshold) {
              nextSpeaking.add(session.remotePeerId);
            }
          }
        }
      } catch (_) {}
    }

    final changed = nextSpeaking.length != _speakingPeerIds.length ||
        !nextSpeaking.containsAll(_speakingPeerIds);
    if (changed && !_disposed) {
      _speakingPeerIds = nextSpeaking;
      onSpeakingPeersChanged?.call(Set<String>.unmodifiable(nextSpeaking));
    }
  }

  void _startStatsPolling() {
    if (_statsTimer != null) return;
    _lastBytesSent = 0;
    _lastBytesReceived = 0;
    _lastStatsTimestamp = null;

    _statsTimer = Timer.periodic(
      const Duration(seconds: 1),
      (_) => unawaited(_collectStats()),
    );
  }

  void _stopStatsPolling() {
    _statsTimer?.cancel();
    _statsTimer = null;
    _lastBytesSent = 0;
    _lastBytesReceived = 0;
    _lastStatsTimestamp = null;
    onStatsUpdated?.call(ConnectionStats.empty);
  }

  Future<void> _collectStats() async {
    if (_disposed || _sessions.isEmpty) return;

    int totalSent = 0;
    int totalReceived = 0;
    int? maxPingMs;

    for (final session in List<_PeerSession>.from(_sessions.values)) {
      final pc = session.pc;
      if (pc == null) continue;
      try {
        final reports = await pc.getStats();
        for (final report in reports) {
          final values = report.values;
          if (report.type == 'outbound-rtp') {
            final bytes = _asInt(values['bytesSent']);
            if (bytes != null) totalSent += bytes;
          } else if (report.type == 'inbound-rtp') {
            final bytes = _asInt(values['bytesReceived']);
            if (bytes != null) totalReceived += bytes;
          } else if (report.type == 'candidate-pair' &&
              values['state'] == 'succeeded' &&
              (values['nominated'] == true || values['selected'] == true)) {
            final rttSec = _asDouble(values['currentRoundTripTime']);
            if (rttSec != null) {
              final ms = (rttSec * 1000).round();
              if (maxPingMs == null || ms > maxPingMs) {
                maxPingMs = ms;
              }
            }
          }
        }
      } catch (_) {}
    }

    final now = DateTime.now();
    double uploadKBps = 0;
    double downloadKBps = 0;

    final prevTime = _lastStatsTimestamp;
    if (prevTime != null) {
      final elapsedSec = now.difference(prevTime).inMilliseconds / 1000.0;
      if (elapsedSec > 0) {
        final deltaSent = (totalSent - _lastBytesSent).clamp(0, totalSent);
        final deltaRecv =
            (totalReceived - _lastBytesReceived).clamp(0, totalReceived);
        uploadKBps = (deltaSent / 1024.0) / elapsedSec;
        downloadKBps = (deltaRecv / 1024.0) / elapsedSec;
      }
    }

    _lastBytesSent = totalSent;
    _lastBytesReceived = totalReceived;
    _lastStatsTimestamp = now;

    if (!_disposed) {
      onStatsUpdated?.call(
        ConnectionStats(
          uploadKBps: uploadKBps,
          downloadKBps: downloadKBps,
          pingMs: maxPingMs,
        ),
      );
    }
  }

  int? _asInt(dynamic value) {
    if (value is int) return value;
    if (value is double) return value.round();
    if (value is String) return int.tryParse(value);
    return null;
  }

  double? _asDouble(dynamic value) {
    if (value is double) return value;
    if (value is int) return value.toDouble();
    if (value is String) return double.tryParse(value);
    return null;
  }

  /// SDP içindeki Opus `fmtp` satırını ultra net/tasarruflu ses için ayarlar.
  static String tuneOpusSdp(
    String sdp, {
    int maxAverageBitrateBps = 48000,
  }) {
    if (sdp.isEmpty) return sdp;

    final clampedBitrate = maxAverageBitrateBps.clamp(16000, 64000);
    final lines = sdp.split('\r\n');

    String? opusPayloadType;
    final opusRegex =
        RegExp(r'^a=rtpmap:(\d+)\s+opus/48000', caseSensitive: false);
    for (final line in lines) {
      final match = opusRegex.firstMatch(line);
      if (match != null) {
        opusPayloadType = match.group(1);
        break;
      }
    }

    if (opusPayloadType == null) return sdp;

    final fmtpPrefix = 'a=fmtp:$opusPayloadType ';
    final targetParams = <String, String>{
      'minptime': '10',
      'useinbandfec': '1',
      'usedtx': '0',
      'stereo': '0',
      'maxaveragebitrate': '$clampedBitrate',
    };

    bool fmtpUpdated = false;
    for (var i = 0; i < lines.length; i++) {
      final line = lines[i];
      if (!line.startsWith(fmtpPrefix)) continue;

      final paramStr = line.substring(fmtpPrefix.length).trim();
      final params = <String, String>{};
      if (paramStr.isNotEmpty) {
        for (final pair in paramStr.split(';')) {
          final idx = pair.indexOf('=');
          if (idx > 0) {
            params[pair.substring(0, idx).trim()] =
                pair.substring(idx + 1).trim();
          }
        }
      }

      params.addAll(targetParams);
      final merged = params.entries.map((e) => '${e.key}=${e.value}').join(';');
      lines[i] = '$fmtpPrefix$merged';
      fmtpUpdated = true;
      break;
    }

    if (!fmtpUpdated) {
      final rtpmapIndex = lines.indexWhere(
        (l) => l.startsWith('a=rtpmap:$opusPayloadType '),
      );
      if (rtpmapIndex != -1) {
        final merged =
            targetParams.entries.map((e) => '${e.key}=${e.value}').join(';');
        lines.insert(rtpmapIndex + 1, '$fmtpPrefix$merged');
      }
    }

    return lines.join('\r\n');
  }

  Future<void> _closeSession(
    String remotePeerId, {
    required bool clearRemoteData,
  }) async {
    final session = _sessions.remove(remotePeerId);
    if (session == null) return;

    await session.signalSub?.cancel();
    session.signalSub = null;
    await session.remoteCandidatesSub?.cancel();
    session.remoteCandidatesSub = null;

    final pc = session.pc;
    session.pc = null;
    if (!session.ready.isCompleted) {
      session.ready.complete();
    }
    session.audioSender = null;
    session.cameraSender = null;
    session.remoteAudioTracks.clear();
    session.screenSenders.clear();

    if (session.remoteCameraStream != null) {
      session.remoteCameraStream = null;
      _emitRemoteCameraStreams();
    }
    if (session.remoteScreenStream != null) {
      session.remoteScreenStream = null;
      _emitRemoteScreenStreams();
    }

    if (pc != null) {
      try {
        await pc.close();
      } catch (_) {}
    }

    if (clearRemoteData) {
      await _safeDelete(_pairRoot(session.pairKey));
    }

    _emitAggregateState();
  }

  Future<void> _disposeStream(MediaStream stream) async {
    for (final track in stream.getTracks()) {
      try {
        await track.stop();
      } catch (_) {}
    }
    try {
      await stream.dispose();
    } catch (_) {}
  }

  Future<void> _safeDelete(String path) async {
    try {
      await _rtdb.delete(path);
    } catch (_) {}
  }

  /// Tüm mesh bağlantılarını, mikrofon/kamera/ekran akışlarını ve sinyalleşmeyi temizler.
  Future<void> dispose() async {
    if (_disposed) return;
    _disposed = true;

    _stopStatsPolling();
    _stopSpeakingPolling();
    await stopMicTest();

    _camEnabled = false;
    final camStream = _localCameraStream;
    _localCameraStream = null;
    if (camStream != null) {
      await _disposeStream(camStream);
    }

    _isScreenSharing = false;
    final screenStream = _localScreenStream;
    _localScreenStream = null;
    if (screenStream != null) {
      await _disposeStream(screenStream);
    }

    final peerIds = List<String>.from(_sessions.keys);
    for (final id in peerIds) {
      await _closeSession(id, clearRemoteData: true);
    }

    final track = _localAudioTrack;
    _localAudioTrack = null;
    if (track != null) {
      try {
        await track.stop();
      } catch (_) {}
    }

    final audioStream = _localAudioStream;
    _localAudioStream = null;
    if (audioStream != null) {
      try {
        await audioStream.dispose();
      } catch (_) {}
    }

    _iceServerService.dispose();
  }
}
