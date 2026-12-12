import 'dart:async';
import 'dart:convert';
import 'dart:io' show Platform;

import 'package:flutter/services.dart';
import 'package:flutter_webrtc/flutter_webrtc.dart';
import 'package:material_ui/material_ui.dart';
import 'package:permission_handler/permission_handler.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:window_manager/window_manager.dart';

import '../main.dart';
import '../services/background_service.dart';
import '../services/chat_service.dart';
import '../services/firebase_rtdb_service.dart';
import '../services/history_service.dart';
import '../services/music_bot_service.dart';
import '../services/presence_utils.dart';
import '../services/profile_service.dart';
import '../services/update_service.dart';
import '../services/watch_party_service.dart';
import '../services/webrtc_voice_service.dart';
import '../widgets/screen_share_picker_dialog.dart';
import '../widgets/update_dialog.dart';
import '../widgets/watch_party_panel.dart';

enum _CameraLayout { corner, side, mini }

enum _CameraCrop { left, center, right }

enum _OpenDrawer { none, chat, music, history, settings }

enum _KeybindTarget { none, ptt, mic, deafen, camera }

class _Participant {
  final String peerId;
  final String name;
  final String? avatarBase64;
  final bool online;
  final bool micEnabled;
  final bool camEnabled;
  final String? camStreamId;
  final String? screenStreamId;

  const _Participant({
    required this.peerId,
    required this.name,
    this.avatarBase64,
    required this.online,
    this.micEnabled = true,
    this.camEnabled = false,
    this.camStreamId,
    this.screenStreamId,
  });

  Uint8List? get avatarBytes {
    final raw = avatarBase64;
    if (raw == null || raw.isEmpty) return null;
    try {
      return base64Decode(raw);
    } catch (_) {
      return null;
    }
  }

  factory _Participant.fromMap(String peerId, Map<dynamic, dynamic> map) {
    return _Participant(
      peerId: peerId,
      name: (map['name'] as String?)?.trim().isNotEmpty == true
          ? (map['name'] as String).trim()
          : 'Misafir',
      avatarBase64: map['avatarBase64'] as String?,
      online: map['online'] as bool? ?? true,
      micEnabled: map['micEnabled'] as bool? ?? true,
      camEnabled: map['camEnabled'] as bool? ?? false,
      camStreamId: map['camStreamId'] as String?,
      screenStreamId: map['screenStreamId'] as String?,
    );
  }
}

class RoomScreen extends StatefulWidget {
  const RoomScreen({
    super.key,
    required this.roomCode,
    this.roomTitle = 'Çizginin Dünyası',
    required this.peerId,
    required this.userName,
    this.avatarBase64,
  });

  final String roomCode;
  final String roomTitle;
  final String peerId;
  final String userName;
  final String? avatarBase64;

  @override
  State<RoomScreen> createState() => _RoomScreenState();
}

class _RoomScreenState extends State<RoomScreen>
    with SingleTickerProviderStateMixin, WidgetsBindingObserver {
  static const String _prefCamLayoutKey = 'chatline_camera_layout';
  static const String _prefCamScaleKey = 'chatline_camera_scale';
  static const String _prefCamCropKey = 'chatline_camera_crop';
  static const String _prefMicDeviceKey = 'chatline_mic_device_id';
  static const String _prefCamDeviceKey = 'chatline_cam_device_id';
  static const String _prefOutDeviceKey = 'chatline_audio_output_id';
  static const String _prefPttEnabledKey = 'chatline_ptt_enabled';
  static const String _prefPttKeyIdKey = 'chatline_ptt_key_id';
  static const String _prefPttKeyLabelKey = 'chatline_ptt_key_label';
  static const String _prefMicKeyIdKey = 'chatline_mic_key_id';
  static const String _prefMicKeyLabelKey = 'chatline_mic_key_label';
  static const String _prefDeafenKeyIdKey = 'chatline_deafen_key_id';
  static const String _prefDeafenKeyLabelKey = 'chatline_deafen_key_label';
  static const String _prefCamKeyIdKey = 'chatline_cam_key_id';
  static const String _prefCamKeyLabelKey = 'chatline_cam_key_label';
  static const String _prefNoiseKey = 'chatline_noise_suppression';
  static const String _prefEchoKey = 'chatline_echo_cancellation';

  final _rtdb = FirebaseRtdbService();
  final Map<String, _Participant> _participants = {};

  late final WebRtcVoiceService _voiceService;
  late final WatchPartyService _watchPartyService;
  late final ChatService _chatService;
  late final MusicBotService _musicBotService;
  final _watchPartyKey = GlobalKey<WatchPartyPanelState>();
  final _chatInputController = TextEditingController();
  final _chatScrollController = ScrollController();
  final _musicUrlController = TextEditingController();
  final _musicTitleController = TextEditingController();
  final _updateService = UpdateService();

  final _localCameraRenderer = RTCVideoRenderer();
  final Map<String, RTCVideoRenderer> _remoteCameraRenderers = {};
  final _localScreenRenderer = RTCVideoRenderer();
  final _remoteScreenRenderer = RTCVideoRenderer();

  StreamSubscription<FirebaseSseEvent>? _sseSubscription;
  StreamSubscription<FirebaseSseEvent>? _versionSub;
  late final AnimationController _pulseController;

  Timer? _autoHideTimer;
  Timer? _heartbeatTimer;
  int _heartbeatTick = 0;
  bool _controlsVisible = true;
  bool _isFullscreen = false;
  bool _isMiniPopout = false;
  double _camScale = 1.0;
  Offset? _camDragOffset;

  _CameraLayout _cameraLayout = _CameraLayout.corner;
  _CameraCrop _cameraCrop = _CameraCrop.center;
  _OpenDrawer _openDrawer = _OpenDrawer.none;
  String? _focusedCameraPeerId;

  List<ChatMessage> _messages = const [];
  List<HistoryEntry> _history = const [];
  MusicBotState _musicState = MusicBotState.empty;
  Duration _musicPosition = Duration.zero;
  Duration _musicDuration = Duration.zero;
  double _musicLocalVolume = 0.45;

  bool _isLeaving = false;
  bool _micPermissionGranted = true;
  bool _isCheckingUpdate = false;
  bool _hasLocalCamera = false;
  bool _hasLocalScreen = false;
  bool _hasRemoteScreen = false;
  bool _showSelfScreenPreview = false;
  String? _remoteScreenOwnerPeerId;
  bool _renderersReady = false;
  List<MediaDeviceInfo> _audioInputs = const [];
  String? _selectedAudioInputId;
  List<MediaDeviceInfo> _audioOutputs = const [];
  String? _selectedAudioOutputId;
  List<MediaDeviceInfo> _videoInputs = const [];
  String? _selectedVideoInputId;
  bool _isMicTesting = false;
  double _micTestLevel = 0.0;
  double _micTestVolume = 1.0;
  String? _currentVersion;
  UpdateInfo? _availableUpdate;

  VoiceConnectionState _voiceState = VoiceConnectionState.idle;
  ConnectionStats _stats = ConnectionStats.empty;
  Set<String> _speakingPeerIds = const {};
  WatchPartyState? _remoteWatchPartyState;

  bool _micEnabled = true;
  bool _deafened = false;
  bool _noiseSuppression = true;
  bool _echoCancellation = true;
  bool _pttEnabled = false;
  _KeybindTarget _bindingTarget = _KeybindTarget.none;
  int _pttKeyId = LogicalKeyboardKey.keyV.keyId;
  String _pttKeyLabel = 'V';
  int _micKeyId = LogicalKeyboardKey.keyM.keyId;
  String _micKeyLabel = 'M';
  int _deafenKeyId = LogicalKeyboardKey.keyD.keyId;
  String _deafenKeyLabel = 'D';
  int _camKeyId = LogicalKeyboardKey.keyC.keyId;
  String _camKeyLabel = 'C';
  bool _camEnabled = false;
  bool _screenShareEnabled = false;
  bool _watchPartyEnabled = false;
  String? _localAvatarBase64;

  String get _participantsPath => 'rooms/${widget.roomCode}/participants';
  String get _myParticipantPath => '$_participantsPath/${widget.peerId}';

  bool get _isStageActive =>
      _watchPartyEnabled ||
      (_renderersReady && (_hasRemoteScreen || _hasLocalScreen));

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    HardwareKeyboard.instance.addHandler(_handleHardwareKey);

    _pulseController = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 1200),
    )..repeat(reverse: true);

    _localAvatarBase64 = widget.avatarBase64;
    _participants[widget.peerId] = _Participant(
      peerId: widget.peerId,
      name: widget.userName,
      avatarBase64: widget.avatarBase64,
      online: true,
      micEnabled: _micEnabled,
    );

    _voiceService = WebRtcVoiceService(
      roomCode: widget.roomCode,
      localPeerId: widget.peerId,
      rtdb: _rtdb,
      onStateChanged: (state) {
        if (!mounted) return;
        setState(() => _voiceState = state);
      },
      onError: (message) {
        if (!mounted) return;
        _showToast(message, durationSeconds: 4);
      },
      onLocalCameraStreamChanged: (stream) {
        if (!mounted) return;
        unawaited(() async {
          if (!_renderersReady) {
            await _localCameraRenderer.initialize();
          }
          _localCameraRenderer.srcObject = stream;
          if (!mounted) return;
          setState(() {
            _hasLocalCamera = stream != null;
            _camEnabled = stream != null;
          });
        }());
      },
      onRemoteCameraStreamsChanged: (streams) {
        unawaited(_syncRemoteCameraRenderers(streams));
      },
      onLocalScreenStreamChanged: (stream) {
        if (!mounted) return;
        unawaited(() async {
          if (!_renderersReady) {
            await _localScreenRenderer.initialize();
          }
          _localScreenRenderer.srcObject = stream;
          if (!mounted) return;
          setState(() {
            _hasLocalScreen = stream != null;
            _screenShareEnabled = stream != null;
            if (stream == null) _showSelfScreenPreview = false;
          });
          _resetAutoHideTimer();
        }());
      },
      onRemoteScreenStreamsChanged: (streams) {
        if (!mounted) return;
        if (streams.isEmpty) {
          _remoteScreenRenderer.srcObject = null;
          setState(() {
            _hasRemoteScreen = false;
            _remoteScreenOwnerPeerId = null;
          });
          _resetAutoHideTimer();
          return;
        }
        final first = streams.entries.first;
        _remoteScreenRenderer.srcObject = first.value;
        setState(() {
          _hasRemoteScreen = true;
          _remoteScreenOwnerPeerId = first.key;
        });
        _resetAutoHideTimer();
      },
      onStatsUpdated: (stats) {
        if (!mounted) return;
        setState(() => _stats = stats);
      },
      onSpeakingPeersChanged: (speakingIds) {
        if (!mounted) return;
        setState(() => _speakingPeerIds = speakingIds);
      },
      onMicTestLevelChanged: (level) {
        if (!mounted) return;
        setState(() => _micTestLevel = level);
      },
    );

    _watchPartyService = WatchPartyService(
      roomCode: widget.roomCode,
      localPeerId: widget.peerId,
      rtdb: _rtdb,
      onRemoteStateChanged: (state) {
        if (!mounted) return;
        setState(() {
          _remoteWatchPartyState = state;
          if (state.active) {
            _watchPartyEnabled = true;
          } else if (_watchPartyEnabled && state.url.isEmpty) {
            _watchPartyEnabled = false;
          }
        });
        unawaited(_watchPartyKey.currentState?.applyRemoteState(state));
        _resetAutoHideTimer();
      },
    )..startListening();

    _chatService = ChatService(
      roomCode: widget.roomCode,
      localPeerId: widget.peerId,
      localUserName: widget.userName,
      rtdb: _rtdb,
      onMessagesUpdated: (messages) {
        if (!mounted) return;
        setState(() => _messages = messages);
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (_chatScrollController.hasClients) {
            _chatScrollController.animateTo(
              _chatScrollController.position.maxScrollExtent,
              duration: const Duration(milliseconds: 220),
              curve: Curves.easeOut,
            );
          }
        });
      },
    )..startListening();

    _musicBotService = MusicBotService(
      roomCode: widget.roomCode,
      localPeerId: widget.peerId,
      localUserName: widget.userName,
      rtdb: _rtdb,
      onStateChanged: (state) {
        if (!mounted) return;
        setState(() => _musicState = state);
      },
      onProgressChanged: (pos, dur) {
        if (!mounted) return;
        setState(() {
          _musicPosition = pos;
          _musicDuration = dur;
        });
      },
    );
    unawaited(() async {
      await _musicBotService.initialize();
      if (mounted) {
        setState(() => _musicLocalVolume = _musicBotService.localVolume);
      }
    }());

    unawaited(_loadLocalPreferences());
    unawaited(_initRenderers());
    unawaited(_initUpdateChecker());
    _startListening();
    _startHeartbeat();
    unawaited(_initializePermissionsAndServices());
  }

  void _startHeartbeat() {
    _heartbeatTimer?.cancel();
    unawaited(_sendHeartbeat());
    _heartbeatTimer = Timer.periodic(
      PresenceUtils.heartbeatInterval,
      (_) {
        _heartbeatTick++;
        unawaited(_sendHeartbeat());
        if (_heartbeatTick % 2 == 0) {
          unawaited(_pruneRemoteStale());
        }
      },
    );
  }

  Future<void> _sendHeartbeat() async {
    if (_isLeaving || !mounted) return;
    try {
      await _rtdb.patch(_myParticipantPath, {
        'lastSeen': DateTime.now().millisecondsSinceEpoch,
        'online': true,
      });
    } catch (_) {}
  }

  Future<void> _pruneRemoteStale() async {
    if (_isLeaving || !mounted) return;
    try {
      final raw = await _rtdb.get(_participantsPath);
      if (raw is! Map) return;
      final deadIds = await PresenceUtils.pruneStale(
        rtdb: _rtdb,
        roomCode: widget.roomCode,
        rawParticipants: raw,
        ignorePeerId: widget.peerId,
      );
      if (deadIds.isNotEmpty && mounted) {
        setState(() {
          for (final id in deadIds) {
            _participants.remove(id);
          }
        });
        _syncVoiceConnection();
      }
    } catch (_) {}
  }

  Future<void> _loadLocalPreferences() async {
    final prefs = await SharedPreferences.getInstance();
    final savedLayout = prefs.getString(_prefCamLayoutKey);
    final savedScale = prefs.getDouble(_prefCamScaleKey) ?? 1.0;
    final savedCrop = prefs.getString(_prefCamCropKey);
    final savedMicId = prefs.getString(_prefMicDeviceKey);
    final savedCamId = prefs.getString(_prefCamDeviceKey);
    final savedOutId = prefs.getString(_prefOutDeviceKey);
    final savedPttEnabled = prefs.getBool(_prefPttEnabledKey) ?? false;
    final savedPttKeyId = prefs.getInt(_prefPttKeyIdKey);
    final savedPttKeyLabel = prefs.getString(_prefPttKeyLabelKey);
    final savedMicKeyId = prefs.getInt(_prefMicKeyIdKey);
    final savedMicKeyLabel = prefs.getString(_prefMicKeyLabelKey);
    final savedDeafenKeyId = prefs.getInt(_prefDeafenKeyIdKey);
    final savedDeafenKeyLabel = prefs.getString(_prefDeafenKeyLabelKey);
    final savedCamKeyId = prefs.getInt(_prefCamKeyIdKey);
    final savedCamKeyLabel = prefs.getString(_prefCamKeyLabelKey);
    final savedNoise = prefs.getBool(_prefNoiseKey) ?? true;
    final savedEcho = prefs.getBool(_prefEchoKey) ?? true;

    _voiceService.configureInitialAudio(
      micDeviceId: savedMicId,
      cameraDeviceId: savedCamId,
      noiseSuppression: savedNoise,
      echoCancellation: savedEcho,
    );
    if (savedOutId != null && savedOutId.isNotEmpty) {
      unawaited(_voiceService.setAudioOutputDevice(savedOutId));
    }

    final entries = await HistoryService.load();
    await HistoryService.add(
      title: widget.roomTitle,
      roomCode: widget.roomCode,
    );
    final updatedEntries = await HistoryService.load();

    if (!mounted) return;
    setState(() {
      _selectedAudioInputId = savedMicId;
      _selectedVideoInputId = savedCamId;
      _selectedAudioOutputId = savedOutId;
      _pttEnabled = savedPttEnabled;
      _noiseSuppression = savedNoise;
      _echoCancellation = savedEcho;
      if (savedPttKeyId != null) _pttKeyId = savedPttKeyId;
      if (savedPttKeyLabel != null && savedPttKeyLabel.isNotEmpty) {
        _pttKeyLabel = savedPttKeyLabel;
      }
      if (savedMicKeyId != null) _micKeyId = savedMicKeyId;
      if (savedMicKeyLabel != null && savedMicKeyLabel.isNotEmpty) {
        _micKeyLabel = savedMicKeyLabel;
      }
      if (savedDeafenKeyId != null) _deafenKeyId = savedDeafenKeyId;
      if (savedDeafenKeyLabel != null && savedDeafenKeyLabel.isNotEmpty) {
        _deafenKeyLabel = savedDeafenKeyLabel;
      }
      if (savedCamKeyId != null) _camKeyId = savedCamKeyId;
      if (savedCamKeyLabel != null && savedCamKeyLabel.isNotEmpty) {
        _camKeyLabel = savedCamKeyLabel;
      }
      if (_pttEnabled) _micEnabled = false;
      _camScale = savedScale.clamp(0.75, 2.5);
      _cameraCrop = switch (savedCrop) {
        'left' => _CameraCrop.left,
        'right' => _CameraCrop.right,
        _ => _CameraCrop.center,
      };
      _history = updatedEntries.isNotEmpty ? updatedEntries : entries;
      if (savedLayout == 'side') {
        _cameraLayout = _CameraLayout.side;
      } else if (savedLayout == 'mini') {
        _cameraLayout = _CameraLayout.mini;
      } else {
        _cameraLayout = _CameraLayout.corner;
      }
    });
  }

  Future<void> _saveCameraCrop(_CameraCrop crop) async {
    setState(() => _cameraCrop = crop);
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_prefCamCropKey, crop.name);
    final label = switch (crop) {
      _CameraCrop.left => 'Kamera odağı: Sol',
      _CameraCrop.center => 'Kamera odağı: Orta',
      _CameraCrop.right => 'Kamera odağı: Sağ',
    };
    _showToast(label);
  }

  /// 16:9 kameradan seçilen bölgeyi (Sol / Orta / Sağ) odaklayarak gösterir.
  Widget _buildCroppedCameraView(
    RTCVideoRenderer renderer, {
    required bool mirror,
  }) {
    final alignment = switch (_cameraCrop) {
      _CameraCrop.left => Alignment.centerLeft,
      _CameraCrop.center => Alignment.center,
      _CameraCrop.right => Alignment.centerRight,
    };
    final scale = _cameraCrop == _CameraCrop.center ? 1.0 : 1.55;

    return ClipRect(
      child: Transform.scale(
        scale: scale,
        alignment: alignment,
        child: RTCVideoView(
          renderer,
          mirror: mirror,
          objectFit: RTCVideoViewObjectFit.RTCVideoViewObjectFitCover,
        ),
      ),
    );
  }

  Widget _buildFocusedCameraStage() {
    final targetId = _focusedCameraPeerId!;
    final isLocal = targetId == widget.peerId;
    final renderer =
        isLocal ? _localCameraRenderer : _remoteCameraRenderers[targetId];

    if (!_renderersReady || renderer == null || renderer.srcObject == null) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && _focusedCameraPeerId == targetId) {
          setState(() => _focusedCameraPeerId = null);
        }
      });
      return const SizedBox.shrink();
    }

    final displayName = isLocal
        ? '${widget.userName} (Sen)'
        : (_participants[targetId]?.name ?? 'Misafir');

    return Container(
      color: Colors.black,
      child: Stack(
        fit: StackFit.expand,
        children: [
          GestureDetector(
            onTap: () => setState(() => _focusedCameraPeerId = null),
            child: _buildCroppedCameraView(renderer, mirror: isLocal),
          ),
          Positioned(
            left: 16,
            bottom: 78,
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 12,
                    vertical: 6,
                  ),
                  decoration: BoxDecoration(
                    color: ChatLineColors.bgDarkest.withValues(alpha: 0.82),
                    borderRadius: BorderRadius.circular(999),
                    border: Border.all(color: ChatLineColors.border),
                  ),
                  child: Text(
                    displayName,
                    style: const TextStyle(
                      color: ChatLineColors.textPrimary,
                      fontSize: 12.5,
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                ),
                const SizedBox(width: 8),
                ActionChip(
                  avatar: const Icon(Icons.close_fullscreen_rounded, size: 15),
                  label: const Text(
                    'Küçült',
                    style: TextStyle(fontSize: 12),
                  ),
                  onPressed: () => setState(() => _focusedCameraPeerId = null),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  Future<void> _saveCameraLayout(_CameraLayout layout) async {
    setState(() {
      _cameraLayout = layout;
      _camDragOffset = null;
    });
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_prefCamLayoutKey, layout.name);

    final label = switch (layout) {
      _CameraLayout.corner => 'Kamera düzeni: Köşe',
      _CameraLayout.side => 'Kamera düzeni: Yan Şerit',
      _CameraLayout.mini => 'Kamera düzeni: Mini Balon',
    };
    _showToast(label);
  }

  Future<void> _initRenderers() async {
    await _localCameraRenderer.initialize();
    await _localScreenRenderer.initialize();
    await _remoteScreenRenderer.initialize();
    if (!mounted) return;
    setState(() => _renderersReady = true);
  }

  Future<void> _syncRemoteCameraRenderers(
    Map<String, MediaStream> streams,
  ) async {
    final removedKeys = _remoteCameraRenderers.keys
        .where((peerId) => !streams.containsKey(peerId))
        .toList();
    for (final peerId in removedKeys) {
      final renderer = _remoteCameraRenderers.remove(peerId);
      if (renderer != null) {
        renderer.srcObject = null;
        await renderer.dispose();
      }
    }

    for (final entry in streams.entries) {
      var renderer = _remoteCameraRenderers[entry.key];
      if (renderer == null) {
        renderer = RTCVideoRenderer();
        await renderer.initialize();
        _remoteCameraRenderers[entry.key] = renderer;
      }
      renderer.srcObject = entry.value;
    }

    if (mounted) {
      setState(() {});
    }
  }

  Future<void> _initUpdateChecker() async {
    try {
      final version = await _updateService.getCurrentVersion();
      if (mounted) setState(() => _currentVersion = version);
    } catch (_) {}

    _versionSub = _rtdb.listen('app/latestVersion').listen(
      (event) {
        if (event.data is Map) {
          final remoteVersion = (event.data as Map)['version'];
          if (remoteVersion is String &&
              _currentVersion != null &&
              UpdateService.isNewerVersion(remoteVersion, _currentVersion!)) {
            unawaited(_checkForUpdates(manual: false));
          }
        }
      },
      onError: (_) {},
    );
  }

  Future<void> _checkForUpdates({required bool manual}) async {
    if (_isCheckingUpdate) return;
    setState(() => _isCheckingUpdate = true);

    try {
      final info = await _updateService.checkForUpdate();
      if (!mounted) return;
      setState(() {
        _availableUpdate = info;
        _isCheckingUpdate = false;
      });

      if (info != null && manual) {
        await showUpdateDialog(
          context,
          info: info,
          updateService: _updateService,
        );
      } else if (info == null && manual) {
        _showToast('Uygulama güncel!');
      }
    } catch (e) {
      if (!mounted) return;
      setState(() => _isCheckingUpdate = false);
      if (manual) {
        _showToast('Güncelleme kontrol edilemedi: $e', durationSeconds: 3);
      }
    }
  }

  /// İzinleri sıralı olarak ister (Android'de iki izin penceresi aynı anda
  /// açıldığında birinin iptal olmasını önler).
  Future<void> _initializePermissionsAndServices() async {
    await _ensureMicrophonePermission();
    if (!mounted || _isLeaving) return;

    if (_micPermissionGranted) {
      unawaited(_voiceService.ensureLocalAudioReady());
    }
    _syncVoiceConnection();

    await BackgroundService.startCallService(widget.roomCode);
  }

  Future<void> _ensureMicrophonePermission() async {
    if (!Platform.isAndroid) {
      _micPermissionGranted = true;
      return;
    }

    try {
      final current = await Permission.microphone.status;
      if (current.isGranted) {
        _micPermissionGranted = true;
        return;
      }

      final status = await Permission.microphone.request();
      _micPermissionGranted = status.isGranted;
    } catch (_) {
      _micPermissionGranted = false;
    }

    if (!mounted) return;
    if (!_micPermissionGranted) {
      _showToast(
        'Sesli sohbet için mikrofon izni gerekli.',
        durationSeconds: 4,
      );
    }
  }

  void _resetAutoHideTimer() {
    _autoHideTimer?.cancel();
    if (!_controlsVisible && mounted) {
      setState(() => _controlsVisible = true);
    }

    if (_isStageActive && _openDrawer == _OpenDrawer.none) {
      _autoHideTimer = Timer(const Duration(seconds: 3), () {
        if (!mounted || !_isStageActive || _openDrawer != _OpenDrawer.none) {
          return;
        }
        setState(() => _controlsVisible = false);
      });
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.detached) {
      unawaited(_removeParticipantQuietly());
    }
  }

  @override
  void dispose() {
    HardwareKeyboard.instance.removeHandler(_handleHardwareKey);
    WidgetsBinding.instance.removeObserver(this);
    _autoHideTimer?.cancel();
    _heartbeatTimer?.cancel();
    _pulseController.dispose();
    _chatInputController.dispose();
    _chatScrollController.dispose();
    _musicUrlController.dispose();
    _musicTitleController.dispose();
    unawaited(_sseSubscription?.cancel());
    unawaited(_versionSub?.cancel());
    unawaited(_watchPartyService.dispose());
    unawaited(_chatService.dispose());
    unawaited(_musicBotService.dispose());
    _updateService.dispose();
    _localCameraRenderer.srcObject = null;
    _localScreenRenderer.srcObject = null;
    _remoteScreenRenderer.srcObject = null;
    unawaited(_localCameraRenderer.dispose());
    for (final renderer in _remoteCameraRenderers.values) {
      renderer.srcObject = null;
      unawaited(renderer.dispose());
    }
    _remoteCameraRenderers.clear();
    unawaited(_localScreenRenderer.dispose());
    unawaited(_remoteScreenRenderer.dispose());
    if (_isFullscreen) {
      unawaited(_exitFullscreenMode());
    }
    if (_isMiniPopout && Platform.isWindows) {
      unawaited(_setMiniPopoutMode(false));
    }
    if (!_isLeaving) {
      unawaited(_cleanupAndDispose());
    } else {
      _rtdb.dispose();
    }
    super.dispose();
  }

  void _startListening() {
    // SSE bağlantısı kurulmadan önce mevcut katılımcıları anında yükle.
    unawaited(_fetchParticipantsOnce());

    _sseSubscription = _rtdb.listen(_participantsPath).listen(
      (event) {
        if (!mounted) return;
        setState(() => _applySseEvent(event));
        _syncVoiceConnection();
      },
      onError: (_) {},
    );
  }

  Future<void> _fetchParticipantsOnce() async {
    try {
      final raw = await _rtdb.get(_participantsPath);
      if (!mounted || raw is! Map) return;
      final now = DateTime.now().millisecondsSinceEpoch;
      final deadIds = <String>[];

      setState(() {
        raw.forEach((key, value) {
          final id = key.toString();
          if (value is Map) {
            if (id != widget.peerId &&
                PresenceUtils.isStale(value, nowMs: now)) {
              deadIds.add(id);
              _participants.remove(id);
            } else {
              _participants[id] = _Participant.fromMap(id, value);
            }
          }
        });
      });

      if (deadIds.isNotEmpty) {
        unawaited(
          PresenceUtils.pruneStale(
            rtdb: _rtdb,
            roomCode: widget.roomCode,
            rawParticipants: raw,
            ignorePeerId: widget.peerId,
          ),
        );
      }

      _syncVoiceConnection();
    } catch (_) {}
  }

  void _syncVoiceConnection() {
    if (!_micPermissionGranted || _isLeaving) return;

    final remotes = _remoteParticipants;
    unawaited(
      _voiceService.syncPeers(remotes.map((p) => p.peerId).toList()),
    );

    for (final remote in remotes) {
      _voiceService.updateRemoteStreamIdsForPeer(
        remote.peerId,
        cameraStreamId: remote.camStreamId,
        screenStreamId: remote.screenStreamId,
      );
    }
  }

  void _applySseEvent(FirebaseSseEvent event) {
    final path = event.path;
    final data = event.data;

    if (event.isPut) {
      if (path == '/') {
        final now = DateTime.now().millisecondsSinceEpoch;
        _participants.clear();
        if (data is Map) {
          data.forEach((key, value) {
            final id = key.toString();
            if (value is Map &&
                (id == widget.peerId ||
                    !PresenceUtils.isStale(value, nowMs: now))) {
              _participants[id] = _Participant.fromMap(id, value);
            }
          });
        }
        return;
      }

      final segments =
          path.split('/').where((segment) => segment.isNotEmpty).toList();
      if (segments.isEmpty) return;

      final targetPeerId = segments.first;
      if (segments.length == 1) {
        if (data == null) {
          _participants.remove(targetPeerId);
        } else if (data is Map) {
          if (targetPeerId != widget.peerId && PresenceUtils.isStale(data)) {
            _participants.remove(targetPeerId);
          } else {
            _participants[targetPeerId] =
                _Participant.fromMap(targetPeerId, data);
          }
        }
      } else if (segments.length == 2) {
        final field = segments[1];
        final existing = _participants[targetPeerId];
        if (existing != null) {
          _participants[targetPeerId] = _Participant(
            peerId: existing.peerId,
            name: field == 'name' && data is String ? data : existing.name,
            avatarBase64: field == 'avatarBase64'
                ? (data is String ? data : null)
                : existing.avatarBase64,
            online: field == 'online' && data is bool ? data : existing.online,
            micEnabled: field == 'micEnabled' && data is bool
                ? data
                : existing.micEnabled,
            camEnabled: field == 'camEnabled' && data is bool
                ? data
                : existing.camEnabled,
            camStreamId: field == 'camStreamId'
                ? (data is String ? data : null)
                : existing.camStreamId,
            screenStreamId: field == 'screenStreamId'
                ? (data is String ? data : null)
                : existing.screenStreamId,
          );
        }
      }
      return;
    }

    if (event.isPatch && data is Map) {
      if (path == '/') {
        data.forEach((key, value) {
          if (value == null) {
            _participants.remove(key.toString());
          } else if (value is Map) {
            _participants[key.toString()] =
                _Participant.fromMap(key.toString(), value);
          }
        });
      } else {
        final segments =
            path.split('/').where((segment) => segment.isNotEmpty).toList();
        if (segments.isEmpty) return;
        final targetPeerId = segments.first;
        final existing = _participants[targetPeerId];
        final name = data['name'] is String
            ? data['name'] as String
            : (existing?.name ?? 'Misafir');
        final online = data['online'] is bool
            ? data['online'] as bool
            : (existing?.online ?? true);
        final micEnabled = data['micEnabled'] is bool
            ? data['micEnabled'] as bool
            : (existing?.micEnabled ?? true);
        final camEnabled = data['camEnabled'] is bool
            ? data['camEnabled'] as bool
            : (existing?.camEnabled ?? false);
        final camStreamId = data.containsKey('camStreamId')
            ? (data['camStreamId'] is String
                ? data['camStreamId'] as String
                : null)
            : existing?.camStreamId;
        final screenStreamId = data.containsKey('screenStreamId')
            ? (data['screenStreamId'] is String
                ? data['screenStreamId'] as String
                : null)
            : existing?.screenStreamId;
        final avatarBase64 = data.containsKey('avatarBase64')
            ? (data['avatarBase64'] is String
                ? data['avatarBase64'] as String
                : null)
            : existing?.avatarBase64;
        _participants[targetPeerId] = _Participant(
          peerId: targetPeerId,
          name: name,
          avatarBase64: avatarBase64,
          online: online,
          micEnabled: micEnabled,
          camEnabled: camEnabled,
          camStreamId: camStreamId,
          screenStreamId: screenStreamId,
        );
      }
    }
  }

  Future<void> _changeAvatar() async {
    try {
      final encoded = await ProfileService.pickAndSaveAvatar();
      if (encoded == null || !mounted) return;
      setState(() {
        _localAvatarBase64 = encoded;
        final me = _participants[widget.peerId];
        if (me != null) {
          _participants[widget.peerId] = _Participant(
            peerId: me.peerId,
            name: me.name,
            avatarBase64: encoded,
            online: me.online,
            micEnabled: me.micEnabled,
            camEnabled: me.camEnabled,
            camStreamId: me.camStreamId,
            screenStreamId: me.screenStreamId,
          );
        }
      });
      await _rtdb.patch(_myParticipantPath, {'avatarBase64': encoded});
      _showToast('Profil fotoğrafı güncellendi');
    } catch (e) {
      _showToast('Fotoğraf seçilemedi: $e', durationSeconds: 3);
    }
  }

  Future<void> _removeParticipantQuietly() async {
    try {
      await _rtdb.delete(_myParticipantPath);
    } catch (_) {}
  }

  Future<void> _cleanupAndDispose() async {
    await BackgroundService.stopCallService();
    await _voiceService.dispose();
    await _removeParticipantQuietly();
    _rtdb.dispose();
  }

  Future<void> _leaveRoom() async {
    if (_isLeaving) return;
    setState(() => _isLeaving = true);
    _heartbeatTimer?.cancel();

    if (_isFullscreen) {
      await _exitFullscreenMode();
    }
    await _sseSubscription?.cancel();
    await BackgroundService.stopCallService();
    await _voiceService.dispose();
    await _removeParticipantQuietly();

    if (!mounted) return;
    Navigator.of(context).pop();
  }

  bool _handleHardwareKey(KeyEvent event) {
    if (!mounted) return false;

    // Ayarlar'da bir kısayol tuşu atanırken basılan ilk tuşu kaydet.
    if (_bindingTarget != _KeybindTarget.none && event is KeyDownEvent) {
      final target = _bindingTarget;
      final key = event.logicalKey;
      final label = key.keyLabel.isNotEmpty
          ? key.keyLabel.toUpperCase()
          : key.debugName ?? 'TUŞ';

      setState(() {
        switch (target) {
          case _KeybindTarget.ptt:
            _pttKeyId = key.keyId;
            _pttKeyLabel = label;
            break;
          case _KeybindTarget.mic:
            _micKeyId = key.keyId;
            _micKeyLabel = label;
            break;
          case _KeybindTarget.deafen:
            _deafenKeyId = key.keyId;
            _deafenKeyLabel = label;
            break;
          case _KeybindTarget.camera:
            _camKeyId = key.keyId;
            _camKeyLabel = label;
            break;
          case _KeybindTarget.none:
            break;
        }
        _bindingTarget = _KeybindTarget.none;
      });

      unawaited(() async {
        final prefs = await SharedPreferences.getInstance();
        switch (target) {
          case _KeybindTarget.ptt:
            await prefs.setInt(_prefPttKeyIdKey, key.keyId);
            await prefs.setString(_prefPttKeyLabelKey, label);
            break;
          case _KeybindTarget.mic:
            await prefs.setInt(_prefMicKeyIdKey, key.keyId);
            await prefs.setString(_prefMicKeyLabelKey, label);
            break;
          case _KeybindTarget.deafen:
            await prefs.setInt(_prefDeafenKeyIdKey, key.keyId);
            await prefs.setString(_prefDeafenKeyLabelKey, label);
            break;
          case _KeybindTarget.camera:
            await prefs.setInt(_prefCamKeyIdKey, key.keyId);
            await prefs.setString(_prefCamKeyLabelKey, label);
            break;
          case _KeybindTarget.none:
            break;
        }
      }());

      final name = switch (target) {
        _KeybindTarget.ptt => 'Bas-Konuş',
        _KeybindTarget.mic => 'Mikrofon',
        _KeybindTarget.deafen => 'Hoparlör',
        _KeybindTarget.camera => 'Kamera',
        _KeybindTarget.none => '',
      };
      _showToast('$name tuşu atandı: $label');
      return true;
    }

    // Metin kutusuna yazı yazılırken kısayolları tetikleme.
    final focusedWidget = FocusManager.instance.primaryFocus?.context?.widget;
    if (focusedWidget is EditableText) return false;

    final keyId = event.logicalKey.keyId;

    // Özelleştirilebilir tek tuş kısayolları
    if (event is KeyDownEvent) {
      if (keyId == _deafenKeyId) {
        unawaited(_toggleDeafen());
        return true;
      }
      if (keyId == _camKeyId) {
        unawaited(_toggleCamera());
        return true;
      }
      if (keyId == _micKeyId && !_pttEnabled) {
        unawaited(_toggleMicrophone());
        return true;
      }
    }

    // Bas-Konuş (PTT) tuşunu basılı tutma / bırakma
    if (_pttEnabled && !_deafened && keyId == _pttKeyId) {
      if (event is KeyDownEvent && !_micEnabled) {
        setState(() => _micEnabled = true);
        unawaited(_voiceService.setMicEnabled(true));
        return true;
      } else if (event is KeyUpEvent && _micEnabled) {
        setState(() => _micEnabled = false);
        unawaited(_voiceService.setMicEnabled(false));
        return true;
      }
    }

    return false;
  }

  Future<void> _setPttEnabled(bool enabled) async {
    setState(() {
      _pttEnabled = enabled;
      _bindingTarget = _KeybindTarget.none;
      _micEnabled = !enabled && !_deafened;
    });
    await _voiceService.setMicEnabled(_micEnabled);
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(_prefPttEnabledKey, enabled);
    _showToast(
      enabled
          ? 'Bas-Konuş aktif (Tuş: $_pttKeyLabel)'
          : 'Sürekli açık mikrofon aktif',
    );
  }

  Future<void> _setNoiseSuppression(bool enabled) async {
    setState(() => _noiseSuppression = enabled);
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(_prefNoiseKey, enabled);
    await _voiceService.setAudioProcessing(noiseSuppression: enabled);
    _showToast(
      enabled ? 'Gürültü engelleme açıldı' : 'Gürültü engelleme kapatıldı',
    );
  }

  Future<void> _setEchoCancellation(bool enabled) async {
    setState(() => _echoCancellation = enabled);
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(_prefEchoKey, enabled);
    await _voiceService.setAudioProcessing(echoCancellation: enabled);
    _showToast(
      enabled ? 'Yankı engelleme açıldı' : 'Yankı engelleme kapatıldı',
    );
  }

  Future<void> _toggleDeafen() async {
    final next = !_deafened;
    setState(() {
      _deafened = next;
      if (next) _micEnabled = false;
    });
    await _voiceService.setDeafened(next);
    if (next) {
      await _voiceService.setMicEnabled(false);
    } else if (!_pttEnabled) {
      setState(() => _micEnabled = true);
      await _voiceService.setMicEnabled(true);
    }
    _showToast(next ? 'Hoparlör kapatıldı (Ctrl+D)' : 'Hoparlör açıldı');
  }

  Future<void> _toggleMicrophone() async {
    if (!_micPermissionGranted) {
      await _ensureMicrophonePermission();
      if (_micPermissionGranted) _syncVoiceConnection();
      return;
    }

    final next = !_micEnabled;
    setState(() => _micEnabled = next);
    await _voiceService.setMicEnabled(next);
    _showToast(next ? 'Mikrofon açıldı' : 'Mikrofon kapatıldı');
  }

  Future<void> _toggleCamera() async {
    if (_voiceService.camEnabled) {
      await _voiceService.stopCamera();
      _showToast('Kamera kapatıldı');
      return;
    }

    if (Platform.isAndroid) {
      final status = await Permission.camera.request();
      if (!status.isGranted) {
        _showToast('Kamera izni gerekli.', durationSeconds: 3);
        return;
      }
    }

    if (!mounted) return;
    final selection = await _showCameraQualityDialog();
    if (selection == null || !mounted) return;

    await _voiceService.startCamera(
      height: selection.$1,
      fps: selection.$2,
    );
  }

  Future<(int, int)?> _showCameraQualityDialog() async {
    var selectedHeight = 720;
    var selectedFps = 30;

    return showDialog<(int, int)>(
      context: context,
      builder: (dialogContext) {
        return StatefulBuilder(
          builder: (context, setDialogState) {
            return AlertDialog(
              backgroundColor: ChatLineColors.surfaceCard,
              shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(18),
                side: const BorderSide(color: ChatLineColors.border),
              ),
              title: const Row(
                children: [
                  Icon(
                    Icons.videocam_rounded,
                    color: ChatLineColors.orange,
                    size: 22,
                  ),
                  SizedBox(width: 10),
                  Text(
                    'Kamerayı Aç',
                    style: TextStyle(
                      color: ChatLineColors.textPrimary,
                      fontSize: 18,
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                ],
              ),
              content: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  const Text(
                    'Kameranı açmadan önce yayın kalitesini seç:',
                    style: TextStyle(
                      color: ChatLineColors.textMuted,
                      fontSize: 13,
                    ),
                  ),
                  const SizedBox(height: 14),
                  const Text(
                    'ÇÖZÜNÜRLÜK',
                    style: TextStyle(
                      color: ChatLineColors.textMuted,
                      fontSize: 11,
                      fontWeight: FontWeight.w700,
                      letterSpacing: 0.7,
                    ),
                  ),
                  const SizedBox(height: 8),
                  Wrap(
                    spacing: 8,
                    children: [
                      for (final res in const [480, 720, 1080])
                        ChoiceChip(
                          label: Text('${res}p'),
                          selected: selectedHeight == res,
                          selectedColor: ChatLineColors.orange,
                          labelStyle: TextStyle(
                            color: selectedHeight == res
                                ? ChatLineColors.onOrange
                                : ChatLineColors.textPrimary,
                            fontWeight: FontWeight.w700,
                          ),
                          onSelected: (_) =>
                              setDialogState(() => selectedHeight = res),
                        ),
                    ],
                  ),
                  const SizedBox(height: 14),
                  const Text(
                    'KARE HIZI (FPS)',
                    style: TextStyle(
                      color: ChatLineColors.textMuted,
                      fontSize: 11,
                      fontWeight: FontWeight.w700,
                      letterSpacing: 0.7,
                    ),
                  ),
                  const SizedBox(height: 8),
                  Wrap(
                    spacing: 8,
                    children: [
                      for (final fps in const [15, 30])
                        ChoiceChip(
                          label: Text('$fps FPS'),
                          selected: selectedFps == fps,
                          selectedColor: ChatLineColors.orangeSoft,
                          labelStyle: TextStyle(
                            color: selectedFps == fps
                                ? ChatLineColors.onOrange
                                : ChatLineColors.textPrimary,
                            fontWeight: FontWeight.w700,
                          ),
                          onSelected: (_) =>
                              setDialogState(() => selectedFps = fps),
                        ),
                    ],
                  ),
                ],
              ),
              actions: [
                TextButton(
                  onPressed: () => Navigator.of(dialogContext).pop(),
                  child: const Text(
                    'İptal',
                    style: TextStyle(color: ChatLineColors.textMuted),
                  ),
                ),
                ElevatedButton.icon(
                  onPressed: () => Navigator.of(dialogContext)
                      .pop((selectedHeight, selectedFps)),
                  style: ElevatedButton.styleFrom(
                    backgroundColor: ChatLineColors.orange,
                    foregroundColor: ChatLineColors.onOrange,
                    elevation: 0,
                    shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(10),
                    ),
                  ),
                  icon: const Icon(Icons.videocam_rounded, size: 18),
                  label: const Text('Kamerayı Aç'),
                ),
              ],
            );
          },
        );
      },
    );
  }

  Future<void> _loadMediaDevices() async {
    final audioIn = await _voiceService.getAudioInputDevices();
    final audioOut = await _voiceService.getAudioOutputDevices();
    final videoIn = await _voiceService.getVideoInputDevices();
    if (!mounted) return;
    setState(() {
      _audioInputs = audioIn;
      _selectedAudioInputId = _voiceService.selectedMicDeviceId ??
          (audioIn.isNotEmpty ? audioIn.first.deviceId : null);
      _audioOutputs = audioOut;
      _selectedAudioOutputId = _voiceService.selectedAudioOutputDeviceId ??
          (audioOut.isNotEmpty ? audioOut.first.deviceId : null);
      _videoInputs = videoIn;
      _selectedVideoInputId = _voiceService.selectedCameraDeviceId ??
          (videoIn.isNotEmpty ? videoIn.first.deviceId : null);
    });
  }

  Future<void> _toggleScreenShare() async {
    if (_voiceService.isScreenSharing) {
      await _voiceService.stopScreenShare();
      return;
    }

    if (Platform.isWindows) {
      try {
        final sources = await _voiceService.getDesktopCaptureSources();
        if (!mounted) return;
        final selection = await showScreenSharePickerDialog(
          context,
          sources: sources,
        );
        if (selection == null || !mounted) return;

        await _voiceService.startScreenShare(
          source: selection.source,
          includeSystemAudio: selection.includeSystemAudio,
          height: selection.height,
          fps: selection.fps,
        );
      } catch (e) {
        _showToast('Ekranlar listelenemedi: $e', durationSeconds: 4);
      }
      return;
    }

    await _voiceService.startScreenShare(includeSystemAudio: false);
  }

  Future<void> _toggleWatchParty() async {
    final next = !_watchPartyEnabled;
    setState(() => _watchPartyEnabled = next);
    if (!next) {
      await _watchPartyService.closeParty();
    }
    _resetAutoHideTimer();
  }

  Future<void> _toggleFullscreen() async {
    final next = !_isFullscreen;
    setState(() {
      _isFullscreen = next;
      _camDragOffset = null;
    });

    if (Platform.isAndroid) {
      if (next) {
        await SystemChrome.setPreferredOrientations([
          DeviceOrientation.landscapeLeft,
          DeviceOrientation.landscapeRight,
        ]);
        await SystemChrome.setEnabledSystemUIMode(SystemUiMode.immersiveSticky);
        if (_cameraLayout == _CameraLayout.corner) {
          setState(() => _cameraLayout = _CameraLayout.side);
        }
      } else {
        await _exitFullscreenMode();
      }
    } else if (Platform.isWindows) {
      await windowManager.setFullScreen(next);
    }
    _resetAutoHideTimer();
  }

  Future<void> _exitFullscreenMode() async {
    if (Platform.isAndroid) {
      await SystemChrome.setPreferredOrientations(DeviceOrientation.values);
      await SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge);
    } else if (Platform.isWindows) {
      await windowManager.setFullScreen(false);
    }
  }

  void _toggleDrawer(_OpenDrawer drawer) {
    final opening = _openDrawer == drawer ? _OpenDrawer.none : drawer;
    if (_openDrawer == _OpenDrawer.settings &&
        opening != _OpenDrawer.settings &&
        _isMicTesting) {
      setState(() {
        _isMicTesting = false;
        _micTestLevel = 0.0;
      });
      unawaited(_voiceService.stopMicTest());
    }
    setState(() => _openDrawer = opening);
    if (opening == _OpenDrawer.settings) {
      unawaited(_loadMediaDevices());
    }
    _resetAutoHideTimer();
  }

  Future<void> _toggleMicTest() async {
    if (_isMicTesting) {
      await _voiceService.stopMicTest();
      if (mounted) {
        setState(() {
          _isMicTesting = false;
          _micTestLevel = 0.0;
        });
      }
      return;
    }

    if (!_micPermissionGranted) {
      await _ensureMicrophonePermission();
      if (!_micPermissionGranted) return;
    }

    final ok = await _voiceService.startMicTest();
    if (mounted) {
      setState(() => _isMicTesting = ok);
    }
  }

  Future<void> _sendChatMessage() async {
    final text = _chatInputController.text.trim();
    if (text.isEmpty) return;
    _chatInputController.clear();
    try {
      await _chatService.sendMessage(text);
    } catch (_) {
      _showToast('Mesaj gönderilemedi');
    }
  }

  void _showToast(String text, {int durationSeconds = 2}) {
    if (!mounted) return;
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(
        SnackBar(
          duration: Duration(seconds: durationSeconds),
          content: Text(text),
        ),
      );
  }

  List<_Participant> get _remoteParticipants {
    return _participants.entries
        .where((entry) => entry.key != widget.peerId)
        .map((entry) => entry.value)
        .toList(growable: false);
  }

  _Participant? get _remoteParticipant {
    final remotes = _remoteParticipants;
    return remotes.isNotEmpty ? remotes.first : null;
  }

  _Participant? get _remoteScreenOwner {
    final ownerId = _remoteScreenOwnerPeerId;
    if (ownerId == null) return _remoteParticipant;
    return _participants[ownerId] ?? _remoteParticipant;
  }

  @override
  Widget build(BuildContext context) {
    final remotes = _remoteParticipants;
    final screenOwner = _remoteScreenOwner;
    final stageActive = _isStageActive;
    final controlsShown = !stageActive || _controlsVisible || _openDrawer != _OpenDrawer.none;

    return PopScope(
      canPop: false,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop) unawaited(_leaveRoom());
      },
      child: Scaffold(
        backgroundColor: ChatLineColors.bgDarkest,
        body: MouseRegion(
          onHover: (_) {
            if (stageActive) _resetAutoHideTimer();
          },
          child: GestureDetector(
            behavior: HitTestBehavior.translucent,
            onTap: () {
              if (stageActive) _resetAutoHideTimer();
            },
            child: SafeArea(
              child: LayoutBuilder(
                builder: (context, constraints) {
                  return Stack(
                    fit: StackFit.expand,
                    children: [
                      // Ana sahne
                      Positioned.fill(
                        child: _buildMainStage(
                          remotes: remotes,
                          screenOwner: screenOwner,
                          isWide: constraints.maxWidth >= 700,
                        ),
                      ),

                      // Sürüklenebilir kamera grubu (ekran paylaşımı veya Birlikte İzle açıkken)
                      if (stageActive && (_hasLocalCamera || _remoteCameraRenderers.isNotEmpty))
                        _buildFloatingCameraGroup(remotes, constraints),

                      // Üst bar (sinema sahnesinde 3 sn sonra gizlenir)
                      AnimatedPositioned(
                        duration: const Duration(milliseconds: 280),
                        curve: Curves.easeOut,
                        top: controlsShown ? 0 : -86,
                        left: 0,
                        right: 0,
                        child: AnimatedOpacity(
                          duration: const Duration(milliseconds: 240),
                          opacity: controlsShown ? 1 : 0,
                          child: _buildTopBar(constraints.maxWidth >= 640),
                        ),
                      ),

                      // Güncelleme bildirimi şeridi
                      if (_availableUpdate != null && controlsShown)
                        Positioned(
                          top: 66,
                          left: 16,
                          right: 16,
                          child: UpdateAvailableBanner(
                            info: _availableUpdate!,
                            onTap: () => unawaited(
                              showUpdateDialog(
                                context,
                                info: _availableUpdate!,
                                updateService: _updateService,
                              ),
                            ),
                          ),
                        ),

                      // Tek satır ince alt kontrol barı (3 sn sonra gizlenir)
                      AnimatedPositioned(
                        duration: const Duration(milliseconds: 280),
                        curve: Curves.easeOut,
                        bottom: controlsShown ? 16 : -86,
                        left: 12,
                        right: 12,
                        child: AnimatedOpacity(
                          duration: const Duration(milliseconds: 240),
                          opacity: controlsShown ? 1 : 0,
                          child: Center(
                            child: _buildCinemaDock(constraints.maxWidth < 520),
                          ),
                        ),
                      ),

                      // Sağdan kayan çekmece (Sohbet / Geçmiş / Ayarlar)
                      if (_openDrawer != _OpenDrawer.none)
                        Positioned.fill(
                          child: GestureDetector(
                            onTap: () => _toggleDrawer(_OpenDrawer.none),
                            child: Container(
                              color: Colors.black.withValues(alpha: 0.32),
                            ),
                          ),
                        ),
                      AnimatedPositioned(
                        duration: const Duration(milliseconds: 260),
                        curve: Curves.easeOutCubic,
                        top: 0,
                        bottom: 0,
                        right: _openDrawer == _OpenDrawer.none ? -340 : 0,
                        width: constraints.maxWidth < 360
                            ? constraints.maxWidth * 0.92
                            : 320,
                        child: _buildActiveDrawer(),
                      ),
                    ],
                  );
                },
              ),
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildMainStage({
    required List<_Participant> remotes,
    required _Participant? screenOwner,
    required bool isWide,
  }) {
    if (_focusedCameraPeerId != null) {
      return _buildFocusedCameraStage();
    }

    if (_watchPartyEnabled) {
      final controlsShown =
          _controlsVisible || _openDrawer != _OpenDrawer.none;
      return AnimatedPadding(
        duration: const Duration(milliseconds: 220),
        curve: Curves.easeOut,
        padding: EdgeInsets.only(
          top: controlsShown ? 60 : 8,
          bottom: controlsShown ? 74 : 8,
          left: 10,
          right: 10,
        ),
        child: WatchPartyPanel(
          key: _watchPartyKey,
          service: _watchPartyService,
          initialState: _remoteWatchPartyState,
          onClose: () => unawaited(_toggleWatchParty()),
        ),
      );
    }

    if (_renderersReady && (_hasRemoteScreen || _hasLocalScreen)) {
      return _buildScreenShareStage(screenOwner);
    }

    // Bekleme / normal oda görünümü
    return Container(
      decoration: const BoxDecoration(
        gradient: RadialGradient(
          center: Alignment(0, -0.1),
          radius: 0.85,
          colors: [Color(0x18FF7A1A), ChatLineColors.bgDarkest],
        ),
      ),
      padding: const EdgeInsets.fromLTRB(20, 76, 20, 88),
      child: remotes.isEmpty
          ? _buildWaitingView()
          : _buildParticipantsGrid(remotes, isWide: isWide),
    );
  }

  Widget _buildWaitingView() {
    return Center(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              _buildAvatar(
                widget.userName,
                ChatLineColors.orange,
                true,
                avatarBytes: _decodeAvatar(_localAvatarBase64),
                radius: 40,
                glow: _speakingPeerIds.contains(widget.peerId),
              ),
              const SizedBox(width: 20),
              FadeTransition(
                opacity: Tween<double>(begin: 0.4, end: 1.0)
                    .animate(_pulseController),
                child: Container(
                  width: 80,
                  height: 80,
                  decoration: BoxDecoration(
                    color: ChatLineColors.surfaceCard,
                    shape: BoxShape.circle,
                    border: Border.all(
                      color: ChatLineColors.border,
                      width: 2,
                    ),
                  ),
                  child: const Center(
                    child: Text(
                      '?',
                      style: TextStyle(
                        color: ChatLineColors.textMuted,
                        fontSize: 30,
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: 22),
          const Text(
            'Katılımcı bekleniyor...',
            style: TextStyle(
              color: ChatLineColors.textPrimary,
              fontSize: 22,
              fontWeight: FontWeight.w700,
            ),
          ),
          const SizedBox(height: 8),
          Text(
            widget.roomTitle,
            style: const TextStyle(
              color: ChatLineColors.textMuted,
              fontSize: 13.5,
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildParticipantsGrid(
    List<_Participant> remotes, {
    required bool isWide,
  }) {
    final cards = <Widget>[
      _buildParticipantCard(
        name: widget.userName,
        isLocal: true,
        online: true,
        micEnabled: _micEnabled,
        isSpeaking: _speakingPeerIds.contains(widget.peerId),
        avatarBytes: _decodeAvatar(_localAvatarBase64),
        camRenderer: _hasLocalCamera ? _localCameraRenderer : null,
      ),
      for (final p in remotes)
        _buildParticipantCard(
          peerId: p.peerId,
          name: p.name,
          isLocal: false,
          online: p.online,
          micEnabled: p.micEnabled,
          isSpeaking: _speakingPeerIds.contains(p.peerId),
          avatarBytes: p.avatarBytes,
          camRenderer: _remoteCameraRenderers[p.peerId],
        ),
    ];

    if (cards.length == 2) {
      return isWide
          ? Row(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Expanded(child: cards[0]),
                const SizedBox(width: 16),
                Expanded(child: cards[1]),
              ],
            )
          : Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Expanded(child: cards[0]),
                const SizedBox(height: 12),
                Expanded(child: cards[1]),
              ],
            );
    }

    final crossAxisCount = isWide ? (cards.length <= 4 ? 2 : 3) : 2;
    return GridView.count(
      crossAxisCount: crossAxisCount,
      mainAxisSpacing: 14,
      crossAxisSpacing: 14,
      childAspectRatio: isWide ? 1.35 : 0.88,
      children: cards,
    );
  }

  Future<void> _setMiniPopoutMode(bool enabled) async {
    setState(() => _isMiniPopout = enabled);
    if (!Platform.isWindows) return;

    try {
      if (enabled) {
        await windowManager.setFullScreen(false);
        await windowManager.setAlwaysOnTop(true);
        await windowManager.setMinimumSize(const Size(260, 180));
        await windowManager.setSize(const Size(340, 220));
        _showToast('Mini pencere aktif — diğer uygulamaların üstünde kalır.');
      } else {
        await windowManager.setAlwaysOnTop(false);
        await windowManager.setMinimumSize(const Size(420, 640));
        await windowManager.setSize(const Size(1100, 720));
        await windowManager.center();
      }
    } catch (_) {}
  }

  Future<void> _saveCamScale(double scale) async {
    final clamped = scale.clamp(0.75, 2.5);
    setState(() => _camScale = clamped);
    final prefs = await SharedPreferences.getInstance();
    await prefs.setDouble(_prefCamScaleKey, clamped);
  }

  Future<void> _showPeerVolumeDialog(_Participant participant) async {
    var volumePct = (_voiceService.getPeerVolume(participant.peerId) * 100)
        .round()
        .clamp(0, 500);
    var scalePct = (_camScale * 100).round().clamp(75, 250);

    await showDialog<void>(
      context: context,
      builder: (dialogContext) {
        return StatefulBuilder(
          builder: (context, setDialogState) {
            void applyVolume(int pct) {
              setDialogState(() => volumePct = pct.clamp(0, 500));
              unawaited(
                _voiceService.setPeerVolume(
                  participant.peerId,
                  volumePct / 100.0,
                ),
              );
            }

            return AlertDialog(
              backgroundColor: ChatLineColors.surfaceCard,
              shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(18),
                side: const BorderSide(color: ChatLineColors.border),
              ),
              title: Row(
                children: [
                  _buildAvatar(
                    participant.name,
                    ChatLineColors.orangeSoft,
                    participant.online,
                    avatarBytes: participant.avatarBytes,
                    radius: 18,
                  ),
                  const SizedBox(width: 10),
                  Expanded(
                    child: Text(
                      participant.name,
                      style: const TextStyle(
                        color: ChatLineColors.textPrimary,
                        fontSize: 16,
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                  ),
                  Text(
                    '%$volumePct',
                    style: TextStyle(
                      color: volumePct > 100
                          ? ChatLineColors.orange
                          : ChatLineColors.textPrimary,
                      fontSize: 15,
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                ],
              ),
              content: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  const Text(
                    'Kullanıcı Ses Seviyesi',
                    style: TextStyle(
                      color: ChatLineColors.textMuted,
                      fontSize: 12,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                  Slider(
                    min: 0,
                    max: 500,
                    divisions: 50,
                    value: volumePct.toDouble(),
                    activeColor: ChatLineColors.orange,
                    inactiveColor: ChatLineColors.border,
                    onChanged: (value) => applyVolume(value.round()),
                  ),
                  if (volumePct > 150)
                    const Text(
                      'Çok yüksek kazanç seste cızırtı yapabilir.',
                      style: TextStyle(
                        color: ChatLineColors.orangeSoft,
                        fontSize: 11.5,
                      ),
                    ),
                  const SizedBox(height: 12),
                  Wrap(
                    spacing: 8,
                    runSpacing: 8,
                    children: [
                      for (final preset in const [0, 100, 250, 500])
                        ChoiceChip(
                          label: Text(
                            preset == 0 ? 'Sustur' : '%$preset',
                            style: const TextStyle(fontSize: 12),
                          ),
                          selected: volumePct == preset,
                          selectedColor: ChatLineColors.orange,
                          labelStyle: TextStyle(
                            color: volumePct == preset
                                ? ChatLineColors.onOrange
                                : ChatLineColors.textPrimary,
                            fontWeight: FontWeight.w700,
                          ),
                          onSelected: (_) => applyVolume(preset),
                        ),
                    ],
                  ),
                  const SizedBox(height: 16),
                  const Divider(),
                  const SizedBox(height: 12),
                  Row(
                    mainAxisAlignment: MainAxisAlignment.spaceBetween,
                    children: [
                      const Text(
                        'Kamera Boyutu',
                        style: TextStyle(
                          color: ChatLineColors.textMuted,
                          fontSize: 12,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                      Text(
                        '%$scalePct',
                        style: const TextStyle(
                          color: ChatLineColors.orangeSoft,
                          fontSize: 13,
                          fontWeight: FontWeight.w700,
                        ),
                      ),
                    ],
                  ),
                  Slider(
                    min: 75,
                    max: 250,
                    divisions: 35,
                    value: scalePct.toDouble(),
                    activeColor: ChatLineColors.orangeSoft,
                    inactiveColor: ChatLineColors.border,
                    onChanged: (value) {
                      final rounded = value.round();
                      setDialogState(() => scalePct = rounded);
                      unawaited(_saveCamScale(rounded / 100.0));
                    },
                  ),
                  if (Platform.isWindows) ...[
                    const SizedBox(height: 10),
                    OutlinedButton.icon(
                      onPressed: () {
                        Navigator.of(dialogContext).pop();
                        unawaited(_setMiniPopoutMode(!_isMiniPopout));
                      },
                      icon: Icon(
                        _isMiniPopout
                            ? Icons.open_in_full_rounded
                            : Icons.picture_in_picture_alt_rounded,
                        size: 17,
                      ),
                      label: Text(
                        _isMiniPopout
                            ? 'Normal Pencereye Dön'
                            : 'Pencere Olarak Aç (Üstte Sabitle)',
                      ),
                    ),
                  ],
                ],
              ),
              actions: [
                TextButton(
                  onPressed: () => Navigator.of(dialogContext).pop(),
                  child: const Text('Tamam'),
                ),
              ],
            );
          },
        );
      },
    );
  }

  Widget _buildParticipantCard({
    String? peerId,
    required String name,
    required bool isLocal,
    required bool online,
    required bool micEnabled,
    required bool isSpeaking,
    Uint8List? avatarBytes,
    RTCVideoRenderer? camRenderer,
  }) {
    Widget wrapContextMenu(Widget child) {
      if (isLocal || peerId == null) return child;
      final participant = _participants[peerId];
      if (participant == null) return child;
      return GestureDetector(
        onSecondaryTap: () => unawaited(_showPeerVolumeDialog(participant)),
        onLongPress: () => unawaited(_showPeerVolumeDialog(participant)),
        child: child,
      );
    }

    final hasVideo = _renderersReady &&
        camRenderer != null &&
        camRenderer.srcObject != null;

    if (hasVideo) {
      return wrapContextMenu(
        GestureDetector(
          onTap: () => setState(() {
            _focusedCameraPeerId = isLocal ? widget.peerId : peerId;
          }),
          child: AnimatedContainer(
        duration: const Duration(milliseconds: 180),
        decoration: BoxDecoration(
          color: Colors.black,
          borderRadius: BorderRadius.circular(18),
          border: Border.all(
            color: isSpeaking
                ? ChatLineColors.orange
                : (isLocal
                    ? ChatLineColors.orange.withValues(alpha: 0.45)
                    : ChatLineColors.border),
            width: isSpeaking ? 2.4 : 1.5,
          ),
          boxShadow: isSpeaking
              ? [
                  BoxShadow(
                    color: ChatLineColors.orange.withValues(alpha: 0.42),
                    blurRadius: 20,
                    spreadRadius: 1,
                  ),
                ]
              : null,
        ),
        clipBehavior: Clip.antiAlias,
        child: Stack(
          fit: StackFit.expand,
          children: [
            _buildCroppedCameraView(camRenderer, mirror: isLocal),
            Positioned(
              left: 12,
              bottom: 12,
              child: Container(
                padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
                decoration: BoxDecoration(
                  color: ChatLineColors.bgDarkest.withValues(alpha: 0.82),
                  borderRadius: BorderRadius.circular(999),
                  border: Border.all(color: ChatLineColors.border),
                ),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text(
                      isLocal ? '$name (Sen)' : name,
                      style: const TextStyle(
                        color: ChatLineColors.textPrimary,
                        fontSize: 12,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                    const SizedBox(width: 6),
                    Icon(
                      micEnabled ? Icons.mic_rounded : Icons.mic_off_rounded,
                      size: 14,
                      color: micEnabled
                          ? ChatLineColors.orangeSoft
                          : ChatLineColors.danger,
                    ),
                  ],
                ),
              ),
            ),
          ],
        ),
      )));
    }

    return wrapContextMenu(
      AnimatedContainer(
      duration: const Duration(milliseconds: 180),
      padding: const EdgeInsets.all(20),
      decoration: BoxDecoration(
        color: ChatLineColors.surfaceCard,
        borderRadius: BorderRadius.circular(18),
        border: Border.all(
          color: isSpeaking
              ? ChatLineColors.orange
              : (isLocal
                  ? ChatLineColors.orange.withValues(alpha: 0.45)
                  : ChatLineColors.border),
          width: isSpeaking ? 2.2 : 1.4,
        ),
        boxShadow: isSpeaking
            ? [
                BoxShadow(
                  color: ChatLineColors.orange.withValues(alpha: 0.35),
                  blurRadius: 22,
                ),
              ]
            : null,
      ),
      child: Column(
        mainAxisAlignment: MainAxisAlignment.center,
        children: [
          _buildAvatar(
            name,
            isLocal ? ChatLineColors.orange : ChatLineColors.orangeSoft,
            online,
            avatarBytes: avatarBytes,
            radius: 36,
            glow: isSpeaking,
          ),
          const SizedBox(height: 14),
          Text(
            isLocal ? '$name (Sen)' : name,
            style: const TextStyle(
              color: ChatLineColors.textPrimary,
              fontSize: 18,
              fontWeight: FontWeight.w700,
            ),
          ),
          const SizedBox(height: 8),
          Row(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              Container(
                width: 8,
                height: 8,
                decoration: BoxDecoration(
                  color: online
                      ? ChatLineColors.online
                      : ChatLineColors.textMuted,
                  shape: BoxShape.circle,
                ),
              ),
              const SizedBox(width: 6),
              Text(
                online ? 'Çevrimiçi' : 'Çevrimdışı',
                style: TextStyle(
                  color: online
                      ? ChatLineColors.online
                      : ChatLineColors.textMuted,
                  fontSize: 12.5,
                  fontWeight: FontWeight.w600,
                ),
              ),
              const SizedBox(width: 10),
              Icon(
                micEnabled ? Icons.mic_rounded : Icons.mic_off_rounded,
                size: 16,
                color: micEnabled
                    ? ChatLineColors.textMuted
                    : ChatLineColors.danger,
              ),
            ],
          ),
        ],
      ),
    ));
  }

  Widget _buildScreenShareStage(_Participant? screenOwner) {
    final showingRemote = _hasRemoteScreen;
    final renderer =
        showingRemote ? _remoteScreenRenderer : _localScreenRenderer;
    final label = showingRemote
        ? '${screenOwner?.name ?? 'Misafir'} ekran paylaşıyor'
        : 'Ekranınızı paylaşıyorsunuz';

    // Kendi ekranını paylaşırken sonsuz ayna efektini önlemek için
    // varsayılan olarak sade bilgi kartı göster.
    if (!showingRemote && !_showSelfScreenPreview) {
      return Container(
        decoration: const BoxDecoration(
          gradient: RadialGradient(
            center: Alignment(0, -0.1),
            radius: 0.9,
            colors: [Color(0x1CFF7A1A), ChatLineColors.bgDarkest],
          ),
        ),
        child: Center(
          child: Container(
            padding: const EdgeInsets.symmetric(horizontal: 28, vertical: 24),
            margin: const EdgeInsets.all(24),
            decoration: BoxDecoration(
              color: ChatLineColors.surfaceCard,
              borderRadius: BorderRadius.circular(20),
              border: Border.all(
                color: ChatLineColors.orange.withValues(alpha: 0.45),
              ),
            ),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                const Icon(
                  Icons.screen_share_rounded,
                  color: ChatLineColors.orange,
                  size: 40,
                ),
                const SizedBox(height: 12),
                const Text(
                  'Ekranınızı paylaşıyorsunuz',
                  style: TextStyle(
                    color: ChatLineColors.textPrimary,
                    fontSize: 18,
                    fontWeight: FontWeight.w700,
                  ),
                ),
                const SizedBox(height: 6),
                const Text(
                  'Sonsuz ayna efektini önlemek için yerel önizleme gizlendi.',
                  textAlign: TextAlign.center,
                  style: TextStyle(
                    color: ChatLineColors.textMuted,
                    fontSize: 12.5,
                  ),
                ),
                const SizedBox(height: 18),
                Wrap(
                  alignment: WrapAlignment.center,
                  spacing: 10,
                  runSpacing: 8,
                  children: [
                    OutlinedButton.icon(
                      onPressed: () =>
                          setState(() => _showSelfScreenPreview = true),
                      icon: const Icon(Icons.visibility_rounded, size: 17),
                      label: const Text('Önizlemeyi Göster'),
                    ),
                    ElevatedButton.icon(
                      onPressed: () =>
                          unawaited(_voiceService.stopScreenShare()),
                      style: ElevatedButton.styleFrom(
                        backgroundColor: ChatLineColors.danger,
                        foregroundColor: Colors.white,
                        elevation: 0,
                      ),
                      icon: const Icon(
                        Icons.stop_screen_share_rounded,
                        size: 17,
                      ),
                      label: const Text('Paylaşımı Durdur'),
                    ),
                  ],
                ),
              ],
            ),
          ),
        ),
      );
    }

    final screenStage = Container(
      color: const Color(0xFF0D0A0F),
      child: Stack(
        fit: StackFit.expand,
        children: [
          RTCVideoView(
            renderer,
            objectFit: RTCVideoViewObjectFit.RTCVideoViewObjectFitContain,
          ),
          if (_controlsVisible || _openDrawer != _OpenDrawer.none)
            Positioned(
              left: 16,
              bottom: 78,
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 10,
                      vertical: 5,
                    ),
                    decoration: BoxDecoration(
                      color: ChatLineColors.bgDarkest.withValues(alpha: 0.8),
                      borderRadius: BorderRadius.circular(999),
                      border: Border.all(color: ChatLineColors.border),
                    ),
                    child: Text(
                      label,
                      style: const TextStyle(
                        color: ChatLineColors.orangeSoft,
                        fontSize: 11.5,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ),
                  if (!showingRemote) ...[
                    const SizedBox(width: 8),
                    ActionChip(
                      label: const Text(
                        'Önizlemeyi Gizle',
                        style: TextStyle(fontSize: 11.5),
                      ),
                      onPressed: () =>
                          setState(() => _showSelfScreenPreview = false),
                    ),
                  ],
                ],
              ),
            ),
        ],
      ),
    );

    if (showingRemote && screenOwner != null) {
      return GestureDetector(
        onSecondaryTap: () => unawaited(_showPeerVolumeDialog(screenOwner)),
        onLongPress: () => unawaited(_showPeerVolumeDialog(screenOwner)),
        child: screenStage,
      );
    }
    return screenStage;
  }

  Widget _buildFloatingCameraGroup(
    List<_Participant> remotes,
    BoxConstraints constraints,
  ) {
    final camWidgets = <Widget>[
      if (_hasLocalCamera)
        GestureDetector(
          onTap: () => setState(() => _focusedCameraPeerId = widget.peerId),
          child: _buildMiniCamTile(
            name: 'Sen',
            renderer: _localCameraRenderer,
            mirror: true,
            speaking: _speakingPeerIds.contains(widget.peerId),
          ),
        ),
      for (final p in remotes)
        if (_remoteCameraRenderers[p.peerId]?.srcObject != null)
          GestureDetector(
            onTap: () => setState(() => _focusedCameraPeerId = p.peerId),
            onSecondaryTap: () => unawaited(_showPeerVolumeDialog(p)),
            onLongPress: () => unawaited(_showPeerVolumeDialog(p)),
            child: _buildMiniCamTile(
              name: p.name,
              renderer: _remoteCameraRenderers[p.peerId]!,
              mirror: false,
              speaking: _speakingPeerIds.contains(p.peerId),
            ),
          ),
    ];

    if (camWidgets.isEmpty) return const SizedBox.shrink();

    final isSide = _cameraLayout == _CameraLayout.side;
    final group = isSide
        ? Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              for (var i = 0; i < camWidgets.length; i++) ...[
                if (i > 0) const SizedBox(height: 8),
                camWidgets[i],
              ],
            ],
          )
        : Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              for (var i = 0; i < camWidgets.length; i++) ...[
                if (i > 0) const SizedBox(width: 8),
                camWidgets[i],
              ],
            ],
          );

    final defaultLeft = switch (_cameraLayout) {
      _CameraLayout.corner =>
        (constraints.maxWidth - (360 * _camScale)).clamp(12.0, 2000.0),
      _CameraLayout.side =>
        (constraints.maxWidth - (195 * _camScale)).clamp(12.0, 2000.0),
      _CameraLayout.mini =>
        (constraints.maxWidth - (185 * _camScale)).clamp(12.0, 2000.0),
    };
    final defaultTop = switch (_cameraLayout) {
      _CameraLayout.corner => 68.0,
      _CameraLayout.side => (constraints.maxHeight / 2 - 120).clamp(70.0, 600.0),
      _CameraLayout.mini => (constraints.maxHeight - 175).clamp(80.0, 800.0),
    };

    final pos = _camDragOffset ?? Offset(defaultLeft, defaultTop);

    return Positioned(
      left: pos.dx.clamp(4.0, (constraints.maxWidth - 60).clamp(4.0, 3000.0)),
      top: pos.dy.clamp(4.0, (constraints.maxHeight - 60).clamp(4.0, 3000.0)),
      child: GestureDetector(
        onPanUpdate: (details) {
          setState(() {
            _camDragOffset = pos + details.delta;
          });
        },
        child: group,
      ),
    );
  }

  Widget _buildMiniCamTile({
    required String name,
    required RTCVideoRenderer renderer,
    required bool mirror,
    required bool speaking,
  }) {
    final isMini = _cameraLayout == _CameraLayout.mini;
    final width = (isMini ? 84.0 : 180.0) * _camScale;
    final height = (isMini ? 84.0 : 120.0) * _camScale;

    return Container(
      width: width,
      height: height,
      decoration: BoxDecoration(
        color: Colors.black,
        borderRadius: BorderRadius.circular(isMini ? 999 : 14),
        border: Border.all(
          color: speaking ? ChatLineColors.orange : ChatLineColors.border,
          width: speaking ? 2 : 1.2,
        ),
        boxShadow: [
          if (speaking)
            BoxShadow(
              color: ChatLineColors.orange.withValues(alpha: 0.35),
              blurRadius: 16,
            ),
          BoxShadow(
            color: Colors.black.withValues(alpha: 0.45),
            blurRadius: 12,
          ),
        ],
      ),
      clipBehavior: Clip.antiAlias,
      child: Stack(
        fit: StackFit.expand,
        children: [
          _buildCroppedCameraView(renderer, mirror: mirror),
          if (!isMini)
            Positioned(
              left: 6,
              bottom: 5,
              child: Container(
                padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                decoration: BoxDecoration(
                  color: Colors.black.withValues(alpha: 0.65),
                  borderRadius: BorderRadius.circular(999),
                ),
                child: Text(
                  name,
                  style: const TextStyle(
                    color: ChatLineColors.textPrimary,
                    fontSize: 10,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
            ),
        ],
      ),
    );
  }

  Widget _buildTopBar(bool showLabels) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
      decoration: const BoxDecoration(
        gradient: LinearGradient(
          begin: Alignment.topCenter,
          end: Alignment.bottomCenter,
          colors: [Color(0xE817131A), Color(0x0017131A)],
        ),
      ),
      child: Row(
        children: [
          Image.asset(
            'assets/images/chatline_logo.png',
            width: 30,
            height: 30,
            fit: BoxFit.contain,
          ),
          const SizedBox(width: 8),
          if (showLabels) ...[
            Text(
              widget.roomTitle,
              style: const TextStyle(
                color: ChatLineColors.textPrimary,
                fontSize: 15.5,
                fontWeight: FontWeight.w700,
                letterSpacing: -0.3,
              ),
            ),
            const SizedBox(width: 10),
          ],
          if (_voiceState == VoiceConnectionState.connected && showLabels)
            _StatsPill(stats: _stats),
          const Spacer(),
          _TopPillButton(
            icon: Icons.group_rounded,
            label: '${_participants.length}/5',
            tooltip: 'Katılımcılar',
            onTap: null,
          ),
          const SizedBox(width: 6),
          _TopPillButton(
            icon: Icons.music_note_rounded,
            label: showLabels ? 'Müzik' : null,
            tooltip: 'Müzik Botu',
            active: _openDrawer == _OpenDrawer.music || _musicState.isPlaying,
            onTap: () => _toggleDrawer(_OpenDrawer.music),
          ),
          const SizedBox(width: 6),
          _TopPillButton(
            icon: Icons.history_rounded,
            label: showLabels ? 'Geçmiş' : null,
            tooltip: 'Geçmiş',
            active: _openDrawer == _OpenDrawer.history,
            onTap: () => _toggleDrawer(_OpenDrawer.history),
          ),
          const SizedBox(width: 6),
          _TopPillButton(
            icon: Icons.settings_rounded,
            label: showLabels ? 'Ayarlar' : null,
            tooltip: 'Ayarlar',
            active: _openDrawer == _OpenDrawer.settings,
            onTap: () => _toggleDrawer(_OpenDrawer.settings),
          ),
          const SizedBox(width: 6),
          if (_availableUpdate != null)
            Padding(
              padding: const EdgeInsets.only(right: 6),
              child: _TopPillButton(
                icon: Icons.system_update_rounded,
                label: showLabels ? 'Güncelle' : null,
                tooltip: 'Yeni güncelleme var',
                active: true,
                onTap: () => unawaited(_checkForUpdates(manual: true)),
              ),
            ),
          _TopPillButton(
            icon: Icons.logout_rounded,
            label: showLabels ? 'Odadan ayrıl' : null,
            tooltip: 'Odadan ayrıl',
            danger: true,
            onTap: _isLeaving ? null : () => unawaited(_leaveRoom()),
          ),
        ],
      ),
    );
  }

  Widget _buildCinemaDock(bool compact) {
    final iconSize = compact ? 34.0 : 38.0;
    return Container(
      padding: EdgeInsets.symmetric(
        horizontal: compact ? 6 : 8,
        vertical: compact ? 5 : 6,
      ),
      decoration: BoxDecoration(
        color: const Color(0xDD18131C),
        borderRadius: BorderRadius.circular(999),
        border: Border.all(color: ChatLineColors.border),
        boxShadow: [
          BoxShadow(
            color: Colors.black.withValues(alpha: 0.5),
            blurRadius: 28,
            offset: const Offset(0, 10),
          ),
        ],
      ),
      child: SingleChildScrollView(
        scrollDirection: Axis.horizontal,
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            _DockIconBtn(
              size: iconSize,
              icon: _micEnabled ? Icons.mic_rounded : Icons.mic_off_rounded,
              tooltip: _pttEnabled
                  ? 'Bas-Konuş ($_pttKeyLabel)'
                  : (_micEnabled
                      ? 'Mikrofonu kapat ($_micKeyLabel)'
                      : 'Mikrofonu aç ($_micKeyLabel)'),
              selected: _micEnabled,
              glow: _speakingPeerIds.contains(widget.peerId),
              danger: !_micEnabled,
              onTap: () => unawaited(_toggleMicrophone()),
            ),
            const SizedBox(width: 5),
            _DockIconBtn(
              size: iconSize,
              icon: _deafened
                  ? Icons.headset_off_rounded
                  : Icons.headset_rounded,
              tooltip: _deafened
                  ? 'Hoparlörü aç ($_deafenKeyLabel)'
                  : 'Hoparlörü kapat ($_deafenKeyLabel)',
              selected: !_deafened,
              danger: _deafened,
              onTap: () => unawaited(_toggleDeafen()),
            ),
            const SizedBox(width: 5),
            _DockIconBtn(
              size: iconSize,
              icon: _noiseSuppression
                  ? Icons.noise_aware_rounded
                  : Icons.noise_control_off_rounded,
              tooltip: _noiseSuppression
                  ? 'Gürültü engelleme açık'
                  : 'Gürültü engelleme kapalı',
              selected: _noiseSuppression,
              onTap: () => unawaited(_setNoiseSuppression(!_noiseSuppression)),
            ),
            const SizedBox(width: 5),
            _DockIconBtn(
              size: iconSize,
              icon: _camEnabled
                  ? Icons.videocam_rounded
                  : Icons.videocam_off_rounded,
              tooltip: _camEnabled ? 'Kamerayı kapat' : 'Kamerayı aç',
              selected: _camEnabled,
              onTap: () => unawaited(_toggleCamera()),
            ),
            const SizedBox(width: 5),
            _DockIconBtn(
              size: iconSize,
              icon: _screenShareEnabled
                  ? Icons.stop_screen_share_rounded
                  : Icons.screen_share_rounded,
              tooltip:
                  _screenShareEnabled ? 'Paylaşımı durdur' : 'Ekran paylaş',
              selected: _screenShareEnabled,
              onTap: () => unawaited(_toggleScreenShare()),
            ),
            const SizedBox(width: 6),
            Material(
              color: ChatLineColors.orange,
              borderRadius: BorderRadius.circular(999),
              child: InkWell(
                onTap: () => unawaited(_toggleWatchParty()),
                borderRadius: BorderRadius.circular(999),
                child: Padding(
                  padding: EdgeInsets.symmetric(
                    horizontal: compact ? 10 : 14,
                    vertical: compact ? 8 : 9,
                  ),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      const Icon(
                        Icons.play_arrow_rounded,
                        color: ChatLineColors.onOrange,
                        size: 16,
                      ),
                      const SizedBox(width: 4),
                      Text(
                        compact ? 'İzle' : 'Birlikte izle',
                        style: const TextStyle(
                          color: ChatLineColors.onOrange,
                          fontSize: 12.5,
                          fontWeight: FontWeight.w700,
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ),
            const SizedBox(width: 6),
            _DockIconBtn(
              size: iconSize,
              icon: Icons.chat_bubble_outline_rounded,
              tooltip: 'Sohbet',
              selected: _openDrawer == _OpenDrawer.chat,
              onTap: () => _toggleDrawer(_OpenDrawer.chat),
            ),
            const SizedBox(width: 5),
            _DockIconBtn(
              size: iconSize,
              icon: _isFullscreen
                  ? Icons.fullscreen_exit_rounded
                  : Icons.fullscreen_rounded,
              tooltip: _isFullscreen ? 'Normal görünüm' : 'Tam ekran / Yatay',
              selected: _isFullscreen,
              onTap: () => unawaited(_toggleFullscreen()),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildActiveDrawer() {
    final title = switch (_openDrawer) {
      _OpenDrawer.chat => 'Sohbet',
      _OpenDrawer.music => 'Müzik Botu',
      _OpenDrawer.history => 'Geçmiş',
      _OpenDrawer.settings => 'Ayarlar',
      _OpenDrawer.none => '',
    };

    return Container(
      decoration: const BoxDecoration(
        color: Color(0xF5241E27),
        border: Border(left: BorderSide(color: ChatLineColors.border)),
      ),
      child: Column(
        children: [
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 18, vertical: 14),
            decoration: const BoxDecoration(
              border: Border(bottom: BorderSide(color: ChatLineColors.border)),
            ),
            child: Row(
              children: [
                Text(
                  title,
                  style: const TextStyle(
                    color: ChatLineColors.textPrimary,
                    fontSize: 15.5,
                    fontWeight: FontWeight.w700,
                  ),
                ),
                const Spacer(),
                IconButton(
                  onPressed: () => _toggleDrawer(_OpenDrawer.none),
                  icon: const Icon(
                    Icons.close_rounded,
                    color: ChatLineColors.textMuted,
                    size: 20,
                  ),
                ),
              ],
            ),
          ),
          Expanded(
            child: switch (_openDrawer) {
              _OpenDrawer.chat => _buildChatDrawerBody(),
              _OpenDrawer.music => _buildMusicDrawerBody(),
              _OpenDrawer.history => _buildHistoryDrawerBody(),
              _OpenDrawer.settings => _buildSettingsDrawerBody(),
              _OpenDrawer.none => const SizedBox.shrink(),
            },
          ),
        ],
      ),
    );
  }

  Widget _buildChatDrawerBody() {
    return Column(
      children: [
        Expanded(
          child: _messages.isEmpty
              ? const Center(
                  child: Text(
                    'Henüz mesaj yok.',
                    style: TextStyle(
                      color: ChatLineColors.textMuted,
                      fontSize: 13,
                    ),
                  ),
                )
              : ListView.builder(
                  controller: _chatScrollController,
                  padding: const EdgeInsets.all(14),
                  itemCount: _messages.length,
                  itemBuilder: (context, index) {
                    final msg = _messages[index];
                    final isMe = msg.senderId == widget.peerId;
                    return Align(
                      alignment:
                          isMe ? Alignment.centerRight : Alignment.centerLeft,
                      child: Container(
                        margin: const EdgeInsets.only(bottom: 8),
                        padding: const EdgeInsets.symmetric(
                          horizontal: 12,
                          vertical: 8,
                        ),
                        constraints: const BoxConstraints(maxWidth: 240),
                        decoration: BoxDecoration(
                          color: isMe
                              ? ChatLineColors.orange.withValues(alpha: 0.18)
                              : ChatLineColors.surfaceHover,
                          borderRadius: BorderRadius.circular(14),
                          border: isMe
                              ? Border.all(
                                  color: ChatLineColors.orange
                                      .withValues(alpha: 0.35),
                                )
                              : null,
                        ),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              isMe ? 'Sen' : msg.senderName,
                              style: const TextStyle(
                                color: ChatLineColors.orangeSoft,
                                fontSize: 10.5,
                                fontWeight: FontWeight.w700,
                              ),
                            ),
                            const SizedBox(height: 2),
                            Text(
                              msg.text,
                              style: const TextStyle(
                                color: ChatLineColors.textPrimary,
                                fontSize: 13,
                              ),
                            ),
                          ],
                        ),
                      ),
                    );
                  },
                ),
        ),
        Container(
          padding: const EdgeInsets.all(12),
          decoration: const BoxDecoration(
            border: Border(top: BorderSide(color: ChatLineColors.border)),
          ),
          child: Row(
            children: [
              Expanded(
                child: TextField(
                  controller: _chatInputController,
                  style: const TextStyle(
                    color: ChatLineColors.textPrimary,
                    fontSize: 13,
                  ),
                  decoration: const InputDecoration(
                    isDense: true,
                    contentPadding: EdgeInsets.symmetric(
                      horizontal: 12,
                      vertical: 10,
                    ),
                    hintText: 'Mesaj yaz...',
                  ),
                  onSubmitted: (_) => unawaited(_sendChatMessage()),
                ),
              ),
              const SizedBox(width: 8),
              ElevatedButton(
                onPressed: () => unawaited(_sendChatMessage()),
                style: ElevatedButton.styleFrom(
                  backgroundColor: ChatLineColors.orange,
                  foregroundColor: ChatLineColors.onOrange,
                  elevation: 0,
                  padding: const EdgeInsets.symmetric(
                    horizontal: 14,
                    vertical: 11,
                  ),
                  shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(12),
                  ),
                ),
                child: const Text(
                  'Gönder',
                  style: TextStyle(fontWeight: FontWeight.w700, fontSize: 12.5),
                ),
              ),
            ],
          ),
        ),
      ],
    );
  }

  String _formatMusicDuration(Duration d) {
    final totalSec = d.inSeconds.clamp(0, 35999);
    final m = (totalSec ~/ 60).toString().padLeft(2, '0');
    final s = (totalSec % 60).toString().padLeft(2, '0');
    return '$m:$s';
  }

  Future<void> _addMusicTrack() async {
    final url = _musicUrlController.text.trim();
    if (url.isEmpty) return;
    final title = _musicTitleController.text.trim();
    _musicUrlController.clear();
    _musicTitleController.clear();
    try {
      await _musicBotService.addTrack(url: url, title: title);
      _showToast('Parça sıraya eklendi');
    } catch (_) {
      _showToast('Parça eklenemedi');
    }
  }

  Widget _buildMusicDrawerBody() {
    final current = _musicState.currentTrack;
    final maxMs = _musicDuration.inMilliseconds > 0
        ? _musicDuration.inMilliseconds.toDouble()
        : 1.0;
    final valueMs =
        _musicPosition.inMilliseconds.clamp(0, maxMs.round()).toDouble();

    return ListView(
      padding: const EdgeInsets.all(14),
      children: [
        // Şimdi Çalan kartı
        Container(
          padding: const EdgeInsets.all(14),
          decoration: BoxDecoration(
            color: ChatLineColors.surfaceHover,
            borderRadius: BorderRadius.circular(14),
            border: Border.all(
              color: _musicState.isPlaying
                  ? ChatLineColors.orange.withValues(alpha: 0.6)
                  : ChatLineColors.border,
            ),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Row(
                children: [
                  Container(
                    width: 38,
                    height: 38,
                    decoration: BoxDecoration(
                      color: ChatLineColors.orange.withValues(alpha: 0.18),
                      borderRadius: BorderRadius.circular(10),
                    ),
                    child: const Icon(
                      Icons.graphic_eq_rounded,
                      color: ChatLineColors.orange,
                      size: 20,
                    ),
                  ),
                  const SizedBox(width: 10),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          current?.title ?? 'Şu an bir şey çalmıyor',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(
                            color: ChatLineColors.textPrimary,
                            fontSize: 13.5,
                            fontWeight: FontWeight.w700,
                          ),
                        ),
                        Text(
                          current != null
                              ? 'Ekleyen: ${current.addedBy}'
                              : 'Aşağıdan ses veya radyo linki ekleyin',
                          style: const TextStyle(
                            color: ChatLineColors.textMuted,
                            fontSize: 11.5,
                          ),
                        ),
                      ],
                    ),
                  ),
                ],
              ),
              if (current != null) ...[
                const SizedBox(height: 10),
                Slider(
                  min: 0,
                  max: maxMs,
                  value: valueMs,
                  activeColor: ChatLineColors.orange,
                  inactiveColor: ChatLineColors.border,
                  onChanged: (v) {
                    setState(
                      () => _musicPosition = Duration(milliseconds: v.round()),
                    );
                  },
                  onChangeEnd: (v) =>
                      unawaited(_musicBotService.seek(v.round())),
                ),
                Row(
                  mainAxisAlignment: MainAxisAlignment.spaceBetween,
                  children: [
                    Text(
                      _formatMusicDuration(_musicPosition),
                      style: const TextStyle(
                        color: ChatLineColors.textMuted,
                        fontSize: 11,
                      ),
                    ),
                    Text(
                      _formatMusicDuration(_musicDuration),
                      style: const TextStyle(
                        color: ChatLineColors.textMuted,
                        fontSize: 11,
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 6),
                Row(
                  mainAxisAlignment: MainAxisAlignment.center,
                  children: [
                    IconButton(
                      onPressed: () => unawaited(_musicBotService.previous()),
                      icon: const Icon(Icons.skip_previous_rounded),
                    ),
                    IconButton.filled(
                      onPressed: () =>
                          unawaited(_musicBotService.togglePlayPause()),
                      style: IconButton.styleFrom(
                        backgroundColor: ChatLineColors.orange,
                        foregroundColor: ChatLineColors.onOrange,
                      ),
                      icon: Icon(
                        _musicState.isPlaying
                            ? Icons.pause_rounded
                            : Icons.play_arrow_rounded,
                      ),
                    ),
                    IconButton(
                      onPressed: () => unawaited(_musicBotService.next()),
                      icon: const Icon(Icons.skip_next_rounded),
                    ),
                  ],
                ),
              ],
            ],
          ),
        ),
        const SizedBox(height: 14),

        // Kişiye özel bot ses seviyesi
        Row(
          mainAxisAlignment: MainAxisAlignment.spaceBetween,
          children: [
            const Text(
              'BOT SES SEVİYESİ (SENİN)',
              style: TextStyle(
                color: ChatLineColors.textMuted,
                fontSize: 11,
                fontWeight: FontWeight.w700,
                letterSpacing: 0.6,
              ),
            ),
            Text(
              '%${(_musicLocalVolume * 100).round()}',
              style: const TextStyle(
                color: ChatLineColors.orangeSoft,
                fontSize: 12,
                fontWeight: FontWeight.w700,
              ),
            ),
          ],
        ),
        Slider(
          min: 0,
          max: 1,
          value: _musicLocalVolume,
          activeColor: ChatLineColors.orangeSoft,
          inactiveColor: ChatLineColors.border,
          onChanged: (v) {
            setState(() => _musicLocalVolume = v);
            unawaited(_musicBotService.setLocalVolume(v));
          },
        ),
        const Divider(),
        const SizedBox(height: 10),

        // Şarkı / Radyo Ekle
        const Text(
          'PARÇA / RADYO EKLE',
          style: TextStyle(
            color: ChatLineColors.textMuted,
            fontSize: 11,
            fontWeight: FontWeight.w700,
            letterSpacing: 0.6,
          ),
        ),
        const SizedBox(height: 8),
        TextField(
          controller: _musicTitleController,
          style: const TextStyle(
            color: ChatLineColors.textPrimary,
            fontSize: 12.5,
          ),
          decoration: const InputDecoration(
            isDense: true,
            contentPadding: EdgeInsets.symmetric(horizontal: 12, vertical: 10),
            hintText: 'Parça adı (isteğe bağlı)',
          ),
        ),
        const SizedBox(height: 8),
        TextField(
          controller: _musicUrlController,
          style: const TextStyle(
            color: ChatLineColors.textPrimary,
            fontSize: 12.5,
          ),
          decoration: const InputDecoration(
            isDense: true,
            contentPadding: EdgeInsets.symmetric(horizontal: 12, vertical: 10),
            hintText: 'Doğrudan link (.mp3, .m4a, .m3u8)',
          ),
          onSubmitted: (_) => unawaited(_addMusicTrack()),
        ),
        const SizedBox(height: 8),
        ElevatedButton.icon(
          onPressed: () => unawaited(_addMusicTrack()),
          style: ElevatedButton.styleFrom(
            backgroundColor: ChatLineColors.orange,
            foregroundColor: ChatLineColors.onOrange,
            elevation: 0,
            shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(10),
            ),
          ),
          icon: const Icon(Icons.add_rounded, size: 18),
          label: const Text(
            'Sıraya Ekle',
            style: TextStyle(fontWeight: FontWeight.w700),
          ),
        ),
        const SizedBox(height: 14),

        // Çalma Sırası
        if (_musicState.queue.isNotEmpty) ...[
          const Text(
            'ÇALMA SIRASI',
            style: TextStyle(
              color: ChatLineColors.textMuted,
              fontSize: 11,
              fontWeight: FontWeight.w700,
              letterSpacing: 0.6,
            ),
          ),
          const SizedBox(height: 8),
          for (var i = 0; i < _musicState.queue.length; i++)
            Container(
              margin: const EdgeInsets.only(bottom: 6),
              decoration: BoxDecoration(
                color: i == _musicState.currentIndex
                    ? ChatLineColors.orange.withValues(alpha: 0.14)
                    : ChatLineColors.surfaceHover,
                borderRadius: BorderRadius.circular(10),
                border: Border.all(
                  color: i == _musicState.currentIndex
                      ? ChatLineColors.orange.withValues(alpha: 0.5)
                      : ChatLineColors.border,
                ),
              ),
              child: ListTile(
                dense: true,
                onTap: () => unawaited(_musicBotService.selectTrack(i)),
                title: Text(
                  _musicState.queue[i].title,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(
                    color: ChatLineColors.textPrimary,
                    fontSize: 12.5,
                    fontWeight: FontWeight.w600,
                  ),
                ),
                subtitle: Text(
                  _musicState.queue[i].addedBy,
                  style: const TextStyle(
                    color: ChatLineColors.textMuted,
                    fontSize: 11,
                  ),
                ),
                trailing: IconButton(
                  icon: const Icon(
                    Icons.delete_outline_rounded,
                    size: 18,
                    color: ChatLineColors.textMuted,
                  ),
                  onPressed: () => unawaited(_musicBotService.removeTrack(i)),
                ),
              ),
            ),
        ],
      ],
    );
  }

  Widget _buildHistoryDrawerBody() {
    if (_history.isEmpty) {
      return const Center(
        child: Text(
          'Henüz geçmiş kaydı yok.',
          style: TextStyle(color: ChatLineColors.textMuted, fontSize: 13),
        ),
      );
    }

    return ListView.separated(
      padding: const EdgeInsets.all(14),
      itemCount: _history.length,
      separatorBuilder: (_, _) => const SizedBox(height: 8),
      itemBuilder: (context, index) {
        final item = _history[index];
        final dt = DateTime.fromMillisecondsSinceEpoch(item.timestamp);
        final dateStr =
            '${dt.day.toString().padLeft(2, '0')}.${dt.month.toString().padLeft(2, '0')}.${dt.year} · ${dt.hour.toString().padLeft(2, '0')}:${dt.minute.toString().padLeft(2, '0')}';

        return Container(
          padding: const EdgeInsets.all(12),
          decoration: BoxDecoration(
            color: ChatLineColors.surfaceHover,
            borderRadius: BorderRadius.circular(12),
            border: Border.all(color: ChatLineColors.border),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                item.title,
                style: const TextStyle(
                  color: ChatLineColors.textPrimary,
                  fontSize: 13,
                  fontWeight: FontWeight.w600,
                ),
              ),
              const SizedBox(height: 3),
              Text(
                '$dateStr · Oda ${item.roomCode}',
                style: const TextStyle(
                  color: ChatLineColors.textMuted,
                  fontSize: 11.5,
                ),
              ),
            ],
          ),
        );
      },
    );
  }

  Widget _buildSettingsDrawerBody() {
    return ListView(
      padding: const EdgeInsets.all(16),
      children: [
        const Text(
          'PROFİL FOTOĞRAFI',
          style: TextStyle(
            color: ChatLineColors.textMuted,
            fontSize: 11,
            fontWeight: FontWeight.w700,
            letterSpacing: 0.7,
          ),
        ),
        const SizedBox(height: 10),
        Row(
          children: [
            _buildAvatar(
              widget.userName,
              ChatLineColors.orange,
              true,
              avatarBytes: _decodeAvatar(_localAvatarBase64),
              radius: 26,
            ),
            const SizedBox(width: 12),
            Expanded(
              child: OutlinedButton.icon(
                onPressed: () => unawaited(_changeAvatar()),
                icon: const Icon(Icons.camera_alt_rounded, size: 17),
                label: const Text('Fotoğraf Seç'),
              ),
            ),
          ],
        ),
        const SizedBox(height: 20),
        const Divider(),
        const SizedBox(height: 14),
        const Text(
          'MİKROFON SEÇİMİ',
          style: TextStyle(
            color: ChatLineColors.textMuted,
            fontSize: 11,
            fontWeight: FontWeight.w700,
            letterSpacing: 0.7,
          ),
        ),
        const SizedBox(height: 8),
        if (_audioInputs.isEmpty)
          const Text(
            'Mikrofon cihazı bulunamadı.',
            style: TextStyle(color: ChatLineColors.textMuted, fontSize: 12),
          )
        else
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 12),
            decoration: BoxDecoration(
              color: ChatLineColors.surfaceHover,
              borderRadius: BorderRadius.circular(12),
              border: Border.all(color: ChatLineColors.border),
            ),
            child: DropdownButtonHideUnderline(
              child: DropdownButton<String>(
                isExpanded: true,
                value: _audioInputs.any(
                  (d) => d.deviceId == _selectedAudioInputId,
                )
                    ? _selectedAudioInputId
                    : _audioInputs.first.deviceId,
                dropdownColor: ChatLineColors.surfaceCard,
                style: const TextStyle(
                  color: ChatLineColors.textPrimary,
                  fontSize: 12.5,
                ),
                items: [
                  for (final device in _audioInputs)
                    DropdownMenuItem(
                      value: device.deviceId,
                      child: Text(
                        device.label.isNotEmpty ? device.label : 'Mikrofon',
                        overflow: TextOverflow.ellipsis,
                      ),
                    ),
                ],
                onChanged: (deviceId) {
                  if (deviceId == null) return;
                  setState(() => _selectedAudioInputId = deviceId);
                  unawaited(() async {
                    final prefs = await SharedPreferences.getInstance();
                    await prefs.setString(_prefMicDeviceKey, deviceId);
                    final ok = await _voiceService.setAudioInputDevice(deviceId);
                    if (ok) _showToast('Mikrofon değiştirildi');
                  }());
                },
              ),
            ),
          ),
        const SizedBox(height: 18),
        const Text(
          'MİKROFON MODU',
          style: TextStyle(
            color: ChatLineColors.textMuted,
            fontSize: 11,
            fontWeight: FontWeight.w700,
            letterSpacing: 0.7,
          ),
        ),
        const SizedBox(height: 8),
        Wrap(
          spacing: 8,
          children: [
            ChoiceChip(
              label: const Text('Sürekli Açık'),
              selected: !_pttEnabled,
              selectedColor: ChatLineColors.orange,
              labelStyle: TextStyle(
                color: !_pttEnabled
                    ? ChatLineColors.onOrange
                    : ChatLineColors.textPrimary,
                fontWeight: FontWeight.w700,
                fontSize: 12,
              ),
              onSelected: (_) => unawaited(_setPttEnabled(false)),
            ),
            ChoiceChip(
              label: const Text('Bas-Konuş'),
              selected: _pttEnabled,
              selectedColor: ChatLineColors.orange,
              labelStyle: TextStyle(
                color: _pttEnabled
                    ? ChatLineColors.onOrange
                    : ChatLineColors.textPrimary,
                fontWeight: FontWeight.w700,
                fontSize: 12,
              ),
              onSelected: (_) => unawaited(_setPttEnabled(true)),
            ),
          ],
        ),
        const SizedBox(height: 18),
        const Text(
          'TUŞ ATAMALARI',
          style: TextStyle(
            color: ChatLineColors.textMuted,
            fontSize: 11,
            fontWeight: FontWeight.w700,
            letterSpacing: 0.7,
          ),
        ),
        const SizedBox(height: 8),
        _buildKeybindRow(
          label: 'Mikrofon Aç / Kapat',
          keyLabel: _micKeyLabel,
          target: _KeybindTarget.mic,
        ),
        const SizedBox(height: 6),
        _buildKeybindRow(
          label: 'Hoparlör Aç / Kapat',
          keyLabel: _deafenKeyLabel,
          target: _KeybindTarget.deafen,
        ),
        const SizedBox(height: 6),
        _buildKeybindRow(
          label: 'Kamera Aç / Kapat',
          keyLabel: _camKeyLabel,
          target: _KeybindTarget.camera,
        ),
        if (_pttEnabled) ...[
          const SizedBox(height: 6),
          _buildKeybindRow(
            label: 'Bas-Konuş',
            keyLabel: _pttKeyLabel,
            target: _KeybindTarget.ptt,
          ),
        ],
        const SizedBox(height: 12),
        Container(
          padding: const EdgeInsets.all(12),
          decoration: BoxDecoration(
            color: ChatLineColors.surfaceHover,
            borderRadius: BorderRadius.circular(12),
            border: Border.all(
              color: _isMicTesting
                  ? ChatLineColors.orange.withValues(alpha: 0.6)
                  : ChatLineColors.border,
            ),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Row(
                children: [
                  const Expanded(
                    child: Text(
                      'MİKROFON TESTİ',
                      style: TextStyle(
                        color: ChatLineColors.textMuted,
                        fontSize: 11,
                        fontWeight: FontWeight.w700,
                        letterSpacing: 0.6,
                      ),
                    ),
                  ),
                  ElevatedButton.icon(
                    onPressed: () => unawaited(_toggleMicTest()),
                    style: ElevatedButton.styleFrom(
                      backgroundColor: _isMicTesting
                          ? ChatLineColors.danger
                          : ChatLineColors.orange,
                      foregroundColor: _isMicTesting
                          ? Colors.white
                          : ChatLineColors.onOrange,
                      elevation: 0,
                      padding: const EdgeInsets.symmetric(
                        horizontal: 12,
                        vertical: 7,
                      ),
                      shape: RoundedRectangleBorder(
                        borderRadius: BorderRadius.circular(8),
                      ),
                    ),
                    icon: Icon(
                      _isMicTesting ? Icons.stop_rounded : Icons.hearing_rounded,
                      size: 16,
                    ),
                    label: Text(
                      _isMicTesting ? 'Durdur' : 'Sesini Test Et',
                      style: const TextStyle(
                        fontSize: 12,
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 10),
              ClipRRect(
                borderRadius: BorderRadius.circular(999),
                child: LinearProgressIndicator(
                  value: _isMicTesting ? _micTestLevel : 0,
                  minHeight: 8,
                  backgroundColor: ChatLineColors.bgDarkest,
                  color: _micTestLevel > 0.75
                      ? ChatLineColors.danger
                      : ChatLineColors.orange,
                ),
              ),
              const SizedBox(height: 10),
              Row(
                mainAxisAlignment: MainAxisAlignment.spaceBetween,
                children: [
                  const Text(
                    'Test Dinleme Seviyesi',
                    style: TextStyle(
                      color: ChatLineColors.textMuted,
                      fontSize: 11.5,
                    ),
                  ),
                  Text(
                    '%${(_micTestVolume * 100).round()}',
                    style: const TextStyle(
                      color: ChatLineColors.orangeSoft,
                      fontSize: 11.5,
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                ],
              ),
              Slider(
                min: 0,
                max: 2,
                value: _micTestVolume,
                activeColor: ChatLineColors.orangeSoft,
                inactiveColor: ChatLineColors.border,
                onChanged: (v) {
                  setState(() => _micTestVolume = v);
                  unawaited(_voiceService.setMicTestVolume(v));
                },
              ),
              const Text(
                'Konuşarak kendi sesini anlık duyabilirsin. Giriş kazancını (boost) Windows Ses Ayarları belirler; karşı taraf da sağ tıklayarak sesini %500\'e kadar yükseltebilir.',
                style: TextStyle(
                  color: ChatLineColors.textMuted,
                  fontSize: 10.5,
                  height: 1.35,
                ),
              ),
            ],
          ),
        ),
        const SizedBox(height: 12),
        Container(
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 2),
          decoration: BoxDecoration(
            color: ChatLineColors.surfaceHover,
            borderRadius: BorderRadius.circular(12),
            border: Border.all(color: ChatLineColors.border),
          ),
          child: Column(
            children: [
              SwitchListTile(
                contentPadding: EdgeInsets.zero,
                dense: true,
                activeThumbColor: ChatLineColors.orange,
                value: _noiseSuppression,
                onChanged: (v) => unawaited(_setNoiseSuppression(v)),
                title: const Text(
                  'Gürültü Engelleme',
                  style: TextStyle(
                    color: ChatLineColors.textPrimary,
                    fontSize: 13,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
              const Divider(height: 1),
              SwitchListTile(
                contentPadding: EdgeInsets.zero,
                dense: true,
                activeThumbColor: ChatLineColors.orange,
                value: _echoCancellation,
                onChanged: (v) => unawaited(_setEchoCancellation(v)),
                title: const Text(
                  'Yankı Engelleme',
                  style: TextStyle(
                    color: ChatLineColors.textPrimary,
                    fontSize: 13,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
            ],
          ),
        ),
        const SizedBox(height: 18),
        const Text(
          'HOPARLÖR / KULAKLIK SEÇİMİ',
          style: TextStyle(
            color: ChatLineColors.textMuted,
            fontSize: 11,
            fontWeight: FontWeight.w700,
            letterSpacing: 0.7,
          ),
        ),
        const SizedBox(height: 8),
        if (_audioOutputs.isEmpty)
          const Text(
            'Ses çıkış cihazı bulunamadı.',
            style: TextStyle(color: ChatLineColors.textMuted, fontSize: 12),
          )
        else
          _buildDeviceDropdown(
            devices: _audioOutputs,
            selectedId: _selectedAudioOutputId,
            fallbackLabel: 'Ses Çıkışı',
            onSelected: (deviceId) {
              setState(() => _selectedAudioOutputId = deviceId);
              unawaited(() async {
                final prefs = await SharedPreferences.getInstance();
                await prefs.setString(_prefOutDeviceKey, deviceId);
                final ok = await _voiceService.setAudioOutputDevice(deviceId);
                if (ok) _showToast('Ses çıkışı değiştirildi');
              }());
            },
          ),
        const SizedBox(height: 18),
        const Text(
          'KAMERA SEÇİMİ',
          style: TextStyle(
            color: ChatLineColors.textMuted,
            fontSize: 11,
            fontWeight: FontWeight.w700,
            letterSpacing: 0.7,
          ),
        ),
        const SizedBox(height: 8),
        if (_videoInputs.isEmpty)
          const Text(
            'Kamera cihazı bulunamadı.',
            style: TextStyle(color: ChatLineColors.textMuted, fontSize: 12),
          )
        else
          _buildDeviceDropdown(
            devices: _videoInputs,
            selectedId: _selectedVideoInputId,
            fallbackLabel: 'Kamera',
            onSelected: (deviceId) {
              setState(() => _selectedVideoInputId = deviceId);
              unawaited(() async {
                final prefs = await SharedPreferences.getInstance();
                await prefs.setString(_prefCamDeviceKey, deviceId);
                final ok = await _voiceService.setVideoInputDevice(deviceId);
                if (ok) _showToast('Kamera değiştirildi');
              }());
            },
          ),
        const SizedBox(height: 18),
        const Text(
          'KAMERA ODAĞI (16:9 KIRPMA)',
          style: TextStyle(
            color: ChatLineColors.textMuted,
            fontSize: 11,
            fontWeight: FontWeight.w700,
            letterSpacing: 0.7,
          ),
        ),
        const SizedBox(height: 6),
        const Text(
          'Kamerada yalnızca seçtiğin tarafın görünmesi için odak alanı seç:',
          style: TextStyle(
            color: ChatLineColors.textMuted,
            fontSize: 12,
            height: 1.4,
          ),
        ),
        const SizedBox(height: 8),
        Wrap(
          spacing: 8,
          children: [
            for (final entry in const [
              (_CameraCrop.left, 'Sol'),
              (_CameraCrop.center, 'Orta'),
              (_CameraCrop.right, 'Sağ'),
            ])
              ChoiceChip(
                label: Text(entry.$2),
                selected: _cameraCrop == entry.$1,
                selectedColor: ChatLineColors.orange,
                labelStyle: TextStyle(
                  color: _cameraCrop == entry.$1
                      ? ChatLineColors.onOrange
                      : ChatLineColors.textPrimary,
                  fontWeight: FontWeight.w700,
                ),
                onSelected: (_) => unawaited(_saveCameraCrop(entry.$1)),
              ),
          ],
        ),
        const SizedBox(height: 20),
        const Divider(),
        const SizedBox(height: 14),
        const Text(
          'KAMERA YERLEŞİMİ',
          style: TextStyle(
            color: ChatLineColors.textMuted,
            fontSize: 11,
            fontWeight: FontWeight.w700,
            letterSpacing: 0.7,
          ),
        ),
        const SizedBox(height: 6),
        const Text(
          'Bu ayar yalnızca kendi cihazınızdaki görünümü değiştirir; karşı taraf kendi düzenini ayrıca seçebilir.',
          style: TextStyle(
            color: ChatLineColors.textMuted,
            fontSize: 12,
            height: 1.4,
          ),
        ),
        const SizedBox(height: 12),
        _buildLayoutOption(
          layout: _CameraLayout.corner,
          title: 'Köşe',
          subtitle: 'Sağ üstte yan yana iki küçük kart',
        ),
        const SizedBox(height: 8),
        _buildLayoutOption(
          layout: _CameraLayout.side,
          title: 'Yan Şerit',
          subtitle: 'Sağ kenarda alt alta (yatay film için ideal)',
        ),
        const SizedBox(height: 8),
        _buildLayoutOption(
          layout: _CameraLayout.mini,
          title: 'Mini Balon',
          subtitle: 'Köşede iki küçük yuvarlak yüz balonu',
        ),
        const SizedBox(height: 24),
        const Divider(),
        const SizedBox(height: 12),
        OutlinedButton.icon(
          onPressed: _isCheckingUpdate
              ? null
              : () => unawaited(_checkForUpdates(manual: true)),
          icon: const Icon(Icons.update_rounded, size: 18),
          label: Text(
            _currentVersion != null
                ? 'Güncellemeleri kontrol et (v$_currentVersion)'
                : 'Güncellemeleri kontrol et',
          ),
        ),
      ],
    );
  }

  Widget _buildKeybindRow({
    required String label,
    required String keyLabel,
    required _KeybindTarget target,
  }) {
    final isBinding = _bindingTarget == target;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
      decoration: BoxDecoration(
        color: isBinding
            ? ChatLineColors.orange.withValues(alpha: 0.14)
            : ChatLineColors.surfaceHover,
        borderRadius: BorderRadius.circular(10),
        border: Border.all(
          color: isBinding ? ChatLineColors.orange : ChatLineColors.border,
        ),
      ),
      child: Row(
        children: [
          Expanded(
            child: Text(
              label,
              style: const TextStyle(
                color: ChatLineColors.textPrimary,
                fontSize: 12.5,
                fontWeight: FontWeight.w600,
              ),
            ),
          ),
          TextButton(
            onPressed: () => setState(
              () => _bindingTarget = isBinding ? _KeybindTarget.none : target,
            ),
            style: TextButton.styleFrom(
              backgroundColor: ChatLineColors.bgDarkest,
              foregroundColor:
                  isBinding ? ChatLineColors.orange : ChatLineColors.orangeSoft,
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
              minimumSize: Size.zero,
              shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(8),
                side: BorderSide(
                  color:
                      isBinding ? ChatLineColors.orange : ChatLineColors.border,
                ),
              ),
            ),
            child: Text(
              isBinding ? 'Bir tuşa basın...' : keyLabel,
              style: const TextStyle(fontSize: 12, fontWeight: FontWeight.w700),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildDeviceDropdown({
    required List<MediaDeviceInfo> devices,
    required String? selectedId,
    required String fallbackLabel,
    required void Function(String deviceId) onSelected,
  }) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 12),
      decoration: BoxDecoration(
        color: ChatLineColors.surfaceHover,
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: ChatLineColors.border),
      ),
      child: DropdownButtonHideUnderline(
        child: DropdownButton<String>(
          isExpanded: true,
          value: devices.any((d) => d.deviceId == selectedId)
              ? selectedId
              : devices.first.deviceId,
          dropdownColor: ChatLineColors.surfaceCard,
          style: const TextStyle(
            color: ChatLineColors.textPrimary,
            fontSize: 12.5,
          ),
          items: [
            for (final device in devices)
              DropdownMenuItem(
                value: device.deviceId,
                child: Text(
                  device.label.isNotEmpty ? device.label : fallbackLabel,
                  overflow: TextOverflow.ellipsis,
                ),
              ),
          ],
          onChanged: (deviceId) {
            if (deviceId != null) onSelected(deviceId);
          },
        ),
      ),
    );
  }

  Widget _buildLayoutOption({
    required _CameraLayout layout,
    required String title,
    required String subtitle,
  }) {
    final selected = _cameraLayout == layout;
    return Material(
      color: selected
          ? ChatLineColors.orange.withValues(alpha: 0.14)
          : ChatLineColors.surfaceHover,
      borderRadius: BorderRadius.circular(12),
      child: InkWell(
        onTap: () => unawaited(_saveCameraLayout(layout)),
        borderRadius: BorderRadius.circular(12),
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 13, vertical: 12),
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(12),
            border: Border.all(
              color: selected ? ChatLineColors.orange : ChatLineColors.border,
              width: selected ? 1.5 : 1,
            ),
          ),
          child: Row(
            children: [
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      title,
                      style: const TextStyle(
                        color: ChatLineColors.textPrimary,
                        fontSize: 13.5,
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                    const SizedBox(height: 2),
                    Text(
                      subtitle,
                      style: const TextStyle(
                        color: ChatLineColors.textMuted,
                        fontSize: 11.5,
                      ),
                    ),
                  ],
                ),
              ),
              Container(
                width: 18,
                height: 18,
                decoration: BoxDecoration(
                  shape: BoxShape.circle,
                  border: Border.all(
                    color: selected
                        ? ChatLineColors.orange
                        : ChatLineColors.textMuted,
                    width: 2,
                  ),
                ),
                child: selected
                    ? Center(
                        child: Container(
                          width: 8,
                          height: 8,
                          decoration: const BoxDecoration(
                            color: ChatLineColors.orange,
                            shape: BoxShape.circle,
                          ),
                        ),
                      )
                    : null,
              ),
            ],
          ),
        ),
      ),
    );
  }

  Uint8List? _decodeAvatar(String? raw) {
    if (raw == null || raw.isEmpty) return null;
    try {
      return base64Decode(raw);
    } catch (_) {
      return null;
    }
  }

  Widget _buildAvatar(
    String name,
    Color accent,
    bool online, {
    Uint8List? avatarBytes,
    double radius = 36,
    bool glow = false,
  }) {
    final initial = name.isNotEmpty ? name.characters.first.toUpperCase() : '?';

    final coreAvatar = Stack(
      clipBehavior: Clip.none,
      children: [
        Container(
          decoration: BoxDecoration(
            shape: BoxShape.circle,
            border: Border.all(
              color: glow ? ChatLineColors.orange : Colors.transparent,
              width: glow ? 2.6 : 0,
            ),
            boxShadow: glow
                ? [
                    BoxShadow(
                      color: ChatLineColors.orange.withValues(alpha: 0.6),
                      blurRadius: 18,
                      spreadRadius: 2,
                    ),
                  ]
                : null,
          ),
          child: CircleAvatar(
            radius: radius,
            backgroundColor: accent.withValues(alpha: 0.2),
            backgroundImage:
                avatarBytes != null ? MemoryImage(avatarBytes) : null,
            child: avatarBytes == null
                ? Text(
                    initial,
                    style: TextStyle(
                      color: accent,
                      fontSize: radius * 0.72,
                      fontWeight: FontWeight.w700,
                    ),
                  )
                : null,
          ),
        ),
        Positioned(
          right: 2,
          bottom: 2,
          child: Container(
            width: radius >= 30 ? 17 : 11,
            height: radius >= 30 ? 17 : 11,
            decoration: BoxDecoration(
              color: online ? ChatLineColors.online : ChatLineColors.textMuted,
              shape: BoxShape.circle,
              border: Border.all(
                color: ChatLineColors.surfaceCard,
                width: 3,
              ),
            ),
          ),
        ),
      ],
    );

    if (!glow) return coreAvatar;

    // Konuşma anında profil fotoğrafının etrafından dışarı doğru yayılan
    // turuncu ışık dalgası (düzeni kaydırmadan clipBehavior: Clip.none ile).
    return AnimatedBuilder(
      animation: _pulseController,
      builder: (context, child) {
        final t = _pulseController.value;
        final ringSize = (radius * 2) + 12 + (t * 26);
        final opacity = (0.7 * (1 - t * 0.7)).clamp(0.0, 1.0);

        return Stack(
          alignment: Alignment.center,
          clipBehavior: Clip.none,
          children: [
            Positioned(
              child: IgnorePointer(
                child: Container(
                  width: ringSize,
                  height: ringSize,
                  decoration: BoxDecoration(
                    shape: BoxShape.circle,
                    border: Border.all(
                      color: ChatLineColors.orange.withValues(alpha: opacity),
                      width: 2.2,
                    ),
                    boxShadow: [
                      BoxShadow(
                        color: ChatLineColors.orange
                            .withValues(alpha: opacity * 0.55),
                        blurRadius: 14 + (t * 20),
                        spreadRadius: 2 + (t * 9),
                      ),
                    ],
                  ),
                ),
              ),
            ),
            child!,
          ],
        );
      },
      child: coreAvatar,
    );
  }
}

class _TopPillButton extends StatelessWidget {
  const _TopPillButton({
    required this.icon,
    this.label,
    required this.tooltip,
    this.active = false,
    this.danger = false,
    this.onTap,
  });

  final IconData icon;
  final String? label;
  final String tooltip;
  final bool active;
  final bool danger;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final bgColor = danger
        ? ChatLineColors.danger
        : (active
            ? ChatLineColors.orange.withValues(alpha: 0.2)
            : ChatLineColors.surfaceCard.withValues(alpha: 0.85));
    final fgColor = danger
        ? Colors.white
        : (active ? ChatLineColors.orange : ChatLineColors.textPrimary);

    return Tooltip(
      message: tooltip,
      child: Material(
        color: bgColor,
        borderRadius: BorderRadius.circular(999),
        child: InkWell(
          onTap: onTap,
          borderRadius: BorderRadius.circular(999),
          child: Container(
            padding: EdgeInsets.symmetric(
              horizontal: label != null ? 11 : 8,
              vertical: 7,
            ),
            decoration: BoxDecoration(
              borderRadius: BorderRadius.circular(999),
              border: Border.all(
                color: danger
                    ? ChatLineColors.danger
                    : (active
                        ? ChatLineColors.orange.withValues(alpha: 0.55)
                        : ChatLineColors.border),
              ),
            ),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Icon(icon, size: 15, color: fgColor),
                if (label != null) ...[
                  const SizedBox(width: 5),
                  Text(
                    label!,
                    style: TextStyle(
                      color: fgColor,
                      fontSize: 12,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ],
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class _DockIconBtn extends StatelessWidget {
  const _DockIconBtn({
    required this.size,
    required this.icon,
    required this.tooltip,
    this.selected = false,
    this.glow = false,
    this.danger = false,
    required this.onTap,
  });

  final double size;
  final IconData icon;
  final String tooltip;
  final bool selected;
  final bool glow;
  final bool danger;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final bgColor = danger
        ? ChatLineColors.danger.withValues(alpha: 0.22)
        : (glow
            ? ChatLineColors.orange.withValues(alpha: 0.32)
            : (selected
                ? ChatLineColors.orange.withValues(alpha: 0.16)
                : Colors.white.withValues(alpha: 0.06)));
    final fgColor = danger
        ? const Color(0xFFFF8E91)
        : (selected ? ChatLineColors.orange : ChatLineColors.textPrimary);

    return Tooltip(
      message: tooltip,
      child: Material(
        color: bgColor,
        shape: const CircleBorder(),
        child: InkWell(
          onTap: onTap,
          customBorder: const CircleBorder(),
          child: AnimatedContainer(
            duration: const Duration(milliseconds: 160),
            width: size,
            height: size,
            decoration: BoxDecoration(
              shape: BoxShape.circle,
              border: Border.all(
                color: danger
                    ? ChatLineColors.danger.withValues(alpha: 0.45)
                    : (glow
                        ? ChatLineColors.orange
                        : (selected
                            ? ChatLineColors.orange.withValues(alpha: 0.45)
                            : Colors.transparent)),
                width: glow ? 2.2 : 1,
              ),
              boxShadow: glow
                  ? [
                      BoxShadow(
                        color: ChatLineColors.orange.withValues(alpha: 0.55),
                        blurRadius: 14,
                        spreadRadius: 1,
                      ),
                    ]
                  : null,
            ),
            child: Icon(icon, size: size * 0.46, color: fgColor),
          ),
        ),
      ),
    );
  }
}

class _StatsPill extends StatelessWidget {
  const _StatsPill({required this.stats});

  final ConnectionStats stats;

  @override
  Widget build(BuildContext context) {
    final pingText = stats.pingMs != null ? '${stats.pingMs} ms' : '-- ms';
    final up = stats.uploadKBps.toStringAsFixed(0);
    final down = stats.downloadKBps.toStringAsFixed(0);

    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
      decoration: BoxDecoration(
        color: ChatLineColors.bgDarkest.withValues(alpha: 0.78),
        borderRadius: BorderRadius.circular(999),
        border: Border.all(color: ChatLineColors.border),
      ),
      child: Text(
        '↑ $up KB/s · ↓ $down KB/s · $pingText',
        style: const TextStyle(
          color: ChatLineColors.textMuted,
          fontSize: 11,
          fontWeight: FontWeight.w600,
          fontFeatures: [FontFeature.tabularFigures()],
        ),
      ),
    );
  }
}
