import 'package:material_ui/material_ui.dart';

import '../main.dart';
import '../services/update_service.dart';

/// Yeni sürüm bulunduğunda gösterilen Discord temalı güncelleme penceresi.
Future<void> showUpdateDialog(
  BuildContext context, {
  required UpdateInfo info,
  required UpdateService updateService,
}) {
  return showDialog<void>(
    context: context,
    barrierDismissible: false,
    builder: (_) => _UpdateDialog(info: info, updateService: updateService),
  );
}

class _UpdateDialog extends StatefulWidget {
  const _UpdateDialog({
    required this.info,
    required this.updateService,
  });

  final UpdateInfo info;
  final UpdateService updateService;

  @override
  State<_UpdateDialog> createState() => _UpdateDialogState();
}

class _UpdateDialogState extends State<_UpdateDialog> {
  bool _downloading = false;
  double _progress = 0;
  String? _error;

  Future<void> _startUpdate() async {
    setState(() {
      _downloading = true;
      _progress = 0;
      _error = null;
    });

    try {
      await widget.updateService.downloadAndInstall(
        widget.info,
        onProgress: (value) {
          if (!mounted) return;
          setState(() => _progress = value);
        },
      );
      if (!mounted) return;
      Navigator.of(context).pop();
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _downloading = false;
        _error = e.toString();
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      backgroundColor: ChatLineColors.surfaceCard,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(16),
        side: const BorderSide(color: ChatLineColors.border),
      ),
      title: Row(
        children: [
          Container(
            padding: const EdgeInsets.all(8),
            decoration: BoxDecoration(
              color: ChatLineColors.blurple.withValues(alpha: 0.2),
              borderRadius: BorderRadius.circular(10),
            ),
            child: const Icon(
              Icons.system_update_rounded,
              color: ChatLineColors.blurple,
              size: 22,
            ),
          ),
          const SizedBox(width: 10),
          const Expanded(
            child: Text(
              'Yeni Güncelleme Mevcut',
              style: TextStyle(
                color: ChatLineColors.textPrimary,
                fontSize: 18,
                fontWeight: FontWeight.w700,
              ),
            ),
          ),
        ],
      ),
      content: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 420),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
              decoration: BoxDecoration(
                color: ChatLineColors.bgSecondary,
                borderRadius: BorderRadius.circular(10),
                border: Border.all(color: ChatLineColors.border),
              ),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(
                    'v${widget.info.currentVersion}',
                    style: const TextStyle(
                      color: ChatLineColors.textMuted,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                  const Padding(
                    padding: EdgeInsets.symmetric(horizontal: 8),
                    child: Icon(
                      Icons.arrow_forward_rounded,
                      size: 16,
                      color: ChatLineColors.online,
                    ),
                  ),
                  Text(
                    'v${widget.info.latestVersion}',
                    style: const TextStyle(
                      color: ChatLineColors.online,
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                ],
              ),
            ),
            const SizedBox(height: 14),
            const Text(
              'SÜRÜM NOTLARI',
              style: TextStyle(
                color: ChatLineColors.textMuted,
                fontSize: 11,
                fontWeight: FontWeight.w700,
                letterSpacing: 0.7,
              ),
            ),
            const SizedBox(height: 6),
            ConstrainedBox(
              constraints: const BoxConstraints(maxHeight: 160),
              child: SingleChildScrollView(
                child: Text(
                  widget.info.releaseNotes,
                  style: const TextStyle(
                    color: ChatLineColors.textPrimary,
                    fontSize: 13.5,
                    height: 1.4,
                  ),
                ),
              ),
            ),
            if (_downloading) ...[
              const SizedBox(height: 16),
              LinearProgressIndicator(
                value: _progress > 0 ? _progress : null,
                backgroundColor: ChatLineColors.bgSecondary,
                color: ChatLineColors.blurple,
                minHeight: 6,
                borderRadius: BorderRadius.circular(6),
              ),
              const SizedBox(height: 6),
              Text(
                _progress > 0
                    ? 'İndiriliyor... %${(_progress * 100).round()}'
                    : 'İndirme başlatılıyor...',
                style: const TextStyle(
                  color: ChatLineColors.textMuted,
                  fontSize: 12.5,
                ),
              ),
            ],
            if (_error != null) ...[
              const SizedBox(height: 12),
              Text(
                _error!,
                style: const TextStyle(
                  color: ChatLineColors.danger,
                  fontSize: 12.5,
                ),
              ),
            ],
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: _downloading ? null : () => Navigator.of(context).pop(),
          child: const Text(
            'Daha Sonra',
            style: TextStyle(color: ChatLineColors.textMuted),
          ),
        ),
        ElevatedButton.icon(
          onPressed: (_downloading || !widget.info.canAutoInstall)
              ? null
              : _startUpdate,
          style: ElevatedButton.styleFrom(
            backgroundColor: ChatLineColors.orange,
            foregroundColor: ChatLineColors.onOrange,
            elevation: 0,
            shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(10),
            ),
          ),
          icon: const Icon(Icons.download_rounded, size: 18),
          label: Text(_downloading ? 'İndiriliyor...' : 'Şimdi Güncelle'),
        ),
      ],
    );
  }
}

/// Uygulama içinde yeni güncelleme bildirimi şeridi.
class UpdateAvailableBanner extends StatelessWidget {
  const UpdateAvailableBanner({
    super.key,
    required this.info,
    required this.onTap,
  });

  final UpdateInfo info;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return Material(
      color: ChatLineColors.blurple.withValues(alpha: 0.16),
      borderRadius: BorderRadius.circular(10),
      child: InkWell(
        onTap: onTap,
        borderRadius: BorderRadius.circular(10),
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(10),
            border: Border.all(
              color: ChatLineColors.blurple.withValues(alpha: 0.55),
            ),
          ),
          child: Row(
            children: [
              const Icon(
                Icons.notifications_active_rounded,
                color: ChatLineColors.blurple,
                size: 19,
              ),
              const SizedBox(width: 10),
              Expanded(
                child: Text(
                  'Yeni güncelleme var: v${info.latestVersion}',
                  style: const TextStyle(
                    color: ChatLineColors.textPrimary,
                    fontSize: 13,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
              const SizedBox(width: 8),
              const Text(
                'Güncelle',
                style: TextStyle(
                  color: ChatLineColors.blurple,
                  fontSize: 13,
                  fontWeight: FontWeight.w700,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
