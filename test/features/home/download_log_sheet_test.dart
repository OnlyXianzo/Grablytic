import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:grablytic/core/utils/log_buffer.dart';
import 'package:grablytic/core/utils/log_entry.dart';
import 'package:grablytic/features/home/widgets/download_log_sheet.dart';
import 'package:grablytic/providers/log_provider.dart';

void main() {
  late LogBuffer buffer;

  setUp(() {
    buffer = LogBuffer();
  });

  Widget buildTestWidget({
    required String downloadId,
    required String title,
    String? status,
    String? url,
  }) {
    return ProviderScope(
      overrides: [logBufferProvider.overrideWithValue(buffer)],
      child: MaterialApp(
        home: Scaffold(
          body: Builder(
            builder: (context) => TextButton(
              onPressed: () => DownloadLogSheet.show(
                context,
                downloadId: downloadId,
                title: title,
                status: status,
                url: url,
              ),
              child: const Text('Open logs'),
            ),
          ),
        ),
      ),
    );
  }

  Future<void> openLogs(WidgetTester tester) async {
    await tester.tap(find.text('Open logs'));
    await tester.pumpAndSettle();
  }

  testWidgets('renders title, status, and download ID', (tester) async {
    await tester.pumpWidget(
      buildTestWidget(
        downloadId: 'dl-test-1234567890',
        title: 'Rick Astley - Never Gonna Give You Up',
        status: 'downloading',
      ),
    );
    await openLogs(tester);

    expect(
      find.text('Rick Astley - Never Gonna Give You Up · downloading'),
      findsOneWidget,
    );
    expect(find.byTooltip('Copy download ID'), findsOneWidget);
  });

  testWidgets('renders empty state when no logs exist', (tester) async {
    await tester.pumpWidget(
      buildTestWidget(downloadId: 'dl-empty', title: 'Empty Download'),
    );
    await openLogs(tester);

    // Disk-fallback check is async (shows a spinner first); settle it.
    await tester.pump();
    await tester.pump();

    expect(find.text('No logs recorded for this download yet'), findsOneWidget);
  });

  testWidgets('renders scoped log entries for target downloadId', (
    tester,
  ) async {
    buffer.add(
      LogEntry(
        timestamp: DateTime.now(),
        level: LogLevel.info,
        logger: 'downloader',
        message: 'Download started for video',
        downloadId: 'dl-target',
      ),
    );
    buffer.add(
      LogEntry(
        timestamp: DateTime.now(),
        level: LogLevel.warn,
        logger: 'hooks',
        message: 'Milestone reached 50%',
        downloadId: 'dl-target',
      ),
    );
    buffer.add(
      LogEntry(
        timestamp: DateTime.now(),
        level: LogLevel.info,
        logger: 'other',
        message: 'Unrelated download log',
        downloadId: 'dl-other',
      ),
    );

    await tester.pumpWidget(
      buildTestWidget(downloadId: 'dl-target', title: 'Target Item'),
    );

    await openLogs(tester);

    expect(
      find.textRange.ofSubstring('Download started for video'),
      findsOneWidget,
    );
    expect(find.textRange.ofSubstring('Milestone reached 50%'), findsOneWidget);
    expect(find.textRange.ofSubstring('Unrelated download log'), findsNothing);
  });

  testWidgets('search query filters log lines in real-time', (tester) async {
    buffer.add(
      LogEntry(
        timestamp: DateTime.now(),
        level: LogLevel.info,
        logger: 'downloader',
        message: 'Connecting to server',
        downloadId: 'dl-search',
      ),
    );
    buffer.add(
      LogEntry(
        timestamp: DateTime.now(),
        level: LogLevel.error,
        logger: 'ffmpeg',
        message: 'Conversion failed',
        downloadId: 'dl-search',
      ),
    );

    await tester.pumpWidget(
      buildTestWidget(downloadId: 'dl-search', title: 'Search Item'),
    );

    await openLogs(tester);

    expect(find.textRange.ofSubstring('Connecting to server'), findsOneWidget);
    expect(find.textRange.ofSubstring('Conversion failed'), findsOneWidget);

    // Enter search filter
    await tester.tap(find.byTooltip('Search logs'));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField), 'Conversion');
    await tester.pumpAndSettle();

    expect(find.textRange.ofSubstring('Connecting to server'), findsNothing);
    expect(find.textRange.ofSubstring('Conversion failed'), findsOneWidget);
  });

  testWidgets('live stream updates sheet automatically when new entry added', (
    tester,
  ) async {
    await tester.pumpWidget(
      buildTestWidget(downloadId: 'dl-live', title: 'Live Item'),
    );
    await openLogs(tester);

    // Disk-fallback check is async (shows a spinner first); settle it.
    await tester.pump();
    await tester.pump();

    expect(find.text('No logs recorded for this download yet'), findsOneWidget);

    // Emit live log
    buffer.add(
      LogEntry(
        timestamp: DateTime.now(),
        level: LogLevel.info,
        logger: 'live_test',
        message: 'Incoming live fragment downloaded',
        downloadId: 'dl-live',
      ),
    );

    // Loop-3: live updates batch at ~500 ms (was setState per event).
    await tester.pump(const Duration(milliseconds: 600));

    expect(
      find.textRange.ofSubstring('Incoming live fragment downloaded'),
      findsOneWidget,
    );
    expect(find.text('No logs recorded for this download yet'), findsNothing);
  });

  testWidgets(
    'completed download logs remain viewable after global buffer overflow',
    (tester) async {
      // Tiny global buffer: proves the sheet reads the per-download store,
      // not just the live global entries.
      buffer = LogBuffer(maxEntries: 3);
      buffer.add(
        LogEntry(
          timestamp: DateTime.now(),
          level: LogLevel.info,
          logger: 'downloader',
          message: 'Download started for finished video',
          downloadId: 'dl-done',
        ),
      );
      buffer.add(
        LogEntry(
          timestamp: DateTime.now(),
          level: LogLevel.error,
          logger: 'downloader',
          message: 'Transient fragment retry',
          downloadId: 'dl-done',
        ),
      );
      buffer.add(
        LogEntry(
          timestamp: DateTime.now(),
          level: LogLevel.info,
          logger: 'downloader',
          message: 'Download completed',
          downloadId: 'dl-done',
        ),
      );
      // Overflow the global buffer with unrelated entries.
      for (var i = 0; i < 10; i++) {
        buffer.add(
          LogEntry(
            timestamp: DateTime.now(),
            level: LogLevel.info,
            logger: 'other',
            message: 'noise-$i',
          ),
        );
      }

      await tester.pumpWidget(
        buildTestWidget(
          downloadId: 'dl-done',
          title: 'Finished Item',
          status: 'completed',
        ),
      );

      await openLogs(tester);

      expect(find.text('Finished Item · completed'), findsOneWidget);
      expect(
        find.textRange.ofSubstring('Download started for finished video'),
        findsOneWidget,
      );
      expect(
        find.textRange.ofSubstring('Transient fragment retry'),
        findsOneWidget,
      );
      expect(find.textRange.ofSubstring('Download completed'), findsOneWidget);
      expect(find.textRange.ofSubstring('noise-'), findsNothing);
    },
  );

  testWidgets('level filter can select fatal and revert back to all levels', (
    tester,
  ) async {
    buffer.add(
      LogEntry(
        timestamp: DateTime.now(),
        level: LogLevel.info,
        logger: 'downloader',
        message: 'Initial connection',
        downloadId: 'dl-filter',
      ),
    );
    buffer.add(
      LogEntry(
        timestamp: DateTime.now(),
        level: LogLevel.fatal,
        logger: 'downloader',
        message: 'Unrecoverable crash',
        downloadId: 'dl-filter',
      ),
    );

    await tester.pumpWidget(
      buildTestWidget(downloadId: 'dl-filter', title: 'Filter Item'),
    );

    await openLogs(tester);

    expect(find.textRange.ofSubstring('Initial connection'), findsOneWidget);
    expect(find.textRange.ofSubstring('Unrecoverable crash'), findsOneWidget);

    // Tap filter button to open menu
    await tester.tap(find.byIcon(Icons.filter_list));
    await tester.pumpAndSettle();

    // Select FATAL
    await tester.tap(find.text('FATAL'));
    await tester.pumpAndSettle();

    // INFO log is hidden, FATAL log is visible
    expect(find.textRange.ofSubstring('Initial connection'), findsNothing);
    expect(find.textRange.ofSubstring('Unrecoverable crash'), findsOneWidget);

    // Tap filter button again to switch back to ALL LEVELS
    await tester.tap(find.byIcon(Icons.filter_list));
    await tester.pumpAndSettle();

    await tester.tap(find.text('ALL LEVELS'));
    await tester.pumpAndSettle();

    // ALL logs are visible again
    expect(find.textRange.ofSubstring('Initial connection'), findsOneWidget);
    expect(find.textRange.ofSubstring('Unrecoverable crash'), findsOneWidget);
  });
}
