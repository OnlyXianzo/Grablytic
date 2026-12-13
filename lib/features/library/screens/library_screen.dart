import 'dart:io';
import 'package:flutter/material.dart';
import '../../../core/utils/notification_helper.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import '../../../core/theme/text_styles.dart';
import '../../../core/theme/app_theme.dart';
import '../../../core/utils/trust_boundary.dart';
import '../../../features/home/screens/media_preview_screen.dart';
import '../../../features/home/widgets/download_overflow_menu.dart';
import '../../../providers/download_provider.dart';
import '../../../providers/playlist_provider.dart';
import '../../../providers/settings_provider.dart';
import '../../../providers/download_history_provider.dart';
import '../widgets/recent_downloads_card.dart';
import 'download_history_screen.dart';
import 'playlist_details_screen.dart';

class LibraryScreen extends ConsumerStatefulWidget {
  const LibraryScreen({super.key, this.historyRequest = 0});

  final int historyRequest;

  @override
  ConsumerState<LibraryScreen> createState() => _LibraryScreenState();
}

class _LibraryScreenState extends ConsumerState<LibraryScreen>
    with SingleTickerProviderStateMixin {
  late TabController _tabController;

  /// Local Videos-tab filters (presentation only — no provider changes):
  /// free-text query matched against row titles, plus status chip filter.
  /// 'all' | 'completed' | 'failed' | 'progress'(=pending).
  String _searchQuery = '';
  String _statusFilter = 'all';
  final _searchController = TextEditingController();

  @override
  void initState() {
    super.initState();
    _tabController = TabController(
      length: 3,
      vsync: this,
      initialIndex: widget.historyRequest == 0 ? 0 : 2,
    );
    _tabController.addListener(() {
      setState(() {}); // Rebuild to show/hide FAB based on active tab
    });
  }

  @override
  void didUpdateWidget(covariant LibraryScreen oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.historyRequest != oldWidget.historyRequest) {
      _tabController.animateTo(2);
    }
  }

  @override
  void dispose() {
    _tabController.dispose();
    _searchController.dispose();
    super.dispose();
  }

  void _showCreatePlaylistDialog(
    BuildContext context,
    WidgetRef ref,
    ColorScheme colorScheme,
    TextTheme textTheme,
  ) {
    final controller = TextEditingController();
    showDialog(
      context: context,
      builder: (ctx) => AlertDialog(
        backgroundColor: colorScheme.surfaceContainerLowest,
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
        title: Text('New Playlist', style: textTheme.titleMedium),
        content: TextField(
          controller: controller,
          autofocus: true,
          decoration: const InputDecoration(
            hintText: 'Enter playlist name...',
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: const Text('Cancel'),
          ),
          ElevatedButton(
            onPressed: () {
              final name = controller.text.trim();
              if (name.isNotEmpty) {
                ref.read(playlistProvider.notifier).createPlaylist(name);
                Navigator.pop(ctx);
              }
            },
            child: const Text('Create'),
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    // Loop-3 O(1) rebuilds: structural sections only. Progress ticks no
    // longer rebuild this screen; rows watch their own item by id.
    final sections = ref.watch(downloadSectionsProvider);
    final playlists = ref.watch(playlistProvider);
    final settings = ref.watch(settingsProvider);
    final colorScheme = Theme.of(context).colorScheme;
    final textTheme = Theme.of(context).textTheme;

    return Scaffold(
      floatingActionButton: AnimatedBuilder(
        animation: _tabController.animation!,
        builder: (context, child) {
          final tabProgress = _tabController.animation!.value;
          final scale =
              (1.0 - (tabProgress - 1.0).abs()).clamp(0.0, 1.0).toDouble();
          return Visibility(
            visible: scale > 0.05,
            child: Transform.scale(
              scale: scale,
              child: child,
            ),
          );
        },
        child: FloatingActionButton.extended(
          onPressed: () =>
              _showCreatePlaylistDialog(context, ref, colorScheme, textTheme),
          backgroundColor: colorScheme.primary,
          foregroundColor: colorScheme.onPrimary,
          icon: const Icon(Icons.playlist_add),
          label: const Text('New Playlist'),
        ),
      ),
      body: SafeArea(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            // Header
            Padding(
              padding: const EdgeInsets.fromLTRB(20, 16, 20, 0),
              child: Row(
                children: [
                  Text(
                    'Library',
                    style: textTheme.headlineSmall?.copyWith(
                      color: colorScheme.onSurface,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                  const Spacer(),
                  IconButton(
                    onPressed: () => ref.read(settingsProvider.notifier).setUseGridView(!settings.useGridView),
                    icon: Icon(settings.useGridView ? Icons.view_list : Icons.grid_view),
                    tooltip: settings.useGridView ? 'List view' : 'Grid view',
                  ),
                ],
              ),
            ),
            // Old-style underline tabs (user feedback: revert pill SegTabs).
            Padding(
              padding: const EdgeInsets.fromLTRB(20, 16, 20, 0),
              child: TabBar(
                controller: _tabController,
                labelColor: colorScheme.primary,
                unselectedLabelColor: colorScheme.onSurfaceVariant,
                indicatorColor: colorScheme.primary,
                indicatorWeight: 3,
                dividerColor: colorScheme.outlineVariant.withValues(alpha: 0.3),
                labelStyle: textTheme.titleMedium?.copyWith(
                  fontWeight: FontWeight.w600,
                ),
                unselectedLabelStyle: textTheme.titleMedium,
                tabs: const [
                  Tab(text: 'Videos'),
                  Tab(text: 'Playlists'),
                  Tab(text: 'History'),
                ],
                onTap: (index) => _tabController.animateTo(index),
              ),
            ),
            // Content
            // Videos-tab filter bar (search + status chips, mockup `.search`
            // + `.chip`): local state only, filters the real section lists.
            if (_tabController.index == 0)
              _buildVideosFilter(colorScheme, textTheme),
            Expanded(
              child: TabBarView(
                controller: _tabController,
                children: [
                  _buildLibraryContent(
                    sections,
                    colorScheme,
                    textTheme,
                    settings.useGridView,
                    _searchQuery,
                    _statusFilter,
                  ),
                  _buildPlaylistsTab(playlists, colorScheme, textTheme, settings.useGridView),
                  DownloadHistoryScreen(useGridView: settings.useGridView),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }

  /// Videos-tab search + status chips (unified with History style).
  Widget _buildVideosFilter(ColorScheme colorScheme, TextTheme textTheme) {
    const chips = [
      ('all', 'All'),
      ('completed', 'Completed'),
      ('failed', 'Failed'),
      ('progress', 'In Progress'),
    ];
    return Padding(
      padding: const EdgeInsets.fromLTRB(20, 12, 20, 0),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Semantics(
            label: 'Search videos',
            child: TextField(
              controller: _searchController,
              style: textTheme.bodyMedium,
              decoration: InputDecoration(
                hintText: 'Search by title or URL...',
                prefixIcon: const Icon(Icons.search, size: 20),
                suffixIcon: _searchQuery.isEmpty
                    ? null
                    : IconButton(
                        tooltip: 'Clear search',
                        icon: const Icon(Icons.clear, size: 18),
                        onPressed: () {
                          _searchController.clear();
                          setState(() => _searchQuery = '');
                        },
                      ),
                filled: true,
                fillColor: colorScheme.surfaceContainerLow,
                border: OutlineInputBorder(
                  borderRadius: BorderRadius.circular(12),
                  borderSide: BorderSide.none,
                ),
                contentPadding: const EdgeInsets.symmetric(
                  horizontal: 16,
                  vertical: 12,
                ),
              ),
              onChanged: (v) =>
                  setState(() => _searchQuery = v.trim().toLowerCase()),
            ),
          ),
          const SizedBox(height: 8),
          SingleChildScrollView(
            scrollDirection: Axis.horizontal,
            child: Row(
              children: [
                for (final (value, label) in chips)
                  Padding(
                    padding: const EdgeInsets.only(right: 8),
                    child: _VideosFilterChip(
                      label: label,
                      selected: _statusFilter == value,
                      colorScheme: colorScheme,
                      textTheme: textTheme,
                      onSelected: () =>
                          setState(() => _statusFilter = value),
                    ),
                  ),
                // Trailing breathing room so the last chip ("In Progress")
                // never sits half-clipped at the scroll edge on-device.
                const SizedBox(width: 12),
              ],
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildLibraryContent(
    DownloadSections sections,
    ColorScheme colorScheme,
    TextTheme textTheme,
    bool useGridView,
    String query,
    String statusFilter,
  ) {
    // Chips pick real sections: progress=pending (mockup "In progress").
    final showPending = statusFilter == 'all' || statusFilter == 'progress';
    final showFailed = statusFilter == 'all' || statusFilter == 'failed';
    final showCompleted =
        statusFilter == 'all' || statusFilter == 'completed';
    final pending = showPending ? sections.pendingIds : const <String>[];
    final failed = showFailed ? sections.failedIds : const <String>[];
    final history = showCompleted
        ? ref.watch(recentDownloadsProvider(query)).valueOrNull
        : null;
    final recentIds = history?.map((record) => record.id).toSet() ?? const <String>{};
    final completed = showCompleted
        ? sections.completedIds.where((id) => !recentIds.contains(id)).toList()
        : const <String>[];
    final recent = showCompleted
        ? RecentDownloadsCard(
            query: query,
            onSeeAll: () {
              ref.read(downloadHistorySearchProvider.notifier).state = query;
              ref.read(downloadHistoryStatusFilterProvider.notifier).state =
                  'completed';
              _tabController.animateTo(2);
            },
          )
        : null;

    if (recent == null && pending.isEmpty && failed.isEmpty) {
      return const Center(child: Text('No downloads match this filter.'));
    }

    return AnimatedSwitcher(
      duration: const Duration(milliseconds: 300),
      child: useGridView
          ? _buildGridView(
              completed,
              pending,
              failed,
              colorScheme,
              textTheme,
              query,
              recent,
            )
          : _buildListView(
              completed,
              pending,
              failed,
              colorScheme,
              textTheme,
              query,
              recent,
            ),
    );
  }

  Widget _buildListView(
    List<String> completed,
    List<String> pending,
    List<String> failed,
    ColorScheme colorScheme,
    TextTheme textTheme,
    String query,
    Widget? recent,
  ) {
    // Lazily-built slivers: the old eager ListView(children:) constructed
    // every row (thumbnails, progress painters) on each frame — visible
    // stutter past ~20 items. Builders + a deeper cache keep scrolling flat.
    Widget sectionHeader(String label, Color color) => SliverToBoxAdapter(
          child: Padding(
            padding: const EdgeInsets.fromLTRB(20, 0, 20, 12),
            child: Row(
              children: [
                Container(
                  width: 3,
                  height: 12,
                  decoration: BoxDecoration(
                    color: color,
                    borderRadius: BorderRadius.circular(2),
                  ),
                ),
                const SizedBox(width: 8),
                Text(
                  label,
                  style: textTheme.titleSmall?.copyWith(
                    color: colorScheme.onSurface,
                    fontWeight: FontWeight.w600,
                    letterSpacing: 0,
                  ),
                ),
              ],
            ),
          ),
        );

    return CustomScrollView(
      key: const ValueKey('list'),
      scrollCacheExtent: ScrollCacheExtent.pixels(600),
      slivers: [
        const SliverToBoxAdapter(child: SizedBox(height: GrablyticSpacing.lg)),
        if (recent != null)
          SliverPadding(
            padding: EdgeInsets.fromLTRB(
              GrablyticSpacing.pageInset(context),
              0,
              GrablyticSpacing.pageInset(context),
              GrablyticSpacing.lg,
            ),
            sliver: SliverToBoxAdapter(child: recent),
          ),

        if (pending.isNotEmpty) ...[
          sectionHeader('Pending downloads', colorScheme.primary),
          SliverList.builder(
            itemCount: pending.length,
            itemBuilder: (context, i) => Padding(
              padding: const EdgeInsets.fromLTRB(20, 0, 20, 12),
              child: _LibraryItem(
                id: pending[i],
                colorScheme: colorScheme,
                isDownloading: true,
                query: query,
              ),
            ),
          ),
          const SliverToBoxAdapter(child: SizedBox(height: 20)),
        ],
        if (failed.isNotEmpty) ...[
          sectionHeader('Failed downloads', colorScheme.error),
          SliverList.builder(
            itemCount: failed.length,
            itemBuilder: (context, i) => Padding(
              padding: const EdgeInsets.fromLTRB(20, 0, 20, 12),
              child: _LibraryItem(
                id: failed[i],
                colorScheme: colorScheme,
                isError: true,
                query: query,
              ),
            ),
          ),
          const SliverToBoxAdapter(child: SizedBox(height: 20)),
        ],
        if (completed.isNotEmpty) ...[
          sectionHeader('Downloaded', colorScheme.primary),
          SliverList.builder(
            itemCount: completed.length,
            itemBuilder: (context, i) => Padding(
              padding: const EdgeInsets.fromLTRB(20, 0, 20, 12),
              child: _LibraryItem(
                id: completed[i],
                colorScheme: colorScheme,
                isDownloading: false,
                query: query,
              ),
            ),
          ),
        ],
        const SliverToBoxAdapter(child: SizedBox(height: 100)),
      ],
    );
  }

  Widget _buildGridView(
    List<String> completed,
    List<String> pending,
    List<String> failed,
    ColorScheme colorScheme,
    TextTheme textTheme,
    String query,
    Widget? recent,
  ) {
    final all = [...pending, ...failed, ...completed];
    // Flags recovered from section ranges (same partition as _buildListView).
    bool rangeIsDownloading(int i) => i < pending.length;
    bool rangeIsError(int i) =>
        i >= pending.length && i < pending.length + failed.length;
    return CustomScrollView(
      key: const ValueKey('grid'),
      slivers: [
        const SliverToBoxAdapter(child: SizedBox(height: GrablyticSpacing.lg)),
        if (recent != null)
          SliverPadding(
            padding: EdgeInsets.fromLTRB(
              GrablyticSpacing.pageInset(context),
              0,
              GrablyticSpacing.pageInset(context),
              GrablyticSpacing.lg,
            ),
            sliver: SliverToBoxAdapter(child: recent),
          ),
        SliverPadding(
          padding: const EdgeInsets.fromLTRB(16, 0, 16, 100),
          sliver: SliverGrid.builder(
            gridDelegate: const SliverGridDelegateWithFixedCrossAxisCount(
              crossAxisCount: 2,
              mainAxisSpacing: 12,
              crossAxisSpacing: 12,
              childAspectRatio: 0.7,
            ),
            itemCount: all.length,
            itemBuilder: (context, index) => _LibraryGridCard(
              id: all[index],
              colorScheme: colorScheme,
              textTheme: textTheme,
              isDownloading: rangeIsDownloading(index),
              isError: rangeIsError(index),
              query: query,
            ),
          ),
        ),
      ],
    );
  }

  Widget _buildPlaylistsTab(
    List<Playlist> playlists,
    ColorScheme colorScheme,
    TextTheme textTheme, [
    bool useGridView = false,
  ]) {
    if (playlists.isEmpty) {
      return Center(
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 32),
          child: Column(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              Container(
                width: 72,
                height: 72,
                decoration: BoxDecoration(
                  shape: BoxShape.circle,
                  color: colorScheme.primary.withValues(alpha: 0.08),
                ),
                child: Semantics(
                  label: 'No playlists',
                  child: Icon(
                    Icons.playlist_add,
                    size: 36,
                    color: colorScheme.primary.withValues(alpha: 0.7),
                  ),
                ),
              ),
              const SizedBox(height: 16),
              Text(
                'No playlists yet',
                style: textTheme.titleMedium?.copyWith(
                  fontWeight: FontWeight.w600,
                  color: colorScheme.onSurface,
                ),
              ),
              const SizedBox(height: 6),
              Text(
                'Group your favorite downloads into custom playlists for easy playback.',
                textAlign: TextAlign.center,
                style: textTheme.bodyMedium?.copyWith(
                  color: colorScheme.onSurfaceVariant,
                ),
              ),
              const SizedBox(height: 20),
              ElevatedButton.icon(
                onPressed: () => _showCreatePlaylistDialog(context, ref, colorScheme, textTheme),
                style: ElevatedButton.styleFrom(
                  backgroundColor: colorScheme.primary,
                  foregroundColor: colorScheme.onPrimary,
                  shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(12),
                  ),
                ),
                icon: const Icon(Icons.add, size: 18),
                label: const Text('Create Playlist'),
              ),
            ],
          ),
        ),
      );
    }

    if (useGridView) {
      return GridView.builder(
        key: const ValueKey('playlists-grid'),
        padding: const EdgeInsets.fromLTRB(16, 16, 16, 100),
        gridDelegate: const SliverGridDelegateWithFixedCrossAxisCount(
          crossAxisCount: 2,
          mainAxisSpacing: 12,
          crossAxisSpacing: 12,
          childAspectRatio: 0.85,
        ),
        itemCount: playlists.length,
        itemBuilder: (context, index) {
          final playlist = playlists[index];
          return Card(
            margin: EdgeInsets.zero,
            elevation: 0,
            color: colorScheme.surfaceContainerLow,
            shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(14),
              side: BorderSide(
                color: colorScheme.outlineVariant.withValues(alpha: 0.25),
              ),
            ),
            child: InkWell(
              borderRadius: BorderRadius.circular(14),
              onTap: () {
                Navigator.of(context).push(
                  MaterialPageRoute(
                    builder: (_) =>
                        PlaylistDetailsScreen(playlistId: playlist.id),
                  ),
                );
              },
              child: Padding(
                padding: const EdgeInsets.all(16),
                child: Column(
                  mainAxisAlignment: MainAxisAlignment.center,
                  children: [
                    CircleAvatar(
                      backgroundColor:
                          colorScheme.primary.withValues(alpha: 0.1),
                      child:
                          Icon(Icons.playlist_play, color: colorScheme.primary),
                    ),
                    const SizedBox(height: 12),
                    Text(
                      playlist.name,
                      style: textTheme.bodyLarge
                          ?.copyWith(fontWeight: FontWeight.bold),
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      textAlign: TextAlign.center,
                    ),
                    const SizedBox(height: 4),
                    Text(
                      '${playlist.downloadIds.length} items',
                      style: textTheme.labelSmall?.copyWith(
                        color: colorScheme.onSurfaceVariant,
                        fontFeatures: const [FontFeature.tabularFigures()],
                      ),
                    ),
                    const SizedBox(height: 8),
                    Semantics(
                      label: 'Open playlist',
                      child: const Icon(Icons.chevron_right),
                    ),
                  ],
                ),
              ),
            ),
          );
        },
      );
    }

    return ListView.builder(
      padding: const EdgeInsets.fromLTRB(20, 16, 20, 100),
      itemCount: playlists.length,
      itemBuilder: (context, index) {
        final playlist = playlists[index];
        return Card(
          margin: const EdgeInsets.only(bottom: 12),
          elevation: 0,
          color: colorScheme.surfaceContainerLow,
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(14),
            side: BorderSide(
              color: colorScheme.outlineVariant.withValues(alpha: 0.25),
            ),
          ),
          child: ListTile(
            contentPadding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
            leading: CircleAvatar(
              backgroundColor: colorScheme.primary.withValues(alpha: 0.1),
              child: Icon(Icons.playlist_play, color: colorScheme.primary),
            ),
            title: Text(
              playlist.name,
              style: textTheme.bodyLarge?.copyWith(fontWeight: FontWeight.bold),
            ),
            subtitle: Padding(
              padding: const EdgeInsets.only(top: 4.0),
              child: Text(
                '${playlist.downloadIds.length} items',
                style: textTheme.labelSmall?.copyWith(
                  color: colorScheme.onSurfaceVariant,
                  fontFeatures: const [FontFeature.tabularFigures()],
                ),
              ),
            ),
            trailing: Semantics(
              label: 'Open playlist',
              child: const Icon(Icons.chevron_right),
            ),
            onTap: () {
              Navigator.of(context).push(
                MaterialPageRoute(
                  builder: (_) => PlaylistDetailsScreen(playlistId: playlist.id),
                ),
              );
            },
          ),
        );
      },
    );
  }
}

class _ThumbnailImage extends StatelessWidget {
  final String? url;
  final Widget fallback;

  const _ThumbnailImage({
    required this.url,
    required this.fallback,
  });

  @override
  Widget build(BuildContext context) {
    if (url == null || url!.trim().isEmpty) return fallback;
    final trimmed = url!.trim();
    // Decode at ~2x the on-screen thumbnail size instead of full
    // resolution: full-size decodes on scroll were the main scroll-jank
    // source in long libraries. RepaintBoundary keeps progress animations
    // elsewhere from repainting settled images.
    const cacheW = 360;
    if (trimmed.startsWith('http://') || trimmed.startsWith('https://')) {
      return RepaintBoundary(
        child: Image.network(
          trimmed,
          fit: BoxFit.cover,
          width: double.infinity,
          height: double.infinity,
          cacheWidth: cacheW,
          errorBuilder: (context, error, stackTrace) => fallback,
        ),
      );
    }
    final rawPath = trimmed.startsWith('file://') ? trimmed.substring(7) : trimmed;
    // Trust boundary: only absolute engine-sanctioned paths reach the
    // image decoder; anything else falls back instead of probing it.
    final path = sanitizeEngineFilePath(rawPath);
    if (path == null) return fallback;
    final file = File(path);
    if (!file.existsSync()) {
      return fallback;
    }
    return RepaintBoundary(
      child: Image.file(
        file,
        fit: BoxFit.cover,
        width: double.infinity,
        height: double.infinity,
        cacheWidth: cacheW,
        errorBuilder: (context, error, stackTrace) => fallback,
      ),
    );
  }
}

class _LibraryGridCard extends ConsumerWidget {
  final String id;
  final ColorScheme colorScheme;
  final TextTheme textTheme;
  final bool isDownloading;
  final bool isError;

  /// Free-text filter (lowercased); rows whose title doesn't match hide.
  final String query;

  const _LibraryGridCard({
    required this.id,
    required this.colorScheme,
    required this.textTheme,
    this.isDownloading = false,
    this.isError = false,
    this.query = '',
  });

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    // Own-item subscription (Loop-3): rebuilds only when this item changes.
    final item = ref.watch(downloadItemProvider(id));
    if (item == null) return const SizedBox.shrink();
    if (query.isNotEmpty &&
        !item.title.toLowerCase().contains(query)) {
      return const SizedBox.shrink();
    }
    final label = isError
        ? '${item.title}, failed'
        : '${item.title}, ${isDownloading ? item.status : 'completed'}';

    return Semantics(
      label: label,
      child: Card(
        elevation: 0,
        color: colorScheme.surfaceContainerLow,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(14),
          side: BorderSide(
            color: isError
                ? colorScheme.error.withValues(alpha: 0.4)
                : colorScheme.outlineVariant.withValues(alpha: 0.3),
          ),
        ),
        clipBehavior: Clip.antiAlias,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Expanded(
              child: Container(
                width: double.infinity,
                color: isError
                    ? colorScheme.errorContainer.withValues(alpha: 0.2)
                    : colorScheme.surfaceContainerHigh,
                child: Stack(
                  fit: StackFit.expand,
                  children: [
                    _ThumbnailImage(
                      // Local sidecar first (offline/privacy-first), remote
                      // URL as fallback. _ThumbnailImage already handles
                      // both + missing-file fallback (task 03).
                      url: item.thumbnailPath ?? item.thumbnailUrl,
                      fallback: Center(
                        child: isError
                            ? Icon(
                                Icons.error_outline,
                                size: 40,
                                color: colorScheme.error,
                              )
                            : Icon(
                                Icons.movie_outlined,
                                size: 40,
                                color: colorScheme.onSurfaceVariant.withValues(alpha: 0.6),
                              ),
                      ),
                    ),
                    if (isDownloading)
                      Container(
                        color: Colors.black.withValues(alpha: 0.45),
                        child: Center(
                          child: SizedBox(
                            width: 40,
                            height: 40,
                            child: Stack(
                              alignment: Alignment.center,
                              children: [
                                CircularProgressIndicator(
                                  value: item.progress,
                                  strokeWidth: 3,
                                  color: colorScheme.primary,
                                  backgroundColor: colorScheme.surfaceContainerHighest,
                                ),
                                Text(
                                  '${(item.progress * 100).toInt()}%',
                                  style: textTheme.mono.copyWith(
                                    color: colorScheme.primary,
                                    fontSize: 12,
                                    fontWeight: FontWeight.bold,
                                    fontFeatures: const [FontFeature.tabularFigures()],
                                  ),
                                ),
                              ],
                            ),
                          ),
                        ),
                      ),
                    if (isError && item.thumbnailUrl != null && item.thumbnailUrl!.trim().isNotEmpty)
                      Container(
                        color: colorScheme.errorContainer.withValues(alpha: 0.4),
                        child: Center(
                          child: Icon(
                            Icons.error_outline,
                            size: 40,
                            color: colorScheme.error,
                          ),
                        ),
                      ),
                  ],
                ),
              ),
            ),
            Padding(
              padding: const EdgeInsets.fromLTRB(12, 10, 12, 12),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    item.title,
                    style: textTheme.bodyMedium?.copyWith(
                      fontWeight: FontWeight.w600,
                    ),
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                  ),
                  const SizedBox(height: 6),
                  if (isError) ...[
                    Row(
                      children: [
                        Container(
                          padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                          decoration: BoxDecoration(
                            color: colorScheme.errorContainer,
                            borderRadius: BorderRadius.circular(4),
                          ),
                          child: Text(
                            'Failed',
                            style: textTheme.labelSmall?.copyWith(
                              fontSize: 10,
                              fontWeight: FontWeight.bold,
                              color: colorScheme.onErrorContainer,
                            ),
                          ),
                        ),
                        const Spacer(),
                        Semantics(
                          label: 'Retry download',
                          child: IconButton(
                            icon: Icon(
                              Icons.refresh,
                              size: 18,
                              color: colorScheme.error,
                            ),
                            onPressed: () {
                              ref.read(downloadProvider.notifier).retryDownload(item.id);
                            },
                            visualDensity: VisualDensity.compact,
                            tooltip: 'Retry',
                            padding: EdgeInsets.zero,
                            constraints: const BoxConstraints(),
                          ),
                        ),
                      ],
                    ),
                    if (item.errorMessage != null) ...[
                      const SizedBox(height: 4),
                      Text(
                        item.errorMessage!,
                        style: textTheme.mono.copyWith(
                          fontSize: 10,
                          color: colorScheme.error,
                        ),
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                      ),
                    ],
                  ] else if (isDownloading) ...[
                    Row(
                      children: [
                        Flexible(
                          child: Container(
                            padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                            decoration: BoxDecoration(
                              color: colorScheme.primaryContainer,
                              borderRadius: BorderRadius.circular(4),
                            ),
                            child: Text(
                              item.stageLabel != null
                                  ? item.stageLabel!
                                  : (item.totalBytes > 0
                                      ? '${_formatBytes(item.downloadedBytes)} / ${_formatBytes(item.totalBytes)}'
                                      : '${(item.progress * 100).toInt()}% downloading'),
                              style: textTheme.mono.copyWith(
                                fontSize: 10,
                                color: colorScheme.onPrimaryContainer,
                                fontFeatures: const [FontFeature.tabularFigures()],
                              ),
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                            ),
                          ),
                        ),
                      ],
                    ),
                  ] else ...[
                    Row(
                      children: [
                        Container(
                          padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                          decoration: BoxDecoration(
                            color: colorScheme.primaryContainer,
                            borderRadius: BorderRadius.circular(4),
                          ),
                          child: Text(
                            item.fileSize ?? 'Completed',
                            style: textTheme.mono.copyWith(
                              fontSize: 10,
                              color: colorScheme.onPrimaryContainer,
                              fontFeatures: const [FontFeature.tabularFigures()],
                            ),
                          ),
                        ),
                      ],
                    ),
                  ],
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _LibraryItem extends ConsumerWidget {
  final String id;
  final ColorScheme colorScheme;
  final bool isDownloading;
  final bool isError;

  /// Free-text filter (lowercased); rows whose title doesn't match hide.
  final String query;

  const _LibraryItem({
    required this.id,
    required this.colorScheme,
    this.isDownloading = false,
    this.isError = false,
    this.query = '',
  });

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    // Own-item subscription (Loop-3): rebuilds only when this item changes.
    final item = ref.watch(downloadItemProvider(id));
    if (item == null) return const SizedBox.shrink();
    if (query.isNotEmpty &&
        !item.title.toLowerCase().contains(query)) {
      return const SizedBox.shrink();
    }
    final textTheme = Theme.of(context).textTheme;

    final label = isError
        ? '${item.title}, failed'
        : '${item.title}, ${isDownloading ? 'downloading' : 'completed'}';

    return Semantics(
      label: label,
      child: Padding(
        padding: const EdgeInsets.only(bottom: 16),
        child: Row(
          crossAxisAlignment: (isDownloading || isError)
              ? CrossAxisAlignment.center
              : CrossAxisAlignment.start,
          children: [
            Container(
              width: 92,
              height: 68,
              clipBehavior: Clip.antiAlias,
              decoration: BoxDecoration(
                color: isError
                    ? colorScheme.errorContainer.withValues(alpha: 0.2)
                    : colorScheme.surfaceContainerHigh,
                borderRadius: BorderRadius.circular(14),
                border: isError
                    ? Border.all(
                        color: colorScheme.error.withValues(alpha: 0.3),
                      )
                    : null,
              ),
              child: Stack(
                fit: StackFit.expand,
                children: [
                  _ThumbnailImage(
                    // Local sidecar first (offline/privacy-first), remote
                    // URL as fallback (task 03).
                    url: item.thumbnailPath ?? item.thumbnailUrl,
                    fallback: Center(
                      child: isDownloading
                          ? const SizedBox.shrink()
                          : isError
                              ? Semantics(
                                  label: 'Failed',
                                  child: Icon(
                                    Icons.error_outline,
                                    color: colorScheme.error,
                                    size: 32,
                                  ),
                                )
                              : Semantics(
                                  label: 'Completed',
                                  child: Icon(
                                    Icons.image_outlined,
                                    color: colorScheme.outline.withValues(alpha: 0.4),
                                    size: 32,
                                  ),
                                ),
                    ),
                  ),
                  if (isDownloading)
                    Container(
                      color: item.thumbnailUrl != null && item.thumbnailUrl!.trim().isNotEmpty
                          ? Colors.black.withValues(alpha: 0.35)
                          : Colors.transparent,
                      child: Center(
                        child: Container(
                          width: 32,
                          height: 32,
                          decoration: BoxDecoration(
                            shape: BoxShape.circle,
                            color: colorScheme.primary.withValues(alpha: 0.2),
                          ),
                          child: Semantics(
                            label: 'Downloading',
                            child: Icon(
                              Icons.downloading,
                              color: colorScheme.primary,
                              size: 20,
                            ),
                          ),
                        ),
                      ),
                    ),
                  if (isError && item.thumbnailUrl != null && item.thumbnailUrl!.trim().isNotEmpty)
                    Container(
                      color: colorScheme.errorContainer.withValues(alpha: 0.4),
                      child: Center(
                        child: Semantics(
                          label: 'Failed',
                          child: Icon(
                            Icons.error_outline,
                            color: colorScheme.error,
                            size: 32,
                          ),
                        ),
                      ),
                    ),
                ],
              ),
            ),
            const SizedBox(width: 16),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Expanded(
                        child: Text(
                          item.title,
                          style: textTheme.bodyLarge?.copyWith(
                            fontWeight: FontWeight.w600,
                          ),
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                        ),
                      ),
                      if (isError)
                        Semantics(
                          label: 'Retry download',
                          child: IconButton(
                            icon: Icon(
                              Icons.refresh,
                              size: 20,
                              color: colorScheme.error,
                            ),
                            onPressed: () {
                              ref
                                  .read(downloadProvider.notifier)
                                  .retryDownload(item.id);
                            },
                            visualDensity: VisualDensity.compact,
                            tooltip: 'Retry',
                          ),
                        )
                      else if (!isDownloading)
                        Semantics(
                          label: 'Preview',
                          child: IconButton(
                            icon: Icon(
                              Icons.play_circle_outline,
                              size: 20,
                              color: colorScheme.primary,
                            ),
                            onPressed: () {
                              Navigator.of(context).push(
                                MaterialPageRoute(
                                  builder: (_) => MediaPreviewScreen(
                                    filePath: item.filePath,
                                    title: item.title,
                                    thumbnailUrl: item.thumbnailUrl,
                                  ),
                                ),
                              );
                            },
                            visualDensity: VisualDensity.compact,
                            tooltip: 'Preview',
                          ),
                        ),
                      DownloadOverflowButton(
                        item: item,
                        colorScheme: colorScheme,
                      ),
                      // In-row delete (mockup `.acts`): terminal rows only,
                      // mirroring the overflow menu's guarded confirm flow.
                      if (!isDownloading)
                        Semantics(
                          label: 'Delete file',
                          child: IconButton(
                            icon: Icon(
                              Icons.delete_outline,
                              size: 20,
                              color: colorScheme.error,
                            ),
                            onPressed: () => _confirmDelete(
                                context, ref, item),
                            visualDensity: VisualDensity.compact,
                            tooltip: 'Delete',
                          ),
                        ),
                    ],
                  ),
                  if (isDownloading) ...[
                    const SizedBox(height: 8),
                    ClipRRect(
                      borderRadius: BorderRadius.circular(4),
                      child: LinearProgressIndicator(
                        value: item.progress,
                        backgroundColor: colorScheme.surfaceContainerHighest,
                        valueColor:
                            AlwaysStoppedAnimation(colorScheme.primary),
                        minHeight: 4,
                      ),
                    ),
                    if (item.stageLabel != null) ...[
                      const SizedBox(height: 4),
                      Row(
                        children: [
                          Container(
                            padding: const EdgeInsets.symmetric(
                                horizontal: 6, vertical: 2),
                            decoration: BoxDecoration(
                              color: colorScheme.primaryContainer.withValues(alpha: 0.5),
                              borderRadius: BorderRadius.circular(4),
                            ),
                            child: Row(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                Icon(Icons.hourglass_top,
                                    size: 11,
                                    color: colorScheme.onPrimaryContainer),
                                const SizedBox(width: 4),
                                Text(
                                  item.stageLabel!,
                                  style: textTheme.labelSmall?.copyWith(
                                    fontSize: 10,
                                    color: colorScheme.onPrimaryContainer,
                                  ),
                                ),
                              ],
                            ),
                          ),
                        ],
                      ),
                    ],
                    const SizedBox(height: 4),
                    Row(
                      mainAxisAlignment: MainAxisAlignment.spaceBetween,
                      children: [
                        Text(
                          '${(item.progress * 100).toInt()} % downloading',
                          style: textTheme.mono.copyWith(
                            color: colorScheme.primary,
                            fontFeatures: const [FontFeature.tabularFigures()],
                          ),
                        ),
                        Text(
                          item.speed > 0
                              ? '${_formatSpeed(item.speed)} · ${_formatBytes(item.downloadedBytes)}/${_formatBytes(item.totalBytes)}'
                              : '${_formatBytes(item.downloadedBytes)}/${_formatBytes(item.totalBytes)}',
                          style: textTheme.mono.copyWith(
                            color: colorScheme.onSurfaceVariant,
                            fontFeatures: const [FontFeature.tabularFigures()],
                          ),
                        ),
                      ],
                    ),
                  ] else if (isError) ...[
                    const SizedBox(height: 6),
                    Text(
                      item.errorMessage ?? 'Download failed',
                      style: textTheme.mono.copyWith(
                        color: colorScheme.error,
                        fontSize: 11,
                      ),
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                    ),
                    if (item.suggestsVpn) ...[
                      const SizedBox(height: 4),
                      Row(
                        children: [
                          Icon(Icons.vpn_lock,
                              size: 14, color: colorScheme.error),
                          const SizedBox(width: 4),
                          Text(
                            'Try VPN or proxy',
                            style: textTheme.labelSmall?.copyWith(
                              color: colorScheme.error,
                              decoration: TextDecoration.underline,
                            ),
                          ),
                        ],
                      ),
                    ],
                  ] else ...[
                    const SizedBox(height: 8),
                    Row(
                      children: [
                        Text(
                          item.completedDate ?? 'Unknown',
                          style: textTheme.mono.copyWith(
                            color: colorScheme.onSurfaceVariant,
                            fontFeatures: const [FontFeature.tabularFigures()],
                          ),
                        ),
                        const SizedBox(width: 8),
                        Container(
                          width: 4,
                          height: 4,
                          decoration: BoxDecoration(
                            shape: BoxShape.circle,
                            color: colorScheme.outlineVariant,
                          ),
                        ),
                        const SizedBox(width: 8),
                        Text(
                          item.fileSize ?? '',
                          style: textTheme.mono.copyWith(
                            color: colorScheme.onSurfaceVariant,
                            fontFeatures: const [FontFeature.tabularFigures()],
                          ),
                        ),
                      ],
                    ),
                  ],
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }

  /// Guarded delete mirroring `DownloadOverflowButton`'s delete_file flow:
  /// terminal rows only (call site), user confirm, same snackbars.
  Future<void> _confirmDelete(
    BuildContext context,
    WidgetRef ref,
    DownloadItem item,
  ) async {
    final name =
        item.filePath?.split('/').lastWhere((s) => s.isNotEmpty, orElse: () => '') ?? '';
    final go = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(20),
        ),
        title: const Text('Delete file?'),
        content: Text(
          name.isNotEmpty
              ? '“$name” will be permanently deleted from disk and removed from history.'
              : 'The downloaded file will be permanently deleted from disk and removed from history.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('Cancel'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('Delete'),
          ),
        ],
      ),
    );
    if (go == true && context.mounted) {
      final ok = await ref
          .read(downloadProvider.notifier)
          .deleteFileAndHistory(item.id);
      if (context.mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          styledSnackBar(
            context,
            ok ? 'File deleted' : 'Could not delete — try again',
          ),
        );
      }
    }
  }
}

/// History-style filter chip (brown primary when selected).
class _VideosFilterChip extends StatelessWidget {
  final String label;
  final bool selected;
  final ColorScheme colorScheme;
  final TextTheme textTheme;
  final VoidCallback onSelected;

  const _VideosFilterChip({
    required this.label,
    required this.selected,
    required this.colorScheme,
    required this.textTheme,
    required this.onSelected,
  });

  @override
  Widget build(BuildContext context) {
    return Semantics(
      button: true,
      selected: selected,
      label: label,
      child: GestureDetector(
        onTap: onSelected,
        child: AnimatedContainer(
          duration: const Duration(milliseconds: 200),
          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 6),
          decoration: BoxDecoration(
            color: selected
                ? colorScheme.primary
                : colorScheme.surfaceContainerLow,
            borderRadius: BorderRadius.circular(20),
            border: Border.all(
              color: selected
                  ? colorScheme.primary
                  : colorScheme.outlineVariant.withValues(alpha: 0.5),
            ),
          ),
          child: Text(
            label,
            style: textTheme.labelMedium?.copyWith(
              color: selected
                  ? colorScheme.onPrimary
                  : colorScheme.onSurfaceVariant,
              fontWeight: selected ? FontWeight.w600 : FontWeight.w400,
            ),
          ),
        ),
      ),
    );
  }
}

String _formatBytes(int bytes) {
  if (bytes < 1024) return '$bytes B';
  if (bytes < 1048576) return '${(bytes / 1024).toStringAsFixed(0)} KB';
  return '${(bytes / 1048576).toStringAsFixed(1)} MB';
}

String _formatSpeed(double bytesPerSecond) {
  if (bytesPerSecond <= 0) return '—';
  if (bytesPerSecond < 1048576) {
    return '${(bytesPerSecond / 1024).toStringAsFixed(0)} KB/s';
  }
  return '${(bytesPerSecond / 1048576).toStringAsFixed(1)} MB/s';
}
