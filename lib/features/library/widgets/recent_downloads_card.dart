import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../core/database/download_history_db.dart';
import '../../../core/theme/app_theme.dart';
import '../../../core/theme/text_styles.dart';
import '../../../core/utils.dart';
import '../../../core/widgets/grablytic_components.dart';
import '../../../providers/download_history_provider.dart';
import '../../../providers/download_provider.dart';
import '../../home/widgets/download_overflow_menu.dart';
import '../screens/download_history_screen.dart';

class RecentDownloadsCard extends ConsumerWidget {
  const RecentDownloadsCard({super.key, this.onSeeAll, this.query = ''});

  final VoidCallback? onSeeAll;
  final String query;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final history = ref.watch(recentDownloadsProvider(query));
    final theme = Theme.of(context);
    return Card(
      margin: EdgeInsets.zero,
      elevation: 0,
      color: theme.colorScheme.surfaceContainerLow,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.all(Radius.circular(GrablyticRadii.lg)),
      ),
      clipBehavior: Clip.antiAlias,
      child: Padding(
        padding: const EdgeInsets.all(GrablyticSpacing.md),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              children: [
                const Expanded(child: SectionLabel('Recent downloads')),
                if (onSeeAll != null &&
                    (history.valueOrNull?.isNotEmpty ?? false))
                  TextButton(onPressed: onSeeAll, child: const Text('See all')),
              ],
            ),
            history.when(
              data: (records) => records.isEmpty
                  ? Padding(
                      padding: const EdgeInsets.symmetric(
                        vertical: GrablyticSpacing.sm,
                      ),
                      child: Text(
                        query.isEmpty
                            ? 'Finished downloads will appear here.'
                            : 'No finished downloads match your search.',
                        style: theme.textTheme.supporting,
                      ),
                    )
                  : Column(
                      children: [
                        for (var i = 0; i < records.length; i++) ...[
                          if (i > 0) const Divider(height: 1),
                          _RecentDownloadRow(record: records[i]),
                        ],
                      ],
                    ),
              loading: () => Padding(
                padding: const EdgeInsets.symmetric(
                  vertical: GrablyticSpacing.md,
                ),
                child: Text(
                  'Loading recent downloads…',
                  style: theme.textTheme.supporting,
                ),
              ),
              error: (_, _) => Align(
                alignment: Alignment.centerLeft,
                child: TextButton.icon(
                  onPressed: () =>
                      ref.invalidate(recentDownloadsProvider(query)),
                  icon: const Icon(Icons.refresh),
                  label: const Text('Retry loading recent downloads'),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _RecentDownloadRow extends ConsumerWidget {
  const _RecentDownloadRow({required this.record});

  final DownloadRecord record;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final theme = Theme.of(context);
    final date = DateTime.tryParse(record.updatedAt ?? record.timestamp);
    final size = record.fileSize;
    final sizeLabel = size == null || size <= 0 ? null : formatBytes(size, 1);
    final item = ref.watch(downloadItemProvider(record.id));
    final showActions = item?.status == 'completed';
    final metadata = [
      if (date != null)
        MaterialLocalizations.of(context).formatShortDate(date.toLocal()),
      if (showActions && sizeLabel != null) sizeLabel,
    ].join(' · ');
    return ListTile(
      contentPadding: EdgeInsets.zero,
      leading: DownloadHistoryThumbnail(
        record: record,
        colorScheme: theme.colorScheme,
        width: 44,
        height: 44,
        borderRadius: GrablyticRadii.sm,
      ),
      title: Text(
        record.title,
        style: theme.textTheme.componentTitle,
        maxLines: 2,
        overflow: TextOverflow.ellipsis,
      ),
      subtitle: metadata.isEmpty
          ? null
          : Text(
              metadata,
              style: showActions
                  ? theme.textTheme.mono
                  : theme.textTheme.metadata,
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
            ),
      trailing: showActions
          ? SizedBox.square(
              dimension: kMinInteractiveDimension,
              child: DownloadOverflowButton(
                item: item!,
                colorScheme: theme.colorScheme,
              ),
            )
          : sizeLabel == null
          ? null
          : Text(sizeLabel, style: theme.textTheme.mono),
      onTap: record.filePath?.trim().isNotEmpty == true
          ? () => playHistoryRecord(context, ref, record)
          : null,
    );
  }
}
