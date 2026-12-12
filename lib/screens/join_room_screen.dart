import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:material_ui/material_ui.dart';

import '../main.dart';
import '../services/firebase_rtdb_service.dart';
import '../services/presence_utils.dart';
import '../services/profile_service.dart';
import '../services/update_service.dart';
import '../widgets/update_dialog.dart';
import 'room_screen.dart';

class _ServerMember {
  const _ServerMember({
    required this.name,
    this.avatarBase64,
  });

  final String name;
  final String? avatarBase64;

  Uint8List? get avatarBytes {
    final raw = avatarBase64;
    if (raw == null || raw.isEmpty) return null;
    try {
      return base64Decode(raw);
    } catch (_) {
      return null;
    }
  }
}

class JoinRoomScreen extends StatefulWidget {
  const JoinRoomScreen({super.key});

  @override
  State<JoinRoomScreen> createState() => _JoinRoomScreenState();
}

class _JoinRoomScreenState extends State<JoinRoomScreen> {
  static const String _serverId = 'cizginin_dunyasi';
  static const String _serverName = 'Çizginin Dünyası';
  static const int _maxParticipants = 5;

  final _nameController = TextEditingController();
  final _rtdb = FirebaseRtdbService();
  final _updateService = UpdateService();

  StreamSubscription<FirebaseSseEvent>? _membersSub;
  StreamSubscription<FirebaseSseEvent>? _versionSub;
  Timer? _staleCheckTimer;

  bool _loadingProfile = true;
  UserProfile? _profile;
  bool _isBusy = false;
  bool _isCheckingUpdate = false;
  String? _errorMessage;
  String? _currentVersion;
  UpdateInfo? _availableUpdate;
  String? _pendingAvatarBase64;

  final Map<String, _ServerMember> _members = {};

  @override
  void initState() {
    super.initState();
    unawaited(_loadProfile());
    unawaited(_initUpdateChecker());
  }

  @override
  void dispose() {
    _staleCheckTimer?.cancel();
    unawaited(_membersSub?.cancel());
    unawaited(_versionSub?.cancel());
    _nameController.dispose();
    _updateService.dispose();
    _rtdb.dispose();
    super.dispose();
  }

  Future<void> _loadProfile() async {
    final saved = await ProfileService.load();
    if (!mounted) return;

    if (saved != null) {
      _profile = saved;
      _nameController.text = saved.name;
      _pendingAvatarBase64 = saved.avatarBase64;
      _startListeningServer();
    }

    setState(() => _loadingProfile = false);
  }

  Future<void> _pickAvatar() async {
    try {
      final encoded = await ProfileService.pickAndSaveAvatar();
      if (encoded == null || !mounted) return;

      setState(() {
        _pendingAvatarBase64 = encoded;
        if (_profile != null) {
          _profile = UserProfile(
            userId: _profile!.userId,
            name: _profile!.name,
            avatarBase64: encoded,
          );
        }
      });
    } catch (e) {
      if (!mounted) return;
      setState(() => _errorMessage = 'Fotoğraf seçilemedi: $e');
    }
  }

  Future<void> _saveUserName() async {
    final name = _nameController.text.trim();
    if (name.isEmpty) {
      setState(() => _errorMessage = 'Lütfen bir kullanıcı adı girin.');
      return;
    }

    final saved = await ProfileService.saveName(
      name: name,
      existingUserId: _profile?.userId,
      existingAvatarBase64: _pendingAvatarBase64,
    );

    if (!mounted) return;
    setState(() {
      _profile = saved;
      _errorMessage = null;
    });

    _startListeningServer();
  }

  Future<void> _switchAccount() async {
    _staleCheckTimer?.cancel();
    _staleCheckTimer = null;
    await _membersSub?.cancel();
    _membersSub = null;
    setState(() {
      _nameController.text = _profile?.name ?? '';
      _pendingAvatarBase64 = _profile?.avatarBase64;
      _profile = null;
      _errorMessage = null;
    });
  }

  void _startListeningServer() {
    if (_membersSub != null) return;

    unawaited(_refreshLobbyMembersAndPrune());
    _staleCheckTimer?.cancel();
    _staleCheckTimer = Timer.periodic(
      const Duration(seconds: 15),
      (_) => unawaited(_refreshLobbyMembersAndPrune()),
    );

    _membersSub = _rtdb.listen('rooms/$_serverId/participants').listen(
      (event) {
        if (!mounted) return;
        final now = DateTime.now().millisecondsSinceEpoch;

        if (event.path == '/') {
          _members.clear();
          if (event.data is Map) {
            (event.data as Map).forEach((key, value) {
              if (value is Map && !PresenceUtils.isStale(value, nowMs: now)) {
                _members[key.toString()] = _ServerMember(
                  name: (value['name'] as String?) ?? 'Misafir',
                  avatarBase64: value['avatarBase64'] as String?,
                );
              }
            });
          }
          setState(() {});
          return;
        }

        final segments =
            event.path.split('/').where((s) => s.isNotEmpty).toList();
        if (segments.isEmpty) return;
        final peerId = segments.first;

        if (segments.length == 1) {
          if (event.data == null) {
            _members.remove(peerId);
          } else if (event.data is Map) {
            final value = event.data as Map;
            if (PresenceUtils.isStale(value, nowMs: now)) {
              _members.remove(peerId);
            } else {
              _members[peerId] = _ServerMember(
                name: (value['name'] as String?) ?? 'Misafir',
                avatarBase64: value['avatarBase64'] as String?,
              );
            }
          }
          setState(() {});
        } else {
          // Alt alan güncellendiğinde (lastSeen, avatarBase64, name) tazele.
          unawaited(_refreshLobbyMembersAndPrune());
        }
      },
      onError: (_) {},
    );
  }

  Future<void> _refreshLobbyMembersAndPrune() async {
    try {
      final raw = await _rtdb.get('rooms/$_serverId/participants');
      if (!mounted) return;

      final next = <String, _ServerMember>{};
      if (raw is Map) {
        final now = DateTime.now().millisecondsSinceEpoch;
        raw.forEach((key, value) {
          if (value is Map && !PresenceUtils.isStale(value, nowMs: now)) {
            next[key.toString()] = _ServerMember(
              name: (value['name'] as String?) ?? 'Misafir',
              avatarBase64: value['avatarBase64'] as String?,
            );
          }
        });

        unawaited(
          PresenceUtils.pruneStale(
            rtdb: _rtdb,
            roomCode: _serverId,
            rawParticipants: raw,
            ignorePeerId: _profile?.userId,
          ),
        );
      }

      if (!mounted) return;
      setState(() {
        _members
          ..clear()
          ..addAll(next);
      });
    } catch (_) {}
  }

  Future<void> _initUpdateChecker() async {
    try {
      final version = await _updateService.getCurrentVersion();
      if (mounted) setState(() => _currentVersion = version);
    } catch (_) {}

    await _checkForUpdates(manual: false);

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
        ScaffoldMessenger.of(context)
          ..hideCurrentSnackBar()
          ..showSnackBar(
            const SnackBar(
              duration: Duration(seconds: 2),
              content: Text('Uygulama güncel!'),
            ),
          );
      }
    } catch (e) {
      if (!mounted) return;
      setState(() => _isCheckingUpdate = false);
      if (manual) {
        ScaffoldMessenger.of(context)
          ..hideCurrentSnackBar()
          ..showSnackBar(
            SnackBar(
              duration: const Duration(seconds: 3),
              content: Text('Güncelleme kontrol edilemedi: $e'),
            ),
          );
      }
    }
  }

  Future<void> _joinServer() async {
    final profile = _profile;
    if (profile == null || _isBusy) return;

    setState(() {
      _isBusy = true;
      _errorMessage = null;
    });

    try {
      final rawParticipants = await _rtdb.get('rooms/$_serverId/participants');
      final now = DateTime.now().millisecondsSinceEpoch;
      var activeCount = 0;

      if (rawParticipants is Map) {
        await PresenceUtils.pruneStale(
          rtdb: _rtdb,
          roomCode: _serverId,
          rawParticipants: rawParticipants,
          ignorePeerId: profile.userId,
        );
        rawParticipants.forEach((key, value) {
          if (key.toString() != profile.userId &&
              value is Map &&
              !PresenceUtils.isStale(value, nowMs: now)) {
            activeCount++;
          }
        });
      }

      if (activeCount >= _maxParticipants) {
        if (!mounted) return;
        setState(() {
          _errorMessage = 'Bu sunucu şu an dolu (Maksimum 5 kişi)';
          _isBusy = false;
        });
        return;
      }

      // Her cihaz kalıcı profile.userId anahtarını kullanır (kendi kaydının üstüne yazar).
      final peerId = profile.userId;
      await _rtdb.set('rooms/$_serverId/participants/$peerId', {
        'name': profile.name,
        'avatarBase64': profile.avatarBase64,
        'joinedAt': now,
        'lastSeen': now,
        'online': true,
        'micEnabled': true,
      });

      if (!mounted) return;
      setState(() => _isBusy = false);

      await Navigator.of(context).push(
        MaterialPageRoute<void>(
          builder: (_) => RoomScreen(
            roomCode: _serverId,
            roomTitle: _serverName,
            peerId: peerId,
            userName: profile.name,
            avatarBase64: profile.avatarBase64,
          ),
        ),
      );

      // Geri dönüldüğünde profil değişmiş olabilir, yenile.
      final refreshed = await ProfileService.load();
      if (mounted && refreshed != null) {
        setState(() {
          _profile = refreshed;
          _pendingAvatarBase64 = refreshed.avatarBase64;
        });
      }
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _errorMessage = 'Sunucuya bağlanırken hata oluştu: $e';
        _isBusy = false;
      });
    }
  }

  Uint8List? _decodeBytes(String? raw) {
    if (raw == null || raw.isEmpty) return null;
    try {
      return base64Decode(raw);
    } catch (_) {
      return null;
    }
  }

  @override
  Widget build(BuildContext context) {
    if (_loadingProfile) {
      return const Scaffold(
        backgroundColor: ChatLineColors.bgDarkest,
        body: Center(
          child: CircularProgressIndicator(color: ChatLineColors.orange),
        ),
      );
    }

    return Scaffold(
      backgroundColor: ChatLineColors.bgDarkest,
      body: SafeArea(
        child: Center(
          child: SingleChildScrollView(
            padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 24),
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 460),
              child: Container(
                padding: const EdgeInsets.all(26),
                decoration: BoxDecoration(
                  color: ChatLineColors.surfaceCard,
                  borderRadius: BorderRadius.circular(20),
                  border: Border.all(color: ChatLineColors.border),
                  boxShadow: [
                    BoxShadow(
                      color: Colors.black.withValues(alpha: 0.4),
                      blurRadius: 28,
                      offset: const Offset(0, 12),
                    ),
                  ],
                ),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    _buildLogoHeader(),
                    const SizedBox(height: 10),
                    const Text(
                      'Birlikte güzel vakit geçirmek için özel alan.',
                      textAlign: TextAlign.center,
                      style: TextStyle(
                        fontSize: 13.5,
                        color: ChatLineColors.textMuted,
                        height: 1.4,
                      ),
                    ),
                    const SizedBox(height: 22),
                    if (_profile == null)
                      _buildOnboardingForm()
                    else
                      _buildServerLobby(),
                    if (_errorMessage != null) ...[
                      const SizedBox(height: 14),
                      _buildErrorBanner(_errorMessage!),
                    ],
                    if (_availableUpdate != null) ...[
                      const SizedBox(height: 14),
                      UpdateAvailableBanner(
                        info: _availableUpdate!,
                        onTap: () => unawaited(
                          showUpdateDialog(
                            context,
                            info: _availableUpdate!,
                            updateService: _updateService,
                          ),
                        ),
                      ),
                    ],
                    const SizedBox(height: 14),
                    TextButton.icon(
                      onPressed: _isCheckingUpdate
                          ? null
                          : () => unawaited(_checkForUpdates(manual: true)),
                      style: TextButton.styleFrom(
                        foregroundColor: _availableUpdate != null
                            ? ChatLineColors.orange
                            : ChatLineColors.textMuted,
                      ),
                      icon: _isCheckingUpdate
                          ? const SizedBox(
                              width: 14,
                              height: 14,
                              child: CircularProgressIndicator(
                                strokeWidth: 2,
                                color: ChatLineColors.textMuted,
                              ),
                            )
                          : Icon(
                              _availableUpdate != null
                                  ? Icons.system_update_rounded
                                  : Icons.refresh_rounded,
                              size: 17,
                            ),
                      label: Text(
                        _currentVersion != null
                            ? 'Güncellemeleri kontrol et (v$_currentVersion)'
                            : 'Güncellemeleri kontrol et',
                        style: const TextStyle(fontSize: 12.5),
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildLogoHeader() {
    return Row(
      mainAxisAlignment: MainAxisAlignment.center,
      children: [
        Image.asset(
          'assets/images/chatline_logo.png',
          width: 68,
          height: 68,
          fit: BoxFit.contain,
        ),
        const SizedBox(width: 12),
        const Text(
          'chatline',
          style: TextStyle(
            fontSize: 28,
            fontWeight: FontWeight.w700,
            color: ChatLineColors.textPrimary,
            letterSpacing: -0.5,
          ),
        ),
      ],
    );
  }

  Widget _buildAvatarCircle({
    required String fallbackName,
    required Uint8List? bytes,
    required double radius,
    VoidCallback? onTap,
    bool showEditBadge = false,
  }) {
    final initial = fallbackName.trim().isNotEmpty
        ? fallbackName.trim().characters.first.toUpperCase()
        : '?';

    final avatar = Stack(
      clipBehavior: Clip.none,
      children: [
        CircleAvatar(
          radius: radius,
          backgroundColor: ChatLineColors.orange.withValues(alpha: 0.2),
          backgroundImage: bytes != null ? MemoryImage(bytes) : null,
          child: bytes == null
              ? Text(
                  initial,
                  style: TextStyle(
                    color: ChatLineColors.orange,
                    fontSize: radius * 0.78,
                    fontWeight: FontWeight.w700,
                  ),
                )
              : null,
        ),
        if (showEditBadge)
          Positioned(
            right: -2,
            bottom: -2,
            child: Container(
              padding: const EdgeInsets.all(5),
              decoration: BoxDecoration(
                color: ChatLineColors.orange,
                shape: BoxShape.circle,
                border: Border.all(
                  color: ChatLineColors.surfaceCard,
                  width: 2,
                ),
              ),
              child: const Icon(
                Icons.camera_alt_rounded,
                size: 13,
                color: ChatLineColors.onOrange,
              ),
            ),
          ),
      ],
    );

    if (onTap == null) return avatar;
    return GestureDetector(onTap: onTap, child: avatar);
  }

  Widget _buildOnboardingForm() {
    final previewBytes = _decodeBytes(_pendingAvatarBase64);

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Center(
          child: _buildAvatarCircle(
            fallbackName: _nameController.text,
            bytes: previewBytes,
            radius: 38,
            showEditBadge: true,
            onTap: () => unawaited(_pickAvatar()),
          ),
        ),
        const SizedBox(height: 8),
        const Text(
          'Profil fotoğrafı eklemek için dokunun',
          textAlign: TextAlign.center,
          style: TextStyle(fontSize: 11.5, color: ChatLineColors.textMuted),
        ),
        const SizedBox(height: 18),
        const Text(
          'KULLANICI ADI',
          style: TextStyle(
            fontSize: 11.5,
            fontWeight: FontWeight.w700,
            color: ChatLineColors.textMuted,
            letterSpacing: 0.8,
          ),
        ),
        const SizedBox(height: 8),
        TextField(
          controller: _nameController,
          maxLength: 24,
          textInputAction: TextInputAction.done,
          onChanged: (_) => setState(() {}),
          onSubmitted: (_) => unawaited(_saveUserName()),
          style: const TextStyle(
            color: ChatLineColors.textPrimary,
            fontSize: 15,
          ),
          decoration: const InputDecoration(
            hintText: 'Örn. Misafir',
            prefixIcon: Icon(
              Icons.person_outline_rounded,
              color: ChatLineColors.textMuted,
            ),
            counterText: '',
          ),
        ),
        const SizedBox(height: 8),
        const Text(
          'Bu ad ve fotoğraf cihazınızda kaydedilir; sonraki açılışlarda doğrudan giriş yapılır.',
          style: TextStyle(
            fontSize: 12,
            color: ChatLineColors.textMuted,
          ),
        ),
        const SizedBox(height: 20),
        SizedBox(
          height: 48,
          child: ElevatedButton(
            onPressed: () => unawaited(_saveUserName()),
            style: ElevatedButton.styleFrom(
              backgroundColor: ChatLineColors.orange,
              foregroundColor: ChatLineColors.onOrange,
              elevation: 0,
              shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(12),
              ),
            ),
            child: const Text(
              'Devam Et',
              style: TextStyle(fontSize: 15.5, fontWeight: FontWeight.w700),
            ),
          ),
        ),
      ],
    );
  }

  Widget _buildServerLobby() {
    final profile = _profile!;
    final membersList = _members.values.toList();
    final isFull = membersList.length >= _maxParticipants;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        // Kayıtlı kullanıcı kartı (profil fotoğrafına tıklayınca değiştirilebilir)
        Container(
          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
          decoration: BoxDecoration(
            color: ChatLineColors.bgSecondary,
            borderRadius: BorderRadius.circular(14),
            border: Border.all(color: ChatLineColors.border),
          ),
          child: Row(
            children: [
              _buildAvatarCircle(
                fallbackName: profile.name,
                bytes: profile.avatarBytes,
                radius: 22,
                showEditBadge: true,
                onTap: () => unawaited(_pickAvatar()),
              ),
              const SizedBox(width: 12),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      profile.name,
                      style: const TextStyle(
                        color: ChatLineColors.textPrimary,
                        fontSize: 14.5,
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                    const Text(
                      'Giriş yapıldı',
                      style: TextStyle(
                        color: ChatLineColors.online,
                        fontSize: 11.5,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ],
                ),
              ),
              TextButton(
                onPressed: _isBusy ? null : () => unawaited(_switchAccount()),
                child: const Text(
                  'Düzenle',
                  style: TextStyle(
                    color: ChatLineColors.textMuted,
                    fontSize: 12,
                  ),
                ),
              ),
            ],
          ),
        ),
        const SizedBox(height: 18),

        // Hazır Discord tarzı Sunucu Kartı
        const Text(
          'SUNUCULAR',
          style: TextStyle(
            fontSize: 11,
            fontWeight: FontWeight.w700,
            color: ChatLineColors.textMuted,
            letterSpacing: 0.8,
          ),
        ),
        const SizedBox(height: 8),
        Container(
          padding: const EdgeInsets.all(16),
          decoration: BoxDecoration(
            color: ChatLineColors.bgDarkest,
            borderRadius: BorderRadius.circular(16),
            border: Border.all(
              color: ChatLineColors.orange.withValues(alpha: 0.45),
              width: 1.4,
            ),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Row(
                children: [
                  Container(
                    width: 48,
                    height: 48,
                    decoration: BoxDecoration(
                      color: ChatLineColors.orange.withValues(alpha: 0.16),
                      borderRadius: BorderRadius.circular(14),
                      border: Border.all(
                        color: ChatLineColors.orange.withValues(alpha: 0.5),
                      ),
                    ),
                    child: ClipRRect(
                      borderRadius: BorderRadius.circular(13),
                      child: Image.asset(
                        'assets/images/chatline_logo.png',
                        fit: BoxFit.contain,
                      ),
                    ),
                  ),
                  const SizedBox(width: 12),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        const Text(
                          _serverName,
                          style: TextStyle(
                            color: ChatLineColors.textPrimary,
                            fontSize: 16.5,
                            fontWeight: FontWeight.w700,
                          ),
                        ),
                        const SizedBox(height: 2),
                        Row(
                          children: [
                            Container(
                              width: 7,
                              height: 7,
                              decoration: BoxDecoration(
                                color: membersList.isNotEmpty
                                    ? ChatLineColors.online
                                    : ChatLineColors.textMuted,
                                shape: BoxShape.circle,
                              ),
                            ),
                            const SizedBox(width: 6),
                            Text(
                              '${membersList.length}/$_maxParticipants çevrimiçi',
                              style: const TextStyle(
                                color: ChatLineColors.textMuted,
                                fontSize: 12,
                                fontWeight: FontWeight.w600,
                              ),
                            ),
                          ],
                        ),
                      ],
                    ),
                  ),
                ],
              ),
              if (membersList.isNotEmpty) ...[
                const SizedBox(height: 12),
                Wrap(
                  spacing: 8,
                  runSpacing: 6,
                  children: [
                    for (final member in membersList)
                      Container(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 8,
                          vertical: 4,
                        ),
                        decoration: BoxDecoration(
                          color: ChatLineColors.surfaceCard,
                          borderRadius: BorderRadius.circular(999),
                          border: Border.all(color: ChatLineColors.border),
                        ),
                        child: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            _buildAvatarCircle(
                              fallbackName: member.name,
                              bytes: member.avatarBytes,
                              radius: 10,
                            ),
                            const SizedBox(width: 6),
                            Text(
                              member.name,
                              style: const TextStyle(
                                color: ChatLineColors.textPrimary,
                                fontSize: 11.5,
                                fontWeight: FontWeight.w600,
                              ),
                            ),
                          ],
                        ),
                      ),
                  ],
                ),
              ],
              const SizedBox(height: 14),
              SizedBox(
                height: 46,
                child: ElevatedButton.icon(
                  onPressed:
                      (_isBusy || isFull) ? null : () => unawaited(_joinServer()),
                  style: ElevatedButton.styleFrom(
                    backgroundColor: ChatLineColors.orange,
                    foregroundColor: ChatLineColors.onOrange,
                    disabledBackgroundColor:
                        ChatLineColors.orange.withValues(alpha: 0.45),
                    elevation: 0,
                    shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(12),
                    ),
                  ),
                  icon: _isBusy
                      ? const SizedBox(
                          width: 18,
                          height: 18,
                          child: CircularProgressIndicator(
                            strokeWidth: 2.2,
                            color: ChatLineColors.onOrange,
                          ),
                        )
                      : const Icon(Icons.login_rounded, size: 19),
                  label: Text(
                    isFull ? 'Sunucu Dolu' : 'Sunucuya Katıl',
                    style: const TextStyle(
                      fontSize: 15,
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                ),
              ),
            ],
          ),
        ),
      ],
    );
  }

  Widget _buildErrorBanner(String message) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
      decoration: BoxDecoration(
        color: ChatLineColors.danger.withValues(alpha: 0.14),
        borderRadius: BorderRadius.circular(10),
        border: Border.all(
          color: ChatLineColors.danger.withValues(alpha: 0.5),
        ),
      ),
      child: Row(
        children: [
          const Icon(
            Icons.error_outline_rounded,
            color: ChatLineColors.danger,
            size: 19,
          ),
          const SizedBox(width: 10),
          Expanded(
            child: Text(
              message,
              style: const TextStyle(
                color: ChatLineColors.textPrimary,
                fontSize: 12.5,
              ),
            ),
          ),
        ],
      ),
    );
  }
}
