import 'dart:async';
import 'dart:io' show Platform;

import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';
import 'package:media_kit/media_kit.dart' hide PlayerState;
import 'package:media_kit_video/media_kit_video.dart';
import 'package:youtube_player_iframe/youtube_player_iframe.dart';

import '../main.dart';
import '../services/watch_party_service.dart';

/// Birlikte İzle (Watch Party) paneli.
///
/// - Doğrudan video linkleri (`.mp4`, `.m3u8`, `.webm`): `media_kit` ile
///   hem Windows hem Android'de oynatılır ve oynat/durdur/sar eşitlenir.
/// - YouTube linkleri: Android'de `youtube_player_iframe` ile gömülü oynatılır;
///   Windows'ta video linki kopyalama/bilgi kartı gösterilir.
class WatchPartyPanel extends StatefulWidget {
  const WatchPartyPanel({
    super.key,
    required this.service,
    required this.onClose,
    this.initialState,
  });

  final WatchPartyService service;
  final VoidCallback onClose;
  final WatchPartyState? initialState;

  @override
  State<WatchPartyPanel> createState() => WatchPartyPanelState();
}

class WatchPartyPanelState extends State<WatchPartyPanel> {
  final _urlController = TextEditingController();

  // media_kit (doğrudan video linkleri)
  Player? _player;
  VideoController? _videoController;
  StreamSubscription<bool>? _playingSub;
  StreamSubscription<Duration>? _positionSub;
  StreamSubscription<Duration>? _durationSub;

  // youtube_player_iframe (Android)
  YoutubePlayerController? _ytController;
  StreamSubscription<YoutubePlayerValue>? _ytSub;

  bool _isApplyingRemote = false;
  bool _isPlaying = false;
  Duration _position = Duration.zero;
  Duration _duration = Duration.zero;
  String _activeUrl = '';
  WatchPartyVideoType _activeType = WatchPartyVideoType.direct;
  int _lastSeekSentMs = 0;

  @override
  void initState() {
    super.initState();
    final initial = widget.initialState;
    if (initial != null && initial.active && initial.url.isNotEmpty) {
      _urlController.text = initial.url;
      unawaited(applyRemoteState(initial));
    }
  }

  @override
  void dispose() {
    _urlController.dispose();
    unawaited(_disposePlayers());
    super.dispose();
  }

  Future<void> _disposePlayers() async {
    await _playingSub?.cancel();
    _playingSub = null;
    await _positionSub?.cancel();
    _positionSub = null;
    await _durationSub?.cancel();
    _durationSub = null;
    await _ytSub?.cancel();
    _ytSub = null;

    final player = _player;
    _player = null;
    _videoController = null;
    if (player != null) {
      await player.dispose();
    }

    final yt = _ytController;
    _ytController = null;
    if (yt != null) {
      await yt.close();
    }
  }

  /// Firebase'den gelen uzak durumu oynatıcıya yansıtır.
  Future<void> applyRemoteState(WatchPartyState state) async {
    if (!mounted) return;
    if (!state.active || state.url.isEmpty) {
      await _disposePlayers();
      if (!mounted) return;
      setState(() {
        _activeUrl = '';
        _isPlaying = false;
        _position = Duration.zero;
        _duration = Duration.zero;
      });
      return;
    }

    _isApplyingRemote = true;
    try {
      final urlChanged = state.url != _activeUrl;
      if (urlChanged) {
        _urlController.text = state.url;
        await _loadMedia(state.url, state.videoType);
      }

      if (state.videoType == WatchPartyVideoType.direct && _player != null) {
        final target = Duration(milliseconds: state.positionMs);
        if ((_position - target).inMilliseconds.abs() > 2500) {
          await _player!.seek(target);
        }
        if (state.isPlaying) {
          await _player!.play();
        } else {
          await _player!.pause();
        }
      } else if (state.videoType == WatchPartyVideoType.youtube &&
          _ytController != null) {
        final targetSec = state.positionMs / 1000.0;
        final currentSec = await _ytController!.currentTime;
        if ((currentSec - targetSec).abs() > 2.5) {
          await _ytController!.seekTo(seconds: targetSec, allowSeekAhead: true);
        }
        if (state.isPlaying) {
          await _ytController!.playVideo();
        } else {
          await _ytController!.pauseVideo();
        }
      }
    } finally {
      Future<void>.delayed(const Duration(milliseconds: 500), () {
        _isApplyingRemote = false;
      });
    }
  }

  Future<void> _loadMedia(String url, WatchPartyVideoType type) async {
    await _disposePlayers();
    if (!mounted) return;

    setState(() {
      _activeUrl = url;
      _activeType = type;
      _position = Duration.zero;
      _duration = Duration.zero;
      _isPlaying = true;
    });

    if (type == WatchPartyVideoType.youtube) {
      if (Platform.isAndroid) {
        final videoId = WatchPartyState.parseYouTubeId(url);
        if (videoId == null) return;

        final yt = YoutubePlayerController.fromVideoId(
          videoId: videoId,
          autoPlay: true,
          params: const YoutubePlayerParams(
            showFullscreenButton: true,
            enableCaption: false,
          ),
        );
        _ytController = yt;
        _ytSub = yt.listen((value) {
          if (_isApplyingRemote || !mounted) return;
          final nowPlaying = value.playerState == PlayerState.playing;
          final nowPaused = value.playerState == PlayerState.paused;
          if ((nowPlaying && !_isPlaying) || (nowPaused && _isPlaying)) {
            _isPlaying = nowPlaying;
            unawaited(() async {
              final sec = await yt.currentTime;
              await widget.service.syncPlayPause(
                isPlaying: nowPlaying,
                positionMs: (sec * 1000).round(),
              );
            }());
          }
        });
        if (mounted) setState(() {});
      }
      return;
    }

    // Doğrudan video linki (media_kit — Windows + Android)
    final player = Player();
    final controller = VideoController(player);
    _player = player;
    _videoController = controller;

    _playingSub = player.stream.playing.listen((playing) {
      if (!mounted) return;
      setState(() => _isPlaying = playing);
      if (!_isApplyingRemote) {
        unawaited(
          widget.service.syncPlayPause(
            isPlaying: playing,
            positionMs: _position.inMilliseconds,
          ),
        );
      }
    });

    _positionSub = player.stream.position.listen((pos) {
      if (!mounted) return;
      setState(() => _position = pos);
    });

    _durationSub = player.stream.duration.listen((dur) {
      if (!mounted) return;
      setState(() => _duration = dur);
    });

    await player.open(Media(url), play: true);
    if (mounted) setState(() {});
  }

  Future<void> _onOpenPressed() async {
    final url = _urlController.text.trim();
    if (url.isEmpty) return;

    final type = WatchPartyState.parseYouTubeId(url) != null
        ? WatchPartyVideoType.youtube
        : WatchPartyVideoType.direct;

    await widget.service.openUrl(url);
    await _loadMedia(url, type);
  }

  Future<void> _togglePlayPause() async {
    if (_activeType == WatchPartyVideoType.direct && _player != null) {
      await _player!.playOrPause();
      return;
    }

    if (_activeType == WatchPartyVideoType.youtube && _ytController != null) {
      final sec = await _ytController!.currentTime;
      if (_isPlaying) {
        await _ytController!.pauseVideo();
        await widget.service.syncPlayPause(
          isPlaying: false,
          positionMs: (sec * 1000).round(),
        );
      } else {
        await _ytController!.playVideo();
        await widget.service.syncPlayPause(
          isPlaying: true,
          positionMs: (sec * 1000).round(),
        );
      }
    }
  }

  Future<void> _seekToMs(int ms) async {
    final target = Duration(milliseconds: ms);
    setState(() => _position = target);

    if (_activeType == WatchPartyVideoType.direct && _player != null) {
      await _player!.seek(target);
    }

    final now = DateTime.now().millisecondsSinceEpoch;
    if (now - _lastSeekSentMs > 250) {
      _lastSeekSentMs = now;
      await widget.service.syncSeek(ms);
    }
  }

  String _formatDuration(Duration d) {
    final totalSec = d.inSeconds.clamp(0, 359999);
    final h = totalSec ~/ 3600;
    final m = (totalSec % 3600) ~/ 60;
    final s = totalSec % 60;
    final mm = m.toString().padLeft(2, '0');
    final ss = s.toString().padLeft(2, '0');
    return h > 0 ? '$h:$mm:$ss' : '$mm:$ss';
  }

  @override
  Widget build(BuildContext context) {
    return Container(
      decoration: BoxDecoration(
        color: ChatLineColors.surfaceCard,
        borderRadius: BorderRadius.circular(16),
        border: Border.all(
          color: ChatLineColors.blurple.withValues(alpha: 0.6),
          width: 1.4,
        ),
      ),
      clipBehavior: Clip.antiAlias,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          _buildHeaderBar(),
          Expanded(child: _buildPlayerBody()),
          if (_activeUrl.isNotEmpty && _activeType == WatchPartyVideoType.direct)
            _buildDirectControls(),
        ],
      ),
    );
  }

  Widget _buildHeaderBar() {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
      color: ChatLineColors.bgSecondary,
      child: Row(
        children: [
          const Icon(
            Icons.live_tv_rounded,
            color: ChatLineColors.blurple,
            size: 20,
          ),
          const SizedBox(width: 8),
          Expanded(
            child: TextField(
              controller: _urlController,
              style: const TextStyle(
                color: ChatLineColors.textPrimary,
                fontSize: 13,
              ),
              decoration: const InputDecoration(
                isDense: true,
                contentPadding: EdgeInsets.symmetric(
                  horizontal: 12,
                  vertical: 9,
                ),
                hintText: 'YouTube veya video linki (.mp4 / .m3u8) yapıştırın...',
              ),
              onSubmitted: (_) => unawaited(_onOpenPressed()),
            ),
          ),
          const SizedBox(width: 8),
          ElevatedButton(
            onPressed: () => unawaited(_onOpenPressed()),
            style: ElevatedButton.styleFrom(
              backgroundColor: ChatLineColors.orange,
              foregroundColor: ChatLineColors.onOrange,
              elevation: 0,
              padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
              shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(10),
              ),
            ),
            child: const Text(
              'Aç',
              style: TextStyle(fontSize: 13, fontWeight: FontWeight.w600),
            ),
          ),
          const SizedBox(width: 6),
          IconButton(
            tooltip: 'Birlikte İzle\'yi Kapat',
            onPressed: widget.onClose,
            icon: const Icon(
              Icons.close_rounded,
              color: ChatLineColors.textMuted,
              size: 20,
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildPlayerBody() {
    if (_activeUrl.isEmpty) {
      return const Center(
        child: Padding(
          padding: EdgeInsets.all(24),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(
                Icons.ondemand_video_rounded,
                size: 48,
                color: ChatLineColors.textMuted,
              ),
              SizedBox(height: 12),
              Text(
                'Birlikte izlemek için yukarıya video linki yapıştırın',
                textAlign: TextAlign.center,
                style: TextStyle(
                  color: ChatLineColors.textMuted,
                  fontSize: 14,
                  fontWeight: FontWeight.w600,
                ),
              ),
              SizedBox(height: 4),
              Text(
                'Oynat, durdur ve sarma işlemleri iki cihazda anında eşitlenir.',
                textAlign: TextAlign.center,
                style: TextStyle(
                  color: ChatLineColors.textMuted,
                  fontSize: 12,
                ),
              ),
            ],
          ),
        ),
      );
    }

    if (_activeType == WatchPartyVideoType.youtube) {
      if (Platform.isAndroid && _ytController != null) {
        return YoutubePlayer(controller: _ytController!);
      }

      return Center(
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              const Icon(
                Icons.play_circle_fill_rounded,
                size: 52,
                color: ChatLineColors.danger,
              ),
              const SizedBox(height: 12),
              const Text(
                'YouTube gömülü oynatıcı Android\'de doğrudan çalışır.\nWindows\'ta doğrudan .mp4 / .m3u8 linkleri oynatılabilir.',
                textAlign: TextAlign.center,
                style: TextStyle(
                  color: ChatLineColors.textPrimary,
                  fontSize: 13.5,
                  height: 1.4,
                ),
              ),
              const SizedBox(height: 12),
              OutlinedButton.icon(
                onPressed: () {
                  unawaited(Clipboard.setData(ClipboardData(text: _activeUrl)));
                  ScaffoldMessenger.of(context)
                    ..hideCurrentSnackBar()
                    ..showSnackBar(
                      const SnackBar(
                        duration: Duration(seconds: 2),
                        content: Text('Video linki panoya kopyalandı.'),
                      ),
                    );
                },
                icon: const Icon(Icons.copy_rounded, size: 16),
                label: const Text('Linki Kopyala'),
              ),
            ],
          ),
        ),
      );
    }

    final controller = _videoController;
    if (controller == null) {
      return const Center(child: CircularProgressIndicator());
    }

    return Container(
      color: Colors.black,
      child: Video(
        controller: controller,
        controls: NoVideoControls,
      ),
    );
  }

  Widget _buildDirectControls() {
    final maxMs = _duration.inMilliseconds > 0
        ? _duration.inMilliseconds.toDouble()
        : 1.0;
    final valueMs = _position.inMilliseconds.clamp(0, maxMs.round()).toDouble();

    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
      color: ChatLineColors.bgSecondary,
      child: Row(
        children: [
          IconButton(
            onPressed: () => unawaited(_togglePlayPause()),
            icon: Icon(
              _isPlaying ? Icons.pause_rounded : Icons.play_arrow_rounded,
              color: ChatLineColors.textPrimary,
            ),
          ),
          Text(
            _formatDuration(_position),
            style: const TextStyle(
              color: ChatLineColors.textMuted,
              fontSize: 11.5,
            ),
          ),
          Expanded(
            child: Slider(
              min: 0,
              max: maxMs,
              value: valueMs,
              activeColor: ChatLineColors.blurple,
              inactiveColor: ChatLineColors.border,
              onChanged: (v) {
                setState(() => _position = Duration(milliseconds: v.round()));
              },
              onChangeEnd: (v) => unawaited(_seekToMs(v.round())),
            ),
          ),
          Text(
            _formatDuration(_duration),
            style: const TextStyle(
              color: ChatLineColors.textMuted,
              fontSize: 11.5,
            ),
          ),
        ],
      ),
    );
  }
}
