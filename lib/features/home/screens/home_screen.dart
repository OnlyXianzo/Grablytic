import 'dart:async' show unawaited;
import 'package:path_provider/path_provider.dart';
import 'package:path/path.dart' as p;

import 'package:flutter/material.dart';

import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import '../../../core/theme/adaptive_logo.dart';
import '../../../core/engine/engine_start_signal.dart';
import '../../../core/theme/text_styles.dart';
import '../../../core/theme/app_theme.dart';
import '../../../core/widgets/grablytic_components.dart';
import '../../../providers/download_provider.dart';
import '../../../providers/engine_status_provider.dart';
import '../../../providers/preset_provider.dart';
import '../../../providers/resume_provider.dart';
import '../../../providers/settings_provider.dart';
import '../screens/format_picker_screen.dart';
import 'playlist_selection_screen.dart';
import 'search_results_screen.dart';
import '../../../core/utils/notification_helper.dart';
import '../../../core/utils/resume_evidence.dart';
import '../../../features/settings/screens/cookie_webview_screen.dart';
import '../../../features/settings/screens/presets_screen.dart';
import '../../../features/settings/screens/settings_screen.dart';
import 'batch_import_screen.dart';
import '../widgets/error_recovery_card.dart';
import '../widgets/download_card.dart';
import '../../settings/screens/log_viewer_screen.dart';
import '../../../core/utils/app_logger.dart';
import '../../../core/utils/local_analytics.dart';
import '../../../core/utils.dart';
import '../../../core/utils/link_importer.dart';
import '../../../core/utils/offline_link_queue.dart';
import '../../../core/utils/playlist_selection.dart';
import '../widgets/offline_queue_banner.dart';
import 'link_saver_screen.dart';

class HomeScreen extends ConsumerWidget {
  /// Optional hook for the "See all" affordance (AppShell wires tab switch).
  final VoidCallback? onSeeAll;

  const HomeScreen({super.key, this.onSeeAll});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    // Loop-3 O(1) rebuilds: structural ids only (add/status-flip/remove).
    // Progress ticks no longer rebuild this screen; each card watches its
    // own item via [downloadItemProvider] and rebuilds alone.
    final sections = ref.watch(downloadSectionsProvider);
    final settings = ref.watch(settingsProvider);
    final preset = ref.watch(presetsProvider).activePreset;
    final failed = sections.failedIds.toSet();
    final completed = sections.completedIds.toSet();
    final downloadingIds = sections.allIds.where(
      (id) => !completed.contains(id) && !failed.contains(id),
    );
    final recentIds = sections.completedIds.take(3).toList();
    final colorScheme = Theme.of(context).colorScheme;
    final textTheme = Theme.of(context).textTheme;

    final queue = ref.watch(offlineQueueProvider);
    return Scaffold(
      floatingActionButton: queue.isEmpty
          ? null
          : FloatingActionButton.extended(
              key: const Key('home_link_saver_fab'),
              onPressed: () => Navigator.of(context).push(
                MaterialPageRoute(builder: (_) => const LinkSaverScreen()),
              ),
              backgroundColor: colorScheme.primary,
              foregroundColor: colorScheme.onPrimary,
              icon: const Icon(Icons.bookmark_outline),
              label: Text('Saved (${queue.length})'),
            ),
      floatingActionButtonLocation: FloatingActionButtonLocation.endFloat,
      body: SafeArea(
        child: SingleChildScrollView(
          padding: EdgeInsets.symmetric(
            horizontal: GrablyticSpacing.pageInset(context),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              const SizedBox(height: 12),
              // Engine status
              _EngineStatusBanner(
                colorScheme: colorScheme,
                textTheme: textTheme,
              ),
              const OfflineQueueBanner(),
              // Hero section: brand header with editorial typography.
              _HeroSection(colorScheme: colorScheme),
              const SizedBox(height: 18),
              LayoutBuilder(
                builder: (context, constraints) {
                  final composer = Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      // Omnibar link parser
                      _UrlInput(colorScheme: colorScheme),
                      const SizedBox(height: 12),
                      // Modular 3-tile options row — bound to active preset (not legacy
                      // settings.audioOnly/qualityCeiling) so Audio+Opus presets
                      // render as Audio · OPUS instead of Video · 4K.
                      _OptsRow(
                        colorScheme: colorScheme,
                        audioOnly: preset.audioOnly,
                        qualityCeiling: preset.audioOnly
                            ? preset.preferredContainer.toUpperCase()
                            : (preset.qualityCeiling == '4k'
                                  ? '4K'
                                  : preset.qualityCeiling),
                        downloadPath: settings.downloadPath,
                      ),
                      const SizedBox(height: 16),
                    ],
                  );
                  final ledger = Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      if (downloadingIds.isNotEmpty) ...[
                        const Align(
                          alignment: Alignment.centerLeft,
                          child: SectionLabel('Downloading'),
                        ),
                        const SizedBox(height: 12),
                        for (final id in downloadingIds)
                          Padding(
                            key: ValueKey(id),
                            padding: const EdgeInsets.only(
                              bottom: GrablyticSpacing.md,
                            ),
                            child: RepaintBoundary(
                              child: _DownloadCardWithError(id: id),
                            ),
                          ),
                      ],
                      if (sections.failedIds.isNotEmpty) ...[
                        const SectionLabel('Needs attention'),
                        const SizedBox(height: GrablyticSpacing.md),
                        for (final id in sections.failedIds.take(3))
                          Padding(
                            padding: const EdgeInsets.only(
                              bottom: GrablyticSpacing.md,
                            ),
                            child: _DownloadCardWithError(id: id),
                          ),
                      ],
                      const _ResumeScanSection(),
                      const SizedBox(height: 8),
                      Row(
                        children: [
                          const Expanded(child: SectionLabel('Recent')),
                          if (onSeeAll != null && recentIds.isNotEmpty)
                            TextButton(
                              onPressed: onSeeAll,
                              child: const Text('See all'),
                            ),
                        ],
                      ),
                      const SizedBox(height: GrablyticSpacing.md),
                      if (recentIds.isEmpty)
                        Text(
                          'Your saved media appears here.',
                          style: textTheme.supporting,
                        )
                      else
                        for (final id in recentIds)
                          RepaintBoundary(
                            key: ValueKey(id),
                            child: _DownloadCardWithError(id: id),
                          ),
                    ],
                  );
                  final wide = constraints.maxWidth >= 720;
                  final columnWidth =
                      (constraints.maxWidth - GrablyticSpacing.xxl) / 2;
                  return Flex(
                    direction: wide ? Axis.horizontal : Axis.vertical,
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      SizedBox(
                        width: wide ? columnWidth : double.infinity,
                        child: composer,
                      ),
                      SizedBox(
                        width: wide ? GrablyticSpacing.xxl : 0,
                        height: wide ? 0 : GrablyticSpacing.sm,
                      ),
                      SizedBox(
                        width: wide ? columnWidth : double.infinity,
                        child: ledger,
                      ),
                    ],
                  );
                },
              ),
              const SizedBox(height: 24),
            ],
          ),
        ),
      ),
    );
  }
}

class _HeroSection extends ConsumerWidget {
  final ColorScheme colorScheme;
  const _HeroSection({required this.colorScheme});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final logoVariant = LogoVariant.fromStored(
      ref.watch(settingsProvider).logoVariant,
    );
    final textTheme = Theme.of(context).textTheme;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        // Brand row with crisp aligned logo mark + wordmark (no floating batch button)
        Row(
          children: [
            AdaptiveLogo(
              size: 28,
              borderRadius: BorderRadius.circular(8),
              variant: logoVariant,
            ),
            const SizedBox(width: 10),
            Text('Grablytic', style: textTheme.brandTitle),
          ],
        ),
        const SizedBox(height: 18),
        Text('Save media offline', style: textTheme.pageHeading),
        const SizedBox(height: GrablyticSpacing.sm),
        Text(
          'Paste a link or search by name. Files stay local.',
          style: textTheme.supporting.copyWith(
            color: colorScheme.onSurfaceVariant,
          ),
        ),
      ],
    );
  }
}

/// Quick option parameter deck bound to real current defaults (3 modular cards).
class _OptsRow extends StatelessWidget {
  final ColorScheme colorScheme;
  final bool audioOnly;
  final String qualityCeiling;
  final String downloadPath;

  const _OptsRow({
    required this.colorScheme,
    required this.audioOnly,
    required this.qualityCeiling,
    required this.downloadPath,
  });

  @override
  Widget build(BuildContext context) {
    final text = Theme.of(context).textTheme;
    Widget tile({
      required String caption,
      required String value,
      required VoidCallback onTap,
      bool divider = false,
    }) {
      return Expanded(
        child: InkWell(
          onTap: onTap,
          child: Container(
            padding: const EdgeInsets.symmetric(
              horizontal: GrablyticSpacing.sm,
              vertical: GrablyticSpacing.md,
            ),
            decoration: divider
                ? BoxDecoration(
                    border: Border(
                      left: BorderSide(color: colorScheme.outlineVariant),
                    ),
                  )
                : null,
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(caption, style: text.metadata),
                const SizedBox(height: GrablyticSpacing.xs),
                Row(
                  children: [
                    Expanded(
                      child: Text(
                        value,
                        style: text.componentTitle,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                      ),
                    ),
                    const Icon(Icons.expand_more, size: 16),
                  ],
                ),
              ],
            ),
          ),
        ),
      );
    }

    return DecoratedBox(
      decoration: BoxDecoration(
        border: Border.symmetric(
          horizontal: BorderSide(color: colorScheme.outlineVariant),
        ),
      ),
      child: Row(
        children: [
          tile(
            caption: 'Format',
            value: audioOnly ? 'Audio' : 'Video',
            onTap: () {
              Navigator.of(
                context,
              ).push(MaterialPageRoute(builder: (_) => const PresetsScreen()));
            },
          ),
          tile(
            caption: 'Quality',
            divider: true,
            value: qualityCeiling == '4k' ? '4K' : qualityCeiling,
            onTap: () {
              Navigator.of(
                context,
              ).push(MaterialPageRoute(builder: (_) => const PresetsScreen()));
            },
          ),
          tile(
            caption: 'Save to',
            divider: true,
            value: p.basename(downloadPath),
            onTap: () {
              Navigator.of(context).push(
                MaterialPageRoute(
                  builder: (_) => const StorageSettingsScreen(),
                ),
              );
            },
          ),
        ],
      ),
    );
  }
}

class _UrlInput extends ConsumerStatefulWidget {
  final ColorScheme colorScheme;

  const _UrlInput({required this.colorScheme});

  @override
  ConsumerState<_UrlInput> createState() => _UrlInputState();
}

class _UrlInputState extends ConsumerState<_UrlInput> {
  final _controller = TextEditingController();
  final _focusNode = FocusNode();

  @override
  void initState() {
    super.initState();
    _controller.addListener(_onTextChanged);
  }

  void _onTextChanged() {
    setState(() {});
  }

  @override
  void dispose() {
    _controller.removeListener(_onTextChanged);
    _controller.dispose();
    _focusNode.dispose();
    super.dispose();
  }

  /// Returns the first imported link, falling back to trimmed URL-like text,
  /// or null when neither parser recognizes a link.
  String? _extractClipboardLink(String text) {
    final links = extractLinks(text);
    if (links.isNotEmpty) return links.first;
    if (looksLikeUrl(text.trim())) return text.trim();
    return null;
  }

  /// Opens a picker for a URL, saves it when offline, or starts a text search.
  /// Empty input first tries a clipboard link, then clipboard text of at least
  /// two characters as a query. Clipboard errors are ignored; errors saving
  /// an offline link or showing its notification propagate.
  Future<void> _submitUrl() async {
    var input = _controller.text.trim();
    if (input.isEmpty) {
      // Proceed reads clipboard + parser when empty (Phase 2).
      try {
        final data = await Clipboard.getData(Clipboard.kTextPlain);
        final clip = data?.text?.trim();
        if (clip != null && clip.isNotEmpty) {
          final extracted = _extractClipboardLink(clip);
          if (extracted != null && extracted.isNotEmpty) {
            input = extracted;
            _controller.text = input;
            _controller.selection = TextSelection.fromPosition(
              TextPosition(offset: _controller.text.length),
            );
          } else if (clip.length >= 2) {
            // Fallback: treat clipboard text as search query if no URL.
            input = clip;
            _controller.text = input;
          }
        }
      } catch (_) {}
      if (input.isEmpty) return;
      AppLogger.info('Proceed via clipboard: $input', tag: 'HomeScreen');
    }
    _focusNode.unfocus();

    if (looksLikeUrl(input)) {
      AppLogger.info('User submitted URL: $input', tag: 'HomeScreen');
      unawaited(LocalAnalytics.recordIntake(LocalAnalytics.kindPaste, input));
      final offline = await isDeviceOffline();
      if (!mounted) return;
      if (offline) {
        final added = await ref
            .read(offlineQueueProvider.notifier)
            .addLink(input, source: 'paste');
        if (!mounted) return;
        await showAppNotification(
          context,
          ref,
          message: added
              ? 'Offline: Link saved to queue'
              : 'Link is already in offline queue',
        );
        _controller.clear();
        return;
      }
      // Playlist URLs get entry selection (03-B) instead of the
      // single-video format picker — otherwise a playlist "downloads as
      // it wants" with no subset/reverse/shuffle control.
      final target = isPlaylistUrl(input)
          ? PlaylistSelectionScreen(url: input, title: input)
          : FormatPickerScreen(url: input, title: input);
      if (!mounted) return;
      Navigator.of(context).push(MaterialPageRoute(builder: (_) => target));
    } else {
      AppLogger.info('User submitted search query: $input', tag: 'HomeScreen');
      if (!mounted) return;
      Navigator.of(context).push(
        MaterialPageRoute(
          builder: (_) => SearchResultsScreen(initialQuery: input),
        ),
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    final colorScheme = widget.colorScheme;
    final text = _controller.text.trim();
    final isUrl = text.isEmpty || looksLikeUrl(text);

    ref.listen<String?>(sharedUrlProvider, (previous, next) {
      if (next != null && next.isNotEmpty) {
        _controller.text = next;
        _focusNode.requestFocus();
        ref.read(sharedUrlProvider.notifier).state = null;
      }
    });

    final textTheme = Theme.of(context).textTheme;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Container(
          padding: const EdgeInsets.all(GrablyticSpacing.sm),
          decoration: BoxDecoration(
            border: Border.all(color: colorScheme.outlineVariant),
            borderRadius: BorderRadius.circular(GrablyticRadii.lg),
          ),
          child: Row(
            children: [
              const Padding(
                padding: EdgeInsets.symmetric(horizontal: GrablyticSpacing.sm),
                child: Icon(Icons.link, size: 20),
              ),
              Expanded(
                child: TextField(
                  controller: _controller,
                  focusNode: _focusNode,
                  style: textTheme.contentBody,
                  decoration: const InputDecoration(
                    hintText: 'Paste a link or search',
                    border: InputBorder.none,
                  ),
                  onSubmitted: (_) => _submitUrl(),
                ),
              ),
              if (_controller.text.isNotEmpty)
                IconButton(
                  tooltip: 'Clear input',
                  onPressed: _controller.clear,
                  icon: const Icon(Icons.close, size: 16),
                ),
              Semantics(
                label: isUrl ? 'Submit URL' : 'Search videos',
                child: FilledButton(
                  onPressed: _submitUrl,
                  style: FilledButton.styleFrom(
                    minimumSize: const Size(48, 48),
                    padding: const EdgeInsets.symmetric(
                      horizontal: GrablyticSpacing.md,
                    ),
                    shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(GrablyticRadii.md),
                    ),
                  ),
                  child: Text(isUrl ? 'Grab' : 'Search'),
                ),
              ),
            ],
          ),
        ),
        Wrap(
          spacing: GrablyticSpacing.sm,
          children: [
            TextButton.icon(
              onPressed: () async {
                final data = await Clipboard.getData(Clipboard.kTextPlain);
                if (!context.mounted) return;
                final pasted = data?.text?.trim() ?? '';
                if (pasted.isEmpty) {
                  ScaffoldMessenger.of(
                    context,
                  ).showSnackBar(styledSnackBar(context, 'Clipboard is empty'));
                  return;
                }
                final input = _extractClipboardLink(pasted) ?? pasted;
                _controller.value = TextEditingValue(
                  text: input,
                  selection: TextSelection.collapsed(offset: input.length),
                );
              },
              icon: const Icon(Icons.content_paste, size: 16),
              label: const Text('Paste from clipboard'),
            ),
            TextButton.icon(
              onPressed: () => Navigator.of(context).push(
                MaterialPageRoute(builder: (_) => const BatchImportScreen()),
              ),
              icon: const Icon(Icons.playlist_add, size: 20),
              label: const Text('Batch'),
            ),
          ],
        ),
      ],
    );
  }
}

class _DownloadCardWithError extends ConsumerWidget {
  final String id;
  const _DownloadCardWithError({required this.id});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    // Own-item subscription: rebuilds only when THIS item changes
    // (progress ticks for other ids deliver the identical instance and are
    // skipped by Riverpod). Null = removed mid-frame: render nothing.
    final item = ref.watch(downloadItemProvider(id));
    if (item == null) return const SizedBox.shrink();
    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        DownloadCard(item: item),
        if (item.status == 'error')
          Padding(
            // Matches the pre-Loop-3 sibling spacing (16 between card and
            // tile); the outer bottom:16 is preserved by the caller.
            padding: const EdgeInsets.only(top: 16),
            child: ErrorRecoveryCard(
              errorType: item.errorType,
              errorMessage: item.errorMessage,
              onRetry: () {
                ref.read(downloadProvider.notifier).retryDownload(item.id);
              },
              onOpenCookies: () {
                final siteName = _deriveSiteName(item.url);
                final loginUrl = _deriveLoginUrl(item.url);
                Navigator.of(context).push(
                  MaterialPageRoute(
                    builder: (_) => CookieWebViewScreen(
                      loginUrl: loginUrl,
                      siteName: siteName,
                    ),
                  ),
                );
              },
              onOpenProxy: () {
                Navigator.of(context).push(
                  MaterialPageRoute(builder: (_) => const SettingsScreen()),
                );
              },
              onPickFormat: () {
                Navigator.of(context).push(
                  MaterialPageRoute(
                    builder: (_) =>
                        FormatPickerScreen(url: item.url, title: item.title),
                  ),
                );
              },
            ),
          ),
      ],
    );
  }
}

/// Home's engine banner: a REPORT of engine status, not a request for one
/// (#91).
///
/// Watching `engineStatusProvider` here ran `bootstrap()` on the first frame
/// of the default tab, which is exactly the 40.5 MiB / yt-dlp import the
/// lazy engine was introduced to avoid. It is watched only after the engine
/// has actually been started by something the user did.
class _EngineStatusBanner extends ConsumerStatefulWidget {
  final ColorScheme colorScheme;
  final TextTheme textTheme;

  const _EngineStatusBanner({
    required this.colorScheme,
    required this.textTheme,
  });

  @override
  ConsumerState<_EngineStatusBanner> createState() =>
      _EngineStatusBannerState();
}

class _EngineStatusBannerState extends ConsumerState<_EngineStatusBanner> {
  @override
  Widget build(BuildContext context) {
    final colorScheme = widget.colorScheme;
    final textTheme = widget.textTheme;

    // Watching `engineStatusProvider` is what ran `bootstrap()` on the first
    // frame of the default tab (#91). It is only watched once the engine is
    // up — `engineStarted` replays to a late subscriber, so a Home built
    // after the start still sees it.
    if (!ref.watch(engineStartedProvider).hasValue) {
      return const SizedBox.shrink();
    }

    return ref
        .watch(engineStatusProvider)
        .when(
          // Bootstrap card removed from Home (binaries live in Settings).
          // Only genuine engine errors and status messages surface here.
          loading: () => const SizedBox.shrink(),
          error: (err, _) {
            AppLogger.error('Engine status provider error', error: err);
            return _buildErrorPlaceholder(context, colorScheme, textTheme);
          },
          data: (status) {
            if (status.error != null) {
              AppLogger.error('Engine status reports error: ${status.error}');
              return _buildErrorPlaceholder(context, colorScheme, textTheme);
            }
            final message = status.statusMessage;
            if (message == null) return const SizedBox.shrink();
            return Container(
              width: double.infinity,
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
              decoration: BoxDecoration(
                color: colorScheme.tertiaryContainer,
                borderRadius: BorderRadius.circular(8),
              ),
              child: Semantics(
                label: 'Engine status: $message',
                child: Row(
                  children: [
                    Icon(
                      Icons.system_update,
                      size: 16,
                      color: colorScheme.onTertiaryContainer,
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(
                        message,
                        style: textTheme.labelSmall?.copyWith(
                          color: colorScheme.onTertiaryContainer,
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            );
          },
        );
  }

  Widget _buildErrorPlaceholder(
    BuildContext context,
    ColorScheme colorScheme,
    TextTheme textTheme,
  ) {
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.all(16),
      decoration: BoxDecoration(
        color: colorScheme.errorContainer.withAlpha(30),
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: colorScheme.error.withAlpha(80)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(Icons.error_outline, color: colorScheme.error, size: 20),
              const SizedBox(width: 12),
              Expanded(
                child: Text(
                  'Looks like something went wrong.',
                  style: textTheme.titleSmall?.copyWith(
                    color: colorScheme.onErrorContainer,
                    fontWeight: FontWeight.bold,
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: 12),
          Text(
            'The engine encountered an error. You can view diagnostics, get an AI-generated fix template, or report this on GitHub.',
            style: textTheme.bodySmall?.copyWith(
              color: colorScheme.onSurfaceVariant,
            ),
          ),
          const SizedBox(height: 12),
          OutlinedButton.icon(
            onPressed: () {
              AppLogger.info(
                'User clicked Open Log & Report button on error panel',
                tag: 'HomeScreen',
              );
              Navigator.of(context).push(
                MaterialPageRoute(builder: (_) => const LogViewerScreen()),
              );
            },
            icon: const Icon(Icons.bug_report_outlined, size: 16),
            label: const Text('Open Log & Report'),
            style: OutlinedButton.styleFrom(
              foregroundColor: colorScheme.error,
              side: BorderSide(color: colorScheme.error.withAlpha(120)),
              padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
              shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(8),
              ),
            ),
          ),
        ],
      ),
    );
  }
}

/// The interrupted-downloads card, scanned only when there is evidence to
/// scan for.
///
/// The scan is a Python call, so mounting this section used to start the
/// engine (through `ResumeNotifier`'s constructor, before #91). Now it either
/// sees a resumable `*.part` file in the download/cache folders (up to depth 4)
/// or an engine that is already up, and only then asks for the scan.
class _ResumeScanSection extends ConsumerStatefulWidget {
  const _ResumeScanSection();

  @override
  ConsumerState<_ResumeScanSection> createState() => _ResumeScanSectionState();
}

class _ResumeScanSectionState extends ConsumerState<_ResumeScanSection> {
  bool _requestedScan = false;
  final Set<String> _busyPaths = <String>{};

  /// Whether the download or cache folders hold at least one `*.part` file.
  ///
  /// This is the evidence that makes the card worth an engine start. Without
  /// it the card can only appear after something else started the engine —
  /// and for a user with an interrupted download, the card is how they
  /// resume, so waiting for them to start a *second* download first would
  /// quietly remove the feature. `null` until the probe finishes.
  bool? _hasPartialFiles;

  @override
  void initState() {
    super.initState();
    unawaited(_probeForPartialFiles());
  }

  Future<void> _probeForPartialFiles() async {
    final roots = <String>[];
    final dir = ref.read(settingsProvider).downloadPath;
    if (dir.isNotEmpty) roots.add(dir);
    try {
      roots.add((await getTemporaryDirectory()).path);
    } on Exception {
      // No platform channel (tests, unsupported host): probe what we have.
    }
    // Same two roots and depth bound (4 levels) as `resume.py`.
    final found = await hasPartialDlFiles(roots);
    if (!mounted) return;
    setState(() => _hasPartialFiles = found);
  }

  String _formatAge(int seconds) {
    if (seconds < 60) return '${seconds}s ago';
    final minutes = seconds ~/ 60;
    if (minutes < 60) return '${minutes}m ago';
    final hours = minutes ~/ 60;
    if (hours < 24) return '${hours}h ago';
    final days = hours ~/ 24;
    return '${days}d ago';
  }

  String _formatSize(int bytes) {
    final double mb = bytes / (1024 * 1024);
    if (mb > 1024) {
      return '${(mb / 1024).toStringAsFixed(1)} GB';
    }
    return '${mb.toStringAsFixed(1)} MB';
  }

  String _statusNotice(ResumeCandidate candidate, bool hasUrl) {
    if (candidate.expired) {
      return hasUrl
          ? 'Stream URLs may have expired. Retry fresh or delete local files.'
          : 'Stream URLs may have expired and no source link was saved. Delete local files to free space.';
    }
    if (candidate.exhausted) {
      return hasUrl
          ? 'Resume failed ${candidate.attempts} times. Retry fresh or delete local files.'
          : 'Resume failed ${candidate.attempts} times and no source link was saved. Delete local files to free space.';
    }
    return 'No source link was saved for this partial download. Delete local files to free space.';
  }

  Future<void> _handleDelete(ResumeCandidate candidate) async {
    if (_busyPaths.contains(candidate.filepath)) return;
    setState(() => _busyPaths.add(candidate.filepath));
    var deleted = false;
    try {
      AppLogger.info(
        'User deleted resume candidate: ${candidate.filename}',
        tag: 'HomeScreen',
      );
      deleted = await ref
          .read(resumeProvider.notifier)
          .deleteFileOnly(candidate);
    } finally {
      if (mounted) {
        setState(() => _busyPaths.remove(candidate.filepath));
      }
    }
    if (!deleted && mounted) {
      await showAppNotification(
        context,
        ref,
        message: 'Could not delete local partial files.',
        isError: true,
      );
    }
  }

  Future<void> _handleResume(ResumeCandidate candidate) async {
    if (_busyPaths.contains(candidate.filepath)) return;
    setState(() => _busyPaths.add(candidate.filepath));
    try {
      AppLogger.info(
        'User clicked resume candidate: ${candidate.filename}',
        tag: 'HomeScreen',
      );
      final url = await ref
          .read(resumeProvider.notifier)
          .resumeDownload(candidate);
      if (mounted && url != null) {
        ref.read(sharedUrlProvider.notifier).state = url;
      }
    } finally {
      if (mounted) {
        setState(() => _busyPaths.remove(candidate.filepath));
      }
    }
  }

  Future<void> _handleRetry(ResumeCandidate candidate, String sourceUrl) async {
    if (_busyPaths.contains(candidate.filepath)) return;
    setState(() => _busyPaths.add(candidate.filepath));
    var deleted = false;
    try {
      AppLogger.info(
        'User clicked retry candidate: ${candidate.filename}',
        tag: 'HomeScreen',
      );
      deleted = await ref
          .read(resumeProvider.notifier)
          .deleteFileOnly(candidate);
    } finally {
      if (mounted) {
        setState(() => _busyPaths.remove(candidate.filepath));
      }
    }
    if (!mounted) return;
    if (!deleted) {
      await showAppNotification(
        context,
        ref,
        message: 'Could not delete local partial files before retry.',
        isError: true,
      );
      return;
    }
    ref.read(sharedUrlProvider.notifier).state = sourceUrl;
  }

  @override
  Widget build(BuildContext context) {
    final started = ref.watch(engineStartedProvider).hasValue;
    if (!started && _hasPartialFiles != true) return const SizedBox.shrink();
    if (!_requestedScan) {
      _requestedScan = true;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted) return;
        ref.read(resumeProvider.notifier).scanIfNeeded();
      });
    }

    final resumeNotifier = ref.read(resumeProvider.notifier);
    final resumeState = ref.watch(resumeProvider);
    final colorScheme = Theme.of(context).colorScheme;
    final textTheme = Theme.of(context).textTheme;

    return resumeState.when(
      data: (candidates) {
        if (candidates.isEmpty) return const SizedBox.shrink();

        return Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const SizedBox(height: 24),
            Row(
              children: [
                Flexible(
                  child: Text(
                    'Interrupted downloads',
                    style: textTheme.titleSmall?.copyWith(
                      color: colorScheme.onSurface,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ),
                if (resumeNotifier.isTruncated &&
                    resumeNotifier.totalFound > candidates.length) ...[
                  const SizedBox(width: 8),
                  Flexible(
                    child: Text(
                      'Showing ${candidates.length} of ${resumeNotifier.totalFound}',
                      overflow: TextOverflow.ellipsis,
                      style: textTheme.labelSmall?.copyWith(
                        color: colorScheme.onSurfaceVariant,
                      ),
                    ),
                  ),
                ],
              ],
            ),
            const SizedBox(height: 8),
            ...candidates.map((candidate) {
              final sourceUrl = candidate.likelyUrl?.trim();
              final hasUrl = sourceUrl != null && sourceUrl.isNotEmpty;
              final blocked = candidate.expired || candidate.exhausted;
              final isBusy = _busyPaths.contains(candidate.filepath);
              final showNotice = blocked || !hasUrl;
              return Container(
                margin: const EdgeInsets.only(bottom: 12),
                padding: const EdgeInsets.all(16),
                decoration: BoxDecoration(
                  color: colorScheme.surfaceContainerLowest,
                  borderRadius: BorderRadius.circular(12),
                  border: Border.all(
                    color: colorScheme.outlineVariant.withValues(alpha: 0.3),
                  ),
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Semantics(
                          label: candidate.expired
                              ? 'Expired'
                              : (candidate.exhausted
                                    ? 'Attempts exhausted'
                                    : 'Interrupted'),
                          child: Icon(
                            Icons.warning_amber_rounded,
                            color: blocked
                                ? colorScheme.error
                                : colorScheme.secondary,
                            size: 24,
                          ),
                        ),
                        const SizedBox(width: 12),
                        Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text(
                                candidate.filename,
                                style: textTheme.bodyMedium?.copyWith(
                                  fontWeight: FontWeight.bold,
                                ),
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                              ),
                              const SizedBox(height: 4),
                              Text(
                                '${_formatSize(candidate.sizeBytes)} · ${_formatAge(candidate.ageSeconds)}',
                                style: textTheme.labelSmall?.copyWith(
                                  color: colorScheme.onSurfaceVariant,
                                ),
                              ),
                            ],
                          ),
                        ),
                      ],
                    ),
                    if (showNotice) ...[
                      const SizedBox(height: 12),
                      Container(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 12,
                          vertical: 8,
                        ),
                        decoration: BoxDecoration(
                          color: colorScheme.errorContainer.withValues(
                            alpha: 0.1,
                          ),
                          borderRadius: BorderRadius.circular(8),
                          border: Border.all(
                            color: colorScheme.error.withValues(alpha: 0.2),
                          ),
                        ),
                        child: Row(
                          children: [
                            Semantics(
                              label: candidate.expired
                                  ? 'Expired'
                                  : (candidate.exhausted
                                        ? 'Attempts exhausted'
                                        : 'Missing source link'),
                              child: Icon(
                                Icons.timer_off_outlined,
                                color: colorScheme.error,
                                size: 16,
                              ),
                            ),
                            const SizedBox(width: 8),
                            Expanded(
                              child: Text(
                                _statusNotice(candidate, hasUrl),
                                style: textTheme.labelSmall?.copyWith(
                                  color: colorScheme.onErrorContainer,
                                  fontWeight: FontWeight.w500,
                                ),
                              ),
                            ),
                          ],
                        ),
                      ),
                    ],
                    const SizedBox(height: 16),
                    Row(
                      mainAxisAlignment: MainAxisAlignment.end,
                      children: [
                        TextButton(
                          onPressed: isBusy
                              ? null
                              : () => _handleDelete(candidate),
                          style: TextButton.styleFrom(
                            foregroundColor: colorScheme.outline,
                          ),
                          child: const Text('Delete'),
                        ),
                        if (hasUrl) ...[
                          const SizedBox(width: 8),
                          if (!blocked)
                            ElevatedButton(
                              onPressed: isBusy
                                  ? null
                                  : () => _handleResume(candidate),
                              style: ElevatedButton.styleFrom(
                                backgroundColor: colorScheme.primary,
                                foregroundColor: colorScheme.onPrimary,
                                shape: RoundedRectangleBorder(
                                  borderRadius: BorderRadius.circular(8),
                                ),
                              ),
                              child: const Text('Resume'),
                            )
                          else
                            OutlinedButton(
                              onPressed: isBusy
                                  ? null
                                  : () => _handleRetry(candidate, sourceUrl),
                              style: OutlinedButton.styleFrom(
                                foregroundColor: colorScheme.primary,
                                side: BorderSide(color: colorScheme.primary),
                                shape: RoundedRectangleBorder(
                                  borderRadius: BorderRadius.circular(8),
                                ),
                              ),
                              child: const Text('Retry'),
                            ),
                        ],
                      ],
                    ),
                  ],
                ),
              );
            }),
          ],
        );
      },
      loading: () => const SizedBox.shrink(),
      error: (_, _) => const SizedBox.shrink(),
    );
  }
}

String _deriveSiteName(String url) {
  final uri = Uri.tryParse(url);
  if (uri == null) return 'Unknown';
  final host = uri.host.replaceFirst('www.', '');
  if (host.contains('youtube') || host.contains('youtu.be')) return 'YouTube';
  if (host.contains('twitter') || host.contains('x.com')) return 'Twitter';
  if (host.contains('instagram')) return 'Instagram';
  if (host.contains('twitch')) return 'Twitch';
  if (host.contains('bilibili')) return 'Bilibili';
  return host.split('.').first;
}

String _deriveLoginUrl(String url) {
  final uri = Uri.tryParse(url);
  if (uri == null) return url;
  final host = uri.host.replaceFirst('www.', '');
  if (host.contains('youtube') || host.contains('youtu.be')) {
    return 'https://accounts.google.com';
  }
  if (host.contains('twitter') || host.contains('x.com')) {
    return 'https://twitter.com/login';
  }
  if (host.contains('instagram')) {
    return 'https://www.instagram.com/accounts/login/';
  }
  if (host.contains('twitch')) {
    return 'https://www.twitch.tv/login';
  }
  if (host.contains('bilibili')) {
    return 'https://passport.bilibili.com/login';
  }
  return 'https://${uri.host}/login';
}
