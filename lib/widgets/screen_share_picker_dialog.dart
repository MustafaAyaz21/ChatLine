import 'dart:typed_data';

import 'package:flutter_webrtc/flutter_webrtc.dart';
import 'package:material_ui/material_ui.dart';

import '../main.dart';

/// Windows'ta ekran/pencere ve sistem sesi seçimi sonucu.
class ScreenShareSelection {
  const ScreenShareSelection({
    required this.source,
    required this.includeSystemAudio,
  });

  final DesktopCapturerSource source;
  final bool includeSystemAudio;
}

/// Paylaşılacak ekran veya pencereyi seçmek için kullanılan Discord temalı pencere.
Future<ScreenShareSelection?> showScreenSharePickerDialog(
  BuildContext context, {
  required List<DesktopCapturerSource> sources,
}) {
  return showDialog<ScreenShareSelection>(
    context: context,
    builder: (_) => _ScreenSharePickerDialog(sources: sources),
  );
}

class _ScreenSharePickerDialog extends StatefulWidget {
  const _ScreenSharePickerDialog({required this.sources});

  final List<DesktopCapturerSource> sources;

  @override
  State<_ScreenSharePickerDialog> createState() =>
      _ScreenSharePickerDialogState();
}

class _ScreenSharePickerDialogState extends State<_ScreenSharePickerDialog> {
  bool _includeSystemAudio = true;
  String? _selectedId;

  @override
  void initState() {
    super.initState();
    if (widget.sources.isNotEmpty) {
      _selectedId = widget.sources.first.id;
    }
  }

  @override
  Widget build(BuildContext context) {
    final selectedSource = widget.sources.cast<DesktopCapturerSource?>().firstWhere(
          (s) => s?.id == _selectedId,
          orElse: () => null,
        );

    return AlertDialog(
      backgroundColor: ChatLineColors.surfaceCard,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(16),
        side: const BorderSide(color: ChatLineColors.border),
      ),
      title: const Row(
        children: [
          Icon(
            Icons.screen_share_rounded,
            color: ChatLineColors.blurple,
            size: 22,
          ),
          SizedBox(width: 10),
          Text(
            'Ekran veya Pencere Seçin',
            style: TextStyle(
              color: ChatLineColors.textPrimary,
              fontSize: 18,
              fontWeight: FontWeight.w700,
            ),
          ),
        ],
      ),
      content: SizedBox(
        width: 560,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            if (widget.sources.isEmpty)
              const Padding(
                padding: EdgeInsets.symmetric(vertical: 24),
                child: Text(
                  'Paylaşılabilir ekran veya pencere bulunamadı.',
                  textAlign: TextAlign.center,
                  style: TextStyle(color: ChatLineColors.textMuted),
                ),
              )
            else
              ConstrainedBox(
                constraints: const BoxConstraints(maxHeight: 340),
                child: GridView.builder(
                  shrinkWrap: true,
                  itemCount: widget.sources.length,
                  gridDelegate: const SliverGridDelegateWithFixedCrossAxisCount(
                    crossAxisCount: 2,
                    mainAxisSpacing: 12,
                    crossAxisSpacing: 12,
                    childAspectRatio: 1.45,
                  ),
                  itemBuilder: (context, index) {
                    final source = widget.sources[index];
                    final isSelected = source.id == _selectedId;
                    final thumbnail = source.thumbnail;

                    return InkWell(
                      onTap: () => setState(() => _selectedId = source.id),
                      borderRadius: BorderRadius.circular(10),
                      child: Container(
                        decoration: BoxDecoration(
                          color: ChatLineColors.bgSecondary,
                          borderRadius: BorderRadius.circular(10),
                          border: Border.all(
                            color: isSelected
                                ? ChatLineColors.blurple
                                : ChatLineColors.border,
                            width: isSelected ? 2 : 1,
                          ),
                        ),
                        clipBehavior: Clip.antiAlias,
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.stretch,
                          children: [
                            Expanded(
                              child: thumbnail != null && thumbnail.isNotEmpty
                                  ? Image.memory(
                                      Uint8List.fromList(thumbnail),
                                      fit: BoxFit.cover,
                                      gaplessPlayback: true,
                                    )
                                  : const Center(
                                      child: Icon(
                                        Icons.desktop_windows_rounded,
                                        color: ChatLineColors.textMuted,
                                        size: 36,
                                      ),
                                    ),
                            ),
                            Container(
                              padding: const EdgeInsets.symmetric(
                                horizontal: 10,
                                vertical: 7,
                              ),
                              color: ChatLineColors.bgDarkest,
                              child: Row(
                                children: [
                                  Icon(
                                    source.type == SourceType.Screen
                                        ? Icons.monitor_rounded
                                        : Icons.window_rounded,
                                    size: 14,
                                    color: ChatLineColors.textMuted,
                                  ),
                                  const SizedBox(width: 6),
                                  Expanded(
                                    child: Text(
                                      source.name,
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                      style: const TextStyle(
                                        color: ChatLineColors.textPrimary,
                                        fontSize: 12,
                                        fontWeight: FontWeight.w600,
                                      ),
                                    ),
                                  ),
                                ],
                              ),
                            ),
                          ],
                        ),
                      ),
                    );
                  },
                ),
              ),
            const SizedBox(height: 12),
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
              decoration: BoxDecoration(
                color: ChatLineColors.bgSecondary,
                borderRadius: BorderRadius.circular(10),
                border: Border.all(color: ChatLineColors.border),
              ),
              child: SwitchListTile(
                contentPadding: EdgeInsets.zero,
                dense: true,
                activeThumbColor: ChatLineColors.online,
                value: _includeSystemAudio,
                onChanged: (value) =>
                    setState(() => _includeSystemAudio = value),
                title: const Text(
                  'Sistem sesini de paylaş (Oyun / Film)',
                  style: TextStyle(
                    color: ChatLineColors.textPrimary,
                    fontSize: 13,
                    fontWeight: FontWeight.w600,
                  ),
                ),
                subtitle: const Text(
                  'Windows loopback ses aktarımı',
                  style: TextStyle(
                    color: ChatLineColors.textMuted,
                    fontSize: 11.5,
                  ),
                ),
              ),
            ),
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: const Text(
            'İptal',
            style: TextStyle(color: ChatLineColors.textMuted),
          ),
        ),
        ElevatedButton.icon(
          onPressed: selectedSource == null
              ? null
              : () => Navigator.of(context).pop(
                    ScreenShareSelection(
                      source: selectedSource,
                      includeSystemAudio: _includeSystemAudio,
                    ),
                  ),
          style: ElevatedButton.styleFrom(
            backgroundColor: ChatLineColors.orange,
            foregroundColor: ChatLineColors.onOrange,
            elevation: 0,
            shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(10),
            ),
          ),
          icon: const Icon(Icons.play_arrow_rounded, size: 18),
          label: const Text('Yayını Başlat'),
        ),
      ],
    );
  }
}
