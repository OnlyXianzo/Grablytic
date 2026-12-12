import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../core/theme/app_theme.dart';
import '../../../core/theme/text_styles.dart';
import '../../../core/widgets/thumb.dart';
import '../../../providers/download_provider.dart';
import 'download_log_sheet.dart';
import 'download_overflow_menu.dart';

class DownloadCard extends ConsumerWidget {
  const DownloadCard({super.key, required this.item});

  final DownloadItem item;

  bool get _transferring => item.status == 'downloading';
  bool get _complete => item.status == 'completed';

  String get _status =>
      item.stageLabel?.trim().isNotEmpty == true && _transferring
      ? item.stageLabel!
      : switch (item.status) {
          'completed' => 'Downloaded',
          'pending' || 'queued' => 'Queued',
          'downloading' => 'Downloading',
          'interrupted' => 'Interrupted',
          'paused' => 'Paused',
          'pausing' => 'Pausing…',
          'error' => 'Download failed',
          'cancelled' => 'Cancelled',
          'cancelling' => 'Cancelling',
          _ => item.status,
        };

  static String _bytes(num bytes) {
    if (bytes < 1024) return '${bytes.round()} B';
    if (bytes < 1048576) return '${(bytes / 1024).toStringAsFixed(1)} KB';
    return '${(bytes / 1048576).toStringAsFixed(1)} MB';
  }

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final text = theme.textTheme;
    final notifier = ref.read(downloadProvider.notifier);
    final knownSize = item.totalBytes > 0;
    final progress = item.progress.clamp(0.0, 1.0).toDouble();
    final paused = item.status == 'paused';
    final pausing = item.status == 'pausing';
    final resumable = paused || item.status == 'interrupted';
    final canCancel =
        _transferring ||
        pausing ||
        item.status == 'queued' ||
        item.status == 'pending' ||
        item.status == 'paused';
    final source = Uri.tryParse(item.url)?.host ?? '';
    final metadata = [
      if (source.isNotEmpty) source,
      if (_complete && item.fileSize != null) item.fileSize!,
      if (_complete && item.completedDate != null) item.completedDate!,
    ].join(' · ');
    final fallback = ColoredBox(
      color: colors.surfaceContainer,
      child: Icon(Icons.movie_outlined, color: colors.onSurfaceVariant),
    );

    return Container(
      padding: EdgeInsets.symmetric(
        horizontal: _complete ? 0 : GrablyticSpacing.lg,
        vertical: _complete ? GrablyticSpacing.sm : GrablyticSpacing.lg,
      ),
      decoration: _complete
          ? null
          : BoxDecoration(
              color: colors.surface,
              borderRadius: BorderRadius.circular(GrablyticRadii.lg),
              border: Border.all(color: colors.outlineVariant),
            ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              ClipRRect(
                borderRadius: BorderRadius.circular(GrablyticRadii.sm),
                child: SizedBox(
                  width: 64,
                  height: 48,
                  child: CachedThumb(
                    width: 64,
                    height: 48,
                    filePath: item.thumbnailPath,
                    url: item.thumbnailUrl,
                    fallback: fallback,
                  ),
                ),
              ),
              const SizedBox(width: GrablyticSpacing.md),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      item.title,
                      style: text.componentTitle,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                    ),
                    if (metadata.isNotEmpty)
                      Text(
                        metadata,
                        style: text.metadata.copyWith(
                          color: colors.onSurfaceVariant,
                        ),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                      ),
                    Text(
                      _status,
                      style: text.supporting.copyWith(
                        color: _complete
                            ? colors.tertiary
                            : item.status == 'error'
                            ? colors.error
                            : colors.onSurfaceVariant,
                      ),
                    ),
                  ],
                ),
              ),
              DownloadOverflowButton(item: item, colorScheme: colors),
            ],
          ),
          if (_transferring || resumable || pausing) ...[
            const SizedBox(height: GrablyticSpacing.md),
            Wrap(
              spacing: GrablyticSpacing.md,
              children: [
                Text(
                  '${_bytes(item.downloadedBytes)} / '
                  '${knownSize ? _bytes(item.totalBytes) : 'Unknown size'}',
                  style: text.mono,
                ),
                if (knownSize)
                  Text('${(progress * 100).floor()}%', style: text.mono),
              ],
            ),
            const SizedBox(height: GrablyticSpacing.sm),
            TweenAnimationBuilder<double>(
              tween: Tween(end: progress),
              duration: GrablyticMotion.duration(
                context,
                GrablyticMotion.progress,
              ),
              curve: GrablyticMotion.curve,
              builder: (context, value, child) => LinearProgressIndicator(
                value: knownSize ? value : (_transferring ? null : 0),
                minHeight: 5,
                borderRadius: BorderRadius.circular(GrablyticRadii.pill),
                backgroundColor: colors.surfaceContainer,
                semanticsLabel: 'Download progress',
              ),
            ),
            if (_transferring && (item.speed > 0 || item.eta >= 0)) ...[
              const SizedBox(height: GrablyticSpacing.sm),
              Wrap(
                spacing: GrablyticSpacing.md,
                children: [
                  if (item.speed > 0)
                    Text(
                      '${_bytes(item.speed)}/s',
                      style: text.mono.copyWith(color: colors.primary),
                    ),
                  if (item.eta >= 0)
                    Text(
                      '${item.eta ~/ 60}m ${item.eta % 60}s left',
                      style: text.mono,
                    ),
                ],
              ),
            ],
          ],
          if (paused && item.errorMessage != null)
            Text(
              item.errorMessage!,
              style: text.supporting.copyWith(color: colors.error),
            ),
          if (!_complete)
            Row(
              children: [
                Expanded(
                  child: Align(
                    alignment: AlignmentDirectional.centerStart,
                    child: TextButton(
                      onPressed: () => DownloadLogSheet.show(
                        context,
                        downloadId: item.id,
                        title: item.title,
                        status: item.status,
                        url: item.url,
                      ),
                      child: const Text('View logs'),
                    ),
                  ),
                ),
                if (_transferring && item.canPause && item.stage == null)
                  IconButton(
                    tooltip: 'Pause download',
                    onPressed: () async {
                      final accepted = await notifier.pauseDownload(item.id);
                      if (accepted || !context.mounted) return;
                      ScaffoldMessenger.of(context).showSnackBar(
                        const SnackBar(
                          content: Text(
                            'This transfer cannot be paused right now.',
                          ),
                        ),
                      );
                    },
                    icon: const Icon(Icons.pause),
                  ),
                if (resumable)
                  IconButton(
                    tooltip: 'Resume download',
                    onPressed: () {
                      if (paused) {
                        notifier.resumePaused(item.id);
                      } else {
                        notifier.resumeInterrupted(item.id);
                      }
                    },
                    icon: const Icon(Icons.play_arrow_outlined),
                  ),
                if (canCancel)
                  IconButton(
                    tooltip: 'Cancel download',
                    onPressed: () async {
                      final confirmed = await showDialog<bool>(
                        context: context,
                        builder: (context) => AlertDialog(
                          title: const Text('Cancel download?'),
                          actions: [
                            TextButton(
                              onPressed: () => Navigator.pop(context, false),
                              child: const Text('Keep download'),
                            ),
                            FilledButton(
                              onPressed: () => Navigator.pop(context, true),
                              child: const Text('Cancel download'),
                            ),
                          ],
                        ),
                      );
                      if (confirmed == true && context.mounted) {
                        ref
                            .read(downloadProvider.notifier)
                            .cancelDownload(item.id);
                      }
                    },
                    icon: const Icon(Icons.close),
                  ),
              ],
            ),
        ],
      ),
    );
  }
}
