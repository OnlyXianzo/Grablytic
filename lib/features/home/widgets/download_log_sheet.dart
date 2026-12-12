import 'dart:async';
import 'dart:convert';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import '../../../core/theme/text_styles.dart';
import '../../../core/theme/app_theme.dart';
import '../../../core/widgets/inset_sheet.dart';
import '../../../core/utils/app_logger.dart';
import '../../../core/utils/log_entry.dart';
import '../../../providers/log_provider.dart';
import '../../../core/utils/notification_helper.dart';

/// Modal bottom sheet displaying logs scoped to an individual download.
///
/// Supports live streaming during active downloads, search, level filtering,
/// clipboard copying, and disk file fallback if the in-memory buffer rotated.
class DownloadLogSheet extends ConsumerStatefulWidget {
  final String downloadId;
  final String title;
  final String? status;
  final String? url;

  const DownloadLogSheet({
    super.key,
    required this.downloadId,
    required this.title,
    this.status,
    this.url,
  });

  /// Presents the per-download log sheet in a modal bottom sheet.
  static Future<void> show(
    BuildContext context, {
    required String downloadId,
    required String title,
    String? status,
    String? url,
  }) {
    return showGrablyticInsetSheet<void>(
      context,
      title: 'Live logs',
      subtitle: status == null ? title : '$title · $status',
      builder: (ctx) => DownloadLogSheet(
        downloadId: downloadId,
        title: title,
        status: status,
        url: url,
      ),
    );
  }

  @override
  ConsumerState<DownloadLogSheet> createState() => _DownloadLogSheetState();
}

enum _LogFilter { all, debug, info, warn, error, fatal }

class _DownloadLogSheetState extends ConsumerState<DownloadLogSheet> {
  final ScrollController _scrollController = ScrollController();
  final TextEditingController _searchController = TextEditingController();
  StreamSubscription<LogEntry>? _streamSub;

  String _searchQuery = '';
  _LogFilter _selectedFilter = _LogFilter.all;
  bool _autoScroll = true;
  bool _isLoadingDisk = false;
  List<LogEntry> _diskFallbackEntries = [];
  bool _showSearch = false;
  Timer? _batch;

  @override
  void initState() {
    super.initState();
    _subscribeToStream();
    _checkAndLoadDiskLogs();
    _scrollToBottom();
  }

  void _subscribeToStream() {
    final buffer = ref.read(logBufferProvider);
    _streamSub = buffer.streamForDownload(widget.downloadId).listen((_) {
      if (!mounted) return;
      _batch ??= Timer(const Duration(milliseconds: 500), () {
        _batch = null;
        if (!mounted) return;
        setState(() {});
        if (_autoScroll) {
          _scrollToBottom();
        }
      });
    });
  }

  Future<void> _checkAndLoadDiskLogs() async {
    final buffer = ref.read(logBufferProvider);
    final inMemory = buffer.forDownload(widget.downloadId);
    if (inMemory.isNotEmpty) return;

    // Buffer has no entries (e.g. after app restart) — search disk log files.
    setState(() => _isLoadingDisk = true);
    try {
      final files = await AppLogger.getLogFiles();
      if (files.isEmpty) {
        if (mounted) setState(() => _isLoadingDisk = false);
        return;
      }
      final diskEntries = <LogEntry>[];
      // Cap the fallback parse: full-file split+scan of multi-MB rolling
      // logs plus an unbounded entry list janked frames on open. Newest
      // files first, newest lines win via the trailing cap below.
      const maxDiskEntries = 500;
      for (final file in files.take(5)) {
        final content = await AppLogger.readLogFile(file);
        for (final line in content.split('\n')) {
          if (line.contains(widget.downloadId)) {
            final parsed = _parseDiskLine(line);
            if (parsed != null) {
              diskEntries.add(parsed);
              if (diskEntries.length >= maxDiskEntries) break;
            }
          }
        }
        if (diskEntries.length >= maxDiskEntries) break;
      }
      if (mounted) {
        diskEntries.sort((a, b) => a.timestamp.compareTo(b.timestamp));
        setState(() {
          _diskFallbackEntries = diskEntries;
          _isLoadingDisk = false;
        });
        _scrollToBottom();
      }
    } catch (_) {
      if (mounted) setState(() => _isLoadingDisk = false);
    }
  }

  LogEntry? _parseDiskLine(String line) {
    final trimmed = line.trim();
    if (trimmed.isEmpty) return null;

    if (trimmed.startsWith('{') && trimmed.endsWith('}')) {
      try {
        final map = jsonDecode(trimmed) as Map<String, dynamic>;
        if (map['type'] == 'log') {
          return LogEntry.fromEngineJson(map);
        }
      } catch (_) {}
    }

    var level = LogLevel.info;
    if (line.contains('[DEBUG]')) level = LogLevel.debug;
    if (line.contains('[WARN]')) level = LogLevel.warn;
    if (line.contains('[ERROR]')) level = LogLevel.error;
    if (line.contains('[FATAL]')) level = LogLevel.fatal;

    DateTime ts = DateTime.now();
    try {
      final match = RegExp(
        r'^\[(\d{4}-\d{2}-\d{2} \d{2}:\d{2}:\d{2}(?:\.\d{1,6})?)\]',
      ).firstMatch(line);
      if (match != null) {
        ts = DateTime.parse(match.group(1)!.replaceFirst(' ', 'T'));
      }
    } catch (_) {}

    String logger = 'disk';
    final tagMatch = RegExp(r'\[([A-Za-z0-9_.-]+)\]:').firstMatch(line);
    if (tagMatch != null) {
      logger = tagMatch.group(1)!;
    }

    var message = line;
    final msgIndex = line.indexOf(']: ');
    if (msgIndex != -1) {
      message = line.substring(msgIndex + 3);
    }

    return LogEntry(
      timestamp: ts,
      level: level,
      logger: logger,
      message: message,
      downloadId: widget.downloadId,
      source: 'engine',
    );
  }

  void _scrollToBottom() {
    // Loop-3: jumpTo, not animateTo — a 200 ms animation per live event
    // piled overlapping animations at tens of Hz. Instant follow is calmer
    // and cheaper; the full log stays available via scrollback/copy.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && _autoScroll && _scrollController.hasClients) {
        _scrollController.jumpTo(_scrollController.position.minScrollExtent);
      }
    });
  }

  @override
  void dispose() {
    _batch?.cancel();
    _streamSub?.cancel();
    _scrollController.dispose();
    _searchController.dispose();
    super.dispose();
  }

  List<LogEntry> _getEntries() {
    final buffer = ref.watch(logBufferProvider);
    var entries = buffer.forDownload(widget.downloadId);
    if (entries.isEmpty && _diskFallbackEntries.isNotEmpty) {
      entries = _diskFallbackEntries;
    }

    return entries.where((e) {
      if (_selectedFilter != _LogFilter.all &&
          e.level.name != _selectedFilter.name) {
        return false;
      }
      if (_searchQuery.isNotEmpty &&
          !e.message.toLowerCase().contains(_searchQuery.toLowerCase())) {
        return false;
      }
      return true;
    }).toList();
  }

  void _copyAllLogs(List<LogEntry> entries) {
    if (entries.isEmpty) {
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(styledSnackBar(context, 'No logs to copy'));
      return;
    }
    final fullText = entries.map((e) => e.formattedLine).join('\n');
    Clipboard.setData(ClipboardData(text: fullText));
    ScaffoldMessenger.of(context).showSnackBar(
      styledSnackBar(
        context,
        'Copied ${entries.length} log lines to clipboard',
      ),
    );
  }

  Color _levelColor(LogLevel level) => switch (level) {
    LogLevel.debug => GrablyticLogColors.timestamp,
    LogLevel.info => GrablyticLogColors.info(Brightness.dark),
    LogLevel.warn => GrablyticLogColors.warning(Brightness.dark),
    LogLevel.error || LogLevel.fatal => GrablyticLogColors.terminalError,
  };

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final entries = _getEntries();
    return Padding(
      padding: const EdgeInsets.all(GrablyticSpacing.md),
      child: Column(
        children: [
          if (_showSearch)
            TextField(
              controller: _searchController,
              decoration: const InputDecoration(
                hintText: 'Filter log messages',
                prefixIcon: Icon(Icons.search),
              ),
              onChanged: (value) => setState(() => _searchQuery = value),
            ),
          Expanded(
            child: ClipRRect(
              borderRadius: BorderRadius.circular(GrablyticRadii.md),
              child: ColoredBox(
                color: GrablyticLogColors.terminal,
                child: _isLoadingDisk
                    ? const Center(child: CircularProgressIndicator())
                    : entries.isEmpty
                    ? Center(
                        child: Text(
                          _searchQuery.isEmpty &&
                                  _selectedFilter == _LogFilter.all
                              ? 'No logs recorded for this download yet'
                              : 'No matching logs',
                          style: theme.textTheme.mono.copyWith(
                            color: GrablyticLogColors.terminalText,
                          ),
                        ),
                      )
                    : NotificationListener<ScrollNotification>(
                        onNotification: (event) {
                          if (event is ScrollUpdateNotification &&
                                  event.dragDetails != null ||
                              event is UserScrollNotification) {
                            _autoScroll = event.metrics.extentBefore < 32;
                          }
                          return false;
                        },
                        child: ListView.builder(
                          controller: _scrollController,
                          reverse: true,
                          padding: const EdgeInsets.all(GrablyticSpacing.md),
                          itemCount: entries.length,
                          itemBuilder: (context, index) {
                            final entry = entries[entries.length - 1 - index];
                            final time = entry.timestamp
                                .toLocal()
                                .toIso8601String()
                                .substring(11, 19);
                            return Padding(
                              padding: const EdgeInsets.only(
                                bottom: GrablyticSpacing.xs,
                              ),
                              child: Text.rich(
                                TextSpan(
                                  children: [
                                    TextSpan(
                                      text: '$time ',
                                      style: const TextStyle(
                                        color: GrablyticLogColors.timestamp,
                                      ),
                                    ),
                                    TextSpan(
                                      text:
                                          '${entry.level.name.toUpperCase()} ',
                                      style: TextStyle(
                                        color: _levelColor(entry.level),
                                      ),
                                    ),
                                    TextSpan(
                                      text:
                                          '[${entry.logger}] ${entry.message}'
                                          '${entry.exception == null ? '' : '\n${entry.exception}'}',
                                    ),
                                  ],
                                ),
                                style: theme.textTheme.mono.copyWith(
                                  color: GrablyticLogColors.terminalText,
                                ),
                              ),
                            );
                          },
                        ),
                      ),
              ),
            ),
          ),
          Wrap(
            alignment: WrapAlignment.spaceBetween,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              IconButton(
                tooltip: 'Search logs',
                onPressed: () => setState(() {
                  _showSearch = !_showSearch;
                  if (!_showSearch) {
                    _searchController.clear();
                    _searchQuery = '';
                  }
                }),
                icon: const Icon(Icons.search),
              ),
              PopupMenuButton<_LogFilter>(
                tooltip: 'Filter by level',
                icon: const Icon(Icons.filter_list),
                initialValue: _selectedFilter,
                onSelected: (filter) =>
                    setState(() => _selectedFilter = filter),
                itemBuilder: (context) => [
                  for (final filter in _LogFilter.values)
                    PopupMenuItem(
                      value: filter,
                      child: Text(
                        filter == _LogFilter.all
                            ? 'ALL LEVELS'
                            : filter.name.toUpperCase(),
                      ),
                    ),
                ],
              ),
              IconButton(
                tooltip: 'Follow live logs',
                onPressed: () {
                  _autoScroll = true;
                  _scrollToBottom();
                },
                icon: const Icon(Icons.vertical_align_bottom),
              ),
              IconButton(
                tooltip: 'Copy download ID',
                onPressed: () =>
                    Clipboard.setData(ClipboardData(text: widget.downloadId)),
                icon: const Icon(Icons.tag),
              ),
              TextButton(
                onPressed: entries.isEmpty ? null : () => _copyAllLogs(entries),
                child: const Text('Copy logs'),
              ),
            ],
          ),
        ],
      ),
    );
  }
}
