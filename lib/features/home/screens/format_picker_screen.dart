import '../../../core/theme/app_theme.dart';
import '../../../core/widgets/inset_sheet.dart';
import 'package:flutter/material.dart';
import 'package:flutter/foundation.dart' show defaultTargetPlatform, kIsWeb;

import '../../../core/widgets/thumb.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shimmer/shimmer.dart';
import 'package:uuid/uuid.dart';
import 'package:video_player/video_player.dart';
import '../../../core/database/download_history_db.dart';
import '../../../core/engine/extraction_cache.dart';
import '../../../core/theme/text_styles.dart';
import '../../../core/engine/engine_provider.dart';
import '../../../core/utils/app_logger.dart';
import '../../../core/utils/command_template.dart';
import '../../../core/utils/download_config.dart';
import '../../../core/utils/format_selector.dart';
import '../../../core/utils/history_guard.dart';
import '../../../core/utils/notification_helper.dart';
import '../../../core/utils/schedule_guard.dart';
import '../../../core/utils/picker_session_state.dart';
import '../../../providers/download_provider.dart';
import '../../../providers/metered_guard.dart';
import '../../../providers/playlist_provider.dart';
import '../../../providers/preset_provider.dart';
import '../../../providers/settings_provider.dart';

const _uuid = Uuid();

class FormatPickerScreen extends ConsumerStatefulWidget {
  final String url;
  final String title;

  const FormatPickerScreen({super.key, required this.url, required this.title});

  static int? parseTimeToSeconds(String input) {
    final s = input.trim();
    if (s.isEmpty) return null;
    final parts = s.split(':');
    if (parts.length == 1) {
      final sec = int.tryParse(parts[0]);
      if (sec == null || sec < 0) return null;
      return sec;
    } else if (parts.length == 2) {
      final m = int.tryParse(parts[0]);
      final sec = int.tryParse(parts[1]);
      if (m == null || sec == null || sec < 0 || sec >= 60 || m < 0) {
        return null;
      }
      return m * 60 + sec;
    } else if (parts.length == 3) {
      final h = int.tryParse(parts[0]);
      final m = int.tryParse(parts[1]);
      final sec = int.tryParse(parts[2]);
      if (h == null ||
          m == null ||
          sec == null ||
          sec < 0 ||
          sec >= 60 ||
          m < 0 ||
          m >= 60 ||
          h < 0) {
        return null;
      }
      return h * 3600 + m * 60 + sec;
    }
    return null;
  }

  @override
  ConsumerState<FormatPickerScreen> createState() => _FormatPickerScreenState();
}

const _vpnKeywords = [
  'not available in your country',
  'sign in to confirm your age',
  'age-restricted',
  '403',
  'ssl',
  'handshake',
  'timeout',
  'name or service not known',
];

bool _isVpnSuggested(String error) {
  final lower = error.toLowerCase();
  return _vpnKeywords.any((kw) => lower.contains(kw));
}

class _FormatPickerScreenState extends ConsumerState<FormatPickerScreen> {
  String? _selectedVideoFormat;
  String? _selectedAudioFormat;
  String _selectedContainer = 'mkv';
  bool _isAudioOnlyMode = false;
  String? _recommendedVideoFormatId;
  bool _isLoading = true;
  String? _error;
  bool _suggestsVpn = false;
  List<Map<String, dynamic>> _videoFormats = [];
  List<Map<String, dynamic>> _audioFormats = [];
  List<Map<String, dynamic>> _muxedFormats = [];
  String? _selectedMuxedFormat;
  String _fetchedTitle = '';
  String _thumbnailUrl = '';
  int? _durationSeconds;
  String _filterQuery = '';
  String? _selectedTemplate;
  Playlist? _selectedPlaylist;
  bool _isStarting = false; // guard against duplicate download taps

  // Picker toggles retain customizations across visits in this app session.
  String _qualityCeiling = 'best';
  bool _embedSubtitles = false;
  bool _clipEnabled = false;
  late final TextEditingController _clipStartController;
  late final TextEditingController _clipEndController;
  String? _clipValidationError;

  // Description / thumbnail opts (visible in picker, session-persisted)
  bool _saveDescription = false;
  bool _saveThumbnails = true;
  String? _fileNameTemplate;
  late final TextEditingController _customFileNameController;
  String? _fileNameError;
  bool _advancedExpanded = false;

  static const List<String> _predefinedFileNames = [
    '%(title)s.%(ext)s',
    '%(uploader)s - %(title)s.%(ext)s',
    '%(upload_date)s - %(title)s.%(ext)s',
    '%(playlist)s/%(title)s.%(ext)s',
    '%(extractor)s/%(title)s.%(ext)s',
  ];

  // State for the in-app progressive preview.
  Map<String, dynamic>? _previewStream;
  final _streamFilter = TextEditingController();
  static String normalizeCeiling(String? val) {
    if (val == null) return 'best';
    final v = val.toLowerCase().trim();
    if (v == '2160p') return '4k';
    if (v == '2k') return '1440p';
    const valid = {'best', '4k', '1440p', '1080p', '720p', '480p', '360p'};
    return valid.contains(v) ? v : 'best';
  }

  @override
  void initState() {
    super.initState();
    final session = PickerSessionState.instance;
    final settings = ref.read(settingsProvider);
    _qualityCeiling = normalizeCeiling(
      session.qualityCeiling ?? settings.qualityCeiling,
    );
    _embedSubtitles = session.embedSubtitles ?? settings.embedSubtitles;
    _clipEnabled = session.clipEnabled;
    _clipStartController = TextEditingController(text: session.clipStart);
    _clipEndController = TextEditingController(text: session.clipEnd);
    _validateClip();
    _saveDescription = session.saveDescription ?? settings.saveDescription;
    _saveThumbnails = session.saveThumbnails ?? settings.saveThumbnails;
    _fileNameTemplate = session.fileNameTemplate;
    _customFileNameController = TextEditingController(
      text: session.customFileName ?? '',
    );
    _validateFileName();

    final cached = ExtractionCache.instance.get(widget.url);
    if (cached != null && cached['success'] == true) {
      _applyFormatsResult(cached);
      _isLoading = false;
    } else {
      _fetchFormats();
    }
  }

  @override
  void dispose() {
    _streamFilter.dispose();
    _clipStartController.dispose();
    _clipEndController.dispose();
    _customFileNameController.dispose();
    super.dispose();
  }

  void _validateClip() {
    if (!_clipEnabled) {
      _clipValidationError = null;
      return;
    }
    final startText = _clipStartController.text.trim();
    final endText = _clipEndController.text.trim();

    if (endText.isEmpty) {
      _clipValidationError = 'Enter clip end time (e.g. 01:30)';
      return;
    }

    final startSec = startText.isEmpty
        ? 0
        : FormatPickerScreen.parseTimeToSeconds(startText);
    if (startSec == null) {
      _clipValidationError = 'Invalid start time (use mm:ss or hh:mm:ss)';
      return;
    }

    final endSec = FormatPickerScreen.parseTimeToSeconds(endText);
    if (endSec == null) {
      _clipValidationError = 'Invalid end time (use mm:ss or hh:mm:ss)';
      return;
    }

    if (endSec <= startSec) {
      _clipValidationError = 'End time must be after start time';
      return;
    }

    if (_durationSeconds != null && endSec > _durationSeconds!) {
      _clipValidationError =
          'End time exceeds duration (${_formatDuration(_durationSeconds)})';
      return;
    }

    _clipValidationError = null;
  }

  String? get _clipRangeSpec {
    if (!_clipEnabled || _clipValidationError != null) return null;
    final startText = _clipStartController.text.trim();
    final endText = _clipEndController.text.trim();
    final startSec = startText.isEmpty
        ? 0
        : (FormatPickerScreen.parseTimeToSeconds(startText) ?? 0);
    final endSec = FormatPickerScreen.parseTimeToSeconds(endText);
    if (endSec == null || endSec <= startSec) return null;
    return '*$startSec-$endSec';
  }

  void _onQualityCeilingChanged(String newCeiling) {
    setState(() {
      _qualityCeiling = normalizeCeiling(newCeiling);
      PickerSessionState.instance.qualityCeiling = _qualityCeiling;
      if (!_isAudioOnlyMode) {
        final activePreset = ref.read(presetsProvider).activePreset;
        _selectedVideoFormat = selectBestVideoFormat(
          _videoFormats,
          targetHeight: targetHeightForCeiling(
            _qualityCeiling,
            activePreset.id,
          ),
          preferredCodec: activePreset.preferredCodec,
          fallbackRecommendedId: _recommendedVideoFormatId,
        );
      }
    });
  }

  void _onEmbedSubtitlesChanged(bool value) {
    setState(() {
      _embedSubtitles = value;
      PickerSessionState.instance.embedSubtitles = value;
    });
  }

  void _onClipChanged() {
    setState(() {
      _validateClip();
      final session = PickerSessionState.instance;
      session.clipEnabled = _clipEnabled;
      session.clipStart = _clipStartController.text;
      session.clipEnd = _clipEndController.text;
    });
  }

  /// Checks a template before passing it to the engine as an output name.
  /// Allows empty input, relative subdirectories, and yt-dlp placeholders.
  /// Rejects more than 256 UTF-16 code units, NULs, absolute or tilde-prefixed
  /// paths, a colon in position two, and `..` path segments with either slash.
  /// This does not validate placeholder syntax or filesystem-specific names.
  bool _isSafeFileName(String tmpl) {
    if (tmpl.isEmpty) return true;
    if (tmpl.length > 256) return false;
    if (tmpl.contains('\x00')) return false;
    final text = tmpl.replaceAll('\\', '/');
    if (text.startsWith('/') || text.startsWith('~')) return false;
    if (text.length >= 2 && text[1] == ':') return false;
    if (text.startsWith('//')) return false;
    if (text.split('/').contains('..')) return false;
    return true;
  }

  /// Updates the error for the trimmed custom name; empty input clears it
  /// because the selected template or configured default will be used.
  void _validateFileName() {
    final v = _customFileNameController.text.trim();
    if (v.isEmpty) {
      _fileNameError = null;
      return;
    }
    if (!_isSafeFileName(v)) {
      _fileNameError =
          'Unsafe template: no absolute paths or .. segments (max 256 chars).';
      return;
    }
    _fileNameError = null;
  }

  /// Validates the custom name and retains the untrimmed input for this session.
  void _onCustomFileNameChanged() {
    setState(() {
      _validateFileName();
      PickerSessionState.instance.customFileName =
          _customFileNameController.text;
    });
  }

  /// Retains the template for this session; null selects the configured default.
  /// A nonempty custom name takes precedence when starting a download.
  void _onFileNameTemplateChanged(String? value) {
    setState(() {
      _fileNameTemplate = value;
      PickerSessionState.instance.fileNameTemplate = value;
    });
  }

  /// Retains the description-file preference for this session's picker visits.
  void _onSaveDescriptionChanged(bool v) {
    setState(() {
      _saveDescription = v;
      PickerSessionState.instance.saveDescription = v;
    });
  }

  /// Retains the thumbnail-embedding preference for this session's picker visits.
  void _onSaveThumbnailsChanged(bool v) {
    setState(() {
      _saveThumbnails = v;
      PickerSessionState.instance.saveThumbnails = v;
    });
  }

  void _showVpnDialog() {
    showDialog(
      context: context,
      builder: (ctx) => AlertDialog(
        backgroundColor: Theme.of(ctx).colorScheme.surfaceContainerLowest,
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
        title: Row(
          children: [
            Icon(
              Icons.vpn_lock,
              color: Theme.of(ctx).colorScheme.error,
              size: 24,
            ),
            const SizedBox(width: 12),
            Text(
              'Restricted Content',
              style: Theme.of(ctx).textTheme.titleMedium,
            ),
          ],
        ),
        content: Text(
          'This content may be blocked in your region.\n\n'
          'Try using a VPN or proxy to bypass network restrictions.',
          style: Theme.of(ctx).textTheme.bodyMedium,
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: const Text('Got it'),
          ),
        ],
      ),
    );
  }

  void _applyFormatsResult(Map<String, dynamic> result) {
    if (result['success'] == true) {
      final formats = (result['formats'] as List).cast<Map<String, dynamic>>();
      _videoFormats = formats
          .where((f) => f['stream_type'] == 'video')
          .toList();
      _audioFormats = formats
          .where((f) => f['stream_type'] == 'audio')
          .toList();
      _muxedFormats = formats
          .where((f) => f['stream_type'] == 'muxed')
          .toList();
      _fetchedTitle = result['title'] as String? ?? widget.title;
      _thumbnailUrl = result['thumbnail_url'] as String? ?? '';
      _durationSeconds = (result['duration_seconds'] as num?)?.toInt();

      // Reuse the preview stream returned with the metadata extraction.
      if (result['preview_stream'] != null && result['preview_stream'] is Map) {
        _previewStream = Map<String, dynamic>.from(
          result['preview_stream'] as Map,
        );
      } else {
        _previewStream = null;
      }

      final activePreset = ref.read(presetsProvider).activePreset;
      _recommendedVideoFormatId =
          result['recommended_video_format_id'] as String?;
      final isPureAudio = _videoFormats.isEmpty && _muxedFormats.isEmpty;
      final session = PickerSessionState.instance;
      _qualityCeiling = normalizeCeiling(
        session.qualityCeiling ?? ref.read(settingsProvider).qualityCeiling,
      );
      _embedSubtitles =
          session.embedSubtitles ?? ref.read(settingsProvider).embedSubtitles;
      _isAudioOnlyMode =
          session.audioOnly ?? (activePreset.audioOnly || isPureAudio);
      _selectedContainer = activePreset.preferredContainer;
      _validateClip();

      // Sort-then-first (never unsorted .first). Audio = max bitrate.
      _selectedAudioFormat = selectBestAudioFormat(_audioFormats);

      if (_isAudioOnlyMode) {
        _selectedVideoFormat = null;
        _selectedMuxedFormat = null;
        if (!['m4a', 'mp3', 'opus', 'flac'].contains(_selectedContainer)) {
          _selectedContainer = activePreset.audioOnly
              ? activePreset.preferredContainer
              : 'm4a';
        }
      } else {
        final targetHeight = targetHeightForCeiling(
          _qualityCeiling,
          activePreset.id,
        );

        _selectedVideoFormat = selectBestVideoFormat(
          _videoFormats,
          targetHeight: targetHeight,
          preferredCodec: activePreset.preferredCodec,
          fallbackRecommendedId: _recommendedVideoFormatId,
        );

        // For platforms with only muxed formats (Twitter, Instagram, etc.)
        if (_videoFormats.isEmpty && _muxedFormats.isNotEmpty) {
          _selectedMuxedFormat = _muxedFormats.first['format_id'] as String?;
          _selectedVideoFormat = null;
        }
        if (!['mkv', 'mp4', 'webm'].contains(_selectedContainer)) {
          _selectedContainer = 'mkv';
        }
      }
    } else {
      _error = result['error_message'] as String? ?? 'Failed to load formats';
      _suggestsVpn = _isVpnSuggested(_error!);
    }
  }

  Future<void> _fetchFormats() async {
    setState(() {
      _isLoading = true;
      _error = null;
      _suggestsVpn = false;
    });

    try {
      final engine = ref.read(engineProvider);
      final result = await ExtractionCache.instance.getOrFetch(
        widget.url,
        () => AppLogger.trace<Map<String, dynamic>>(
          'Fetch format options for ${widget.url}',
          () => engine.getFormats(
            url: widget.url,
            config: {'cookies_path': null, 'proxy': null, 'verbose': false},
          ),
          tag: 'FormatPickerScreen',
        ),
      );
      if (!mounted) return;

      _applyFormatsResult(result);
    } catch (e) {
      _error = 'Error: $e';
      _suggestsVpn = _isVpnSuggested(_error!);
    }

    if (mounted) setState(() => _isLoading = false);
  }

  /// True when [fmt] matches every whitespace-separated token of the
  /// search query against height/format id/codec/container (e.g. "1080p",
  /// "vp9 1080", "251"). Empty query matches everything.
  bool _matchesFilter(Map<String, dynamic> fmt, bool isVideo) {
    final q = _filterQuery.trim().toLowerCase();
    if (q.isEmpty) return true;
    final height = fmt['height'];
    final haystack = StringBuffer()
      ..write(fmt['format_id'])
      ..write(' ')
      ..write(isVideo && height != null ? '${height}p' : '')
      ..write(' ')
      ..write(isVideo ? (fmt['vcodec'] ?? '') : (fmt['acodec'] ?? ''))
      ..write(' ')
      ..write(fmt['ext'] ?? '')
      ..write(' ')
      ..write(fmt['abr'] ?? '')
      ..write(' ')
      ..write(fmt['format_note'] ?? '');
    final hay = haystack.toString().toLowerCase();
    return q.split(RegExp(r'\s+')).every(hay.contains);
  }

  /// Presentation-only ordering: selected first, then recommendation,
  /// then highest quality first (height desc, then bitrate). Never mutates
  /// state — purely display so the best stream is found in seconds.
  List<Map<String, dynamic>> _orderedForDisplay(
    Iterable<Map<String, dynamic>> formats, {
    required String? selectedId,
    String? recommendedId,
  }) {
    final list = formats.toList();
    int rank(Map<String, dynamic> fmt) {
      final id = fmt['format_id'] as String?;
      if (id != null && id == selectedId) return 0;
      if (recommendedId != null && id == recommendedId) return 1;
      return 2;
    }

    int qualityRank(Map<String, dynamic> fmt) {
      final h = fmt['height'];
      if (h is num) return -h.toInt();
      return 0;
    }

    num bitrate(Map<String, dynamic> fmt) {
      for (final k in ['tbr', 'abr', 'vbr']) {
        final v = fmt[k];
        if (v is num) return v;
      }
      return 0;
    }

    final indexed = list.asMap().entries.toList();
    indexed.sort((a, b) {
      final r = rank(a.value).compareTo(rank(b.value));
      if (r != 0) return r;
      final q = qualityRank(a.value).compareTo(qualityRank(b.value));
      if (q != 0) return q;
      final br = bitrate(b.value).compareTo(bitrate(a.value));
      if (br != 0) return br;
      return a.key.compareTo(b.key);
    });
    return indexed.map((e) => e.value).toList();
  }

  /// Human-readable output summary for the persistent download action.
  Map<String, dynamic>? _formatById(
    List<Map<String, dynamic>> formats,
    String? id,
  ) {
    if (id == null) return null;
    for (final format in formats) {
      if (format['format_id'] == id) return format;
    }
    return null;
  }

  String _selectedSizeLabel() {
    if (_clipEnabled || _isAudioOnlyMode) return 'Unknown size';
    final muxed = _formatById(_muxedFormats, _selectedMuxedFormat);
    final selected = muxed != null
        ? [muxed]
        : [
            _formatById(_videoFormats, _selectedVideoFormat),
            _formatById(_audioFormats, _selectedAudioFormat),
          ];
    var total = 0;
    for (final format in selected) {
      final size = format?['filesize'] ?? format?['filesize_approx'];
      if (size is! num || size <= 0) return 'Unknown size';
      total += size.toInt();
    }
    return '≈ ${_formatSize(total)}';
  }

  String? _selectionValueLabel() {
    final container = _selectedContainer.toUpperCase();
    final muxed = _formatById(_muxedFormats, _selectedMuxedFormat);
    if (muxed != null) {
      final height = muxed['height'];
      return height != null
          ? '$height\u2009p · $container'
          : 'Combined · $container';
    }
    final video = _formatById(_videoFormats, _selectedVideoFormat);
    if (video != null) {
      final height = video['height'];
      return height != null
          ? '$height\u2009p · $container'
          : 'Video · $container';
    }
    final audio = _formatById(_audioFormats, _selectedAudioFormat);
    if (audio != null) {
      final abr = audio['abr'];
      if (abr is num) return '${abr.toInt()}\u2009kbps audio · $container';
      return 'Audio · $container';
    }
    return null;
  }

  String _formatDuration(int? seconds) {
    if (seconds == null || seconds < 0) return '';
    final m = seconds ~/ 60;
    final s = seconds % 60;
    if (m >= 60) return '${m ~/ 60}h ${m % 60}m';
    return '${m.toString().padLeft(2, '0')}:${s.toString().padLeft(2, '0')}';
  }

  String _formatSize(int? bytes) {
    if (bytes == null || bytes <= 0) return 'Unknown size';
    final double mb = bytes / (1024 * 1024);
    if (mb > 1024) {
      return '${(mb / 1024).toStringAsFixed(1)} GB';
    }
    return '${mb.toStringAsFixed(0)} MB';
  }

  /// Confirm dialog when starting outside the scheduled window.
  Future<bool> _confirmOutsideSchedule(AppSettings settings) async {
    final result = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
        title: const Text('Outside scheduled window'),
        content: Text(
          'Your download schedule is ${scheduleSummary(settings)}.\n\n'
          'Start this download now anyway?',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('Wait'),
          ),
          ElevatedButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('Start anyway'),
          ),
        ],
      ),
    );
    return result ?? false;
  }

  /// Confirm dialog when the video is already in history. Returns true
  /// when the user explicitly chooses to download again.
  Future<bool> _confirmRedownload(DownloadRecord dup) async {
    final result = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
        title: const Text('Already downloaded'),
        content: Text(
          '“${dup.title}” is already in your library'
          '${dup.format != null ? ' (${dup.format})' : ''}.\n\n'
          'Downloading again will replace the existing file.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('Cancel'),
          ),
          ElevatedButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('Download again'),
          ),
        ],
      ),
    );
    return result ?? false;
  }

  /// Starts the selected formats after schedule, network, and duplicate checks.
  ///
  /// Applies picker metadata and naming overrides, then command-template
  /// options; explicit format IDs take precedence. A nonempty custom name
  /// replaces the selected naming template, but unsafe names are not forwarded.
  /// Successful requests enter the download list and close the picker; an
  /// unsuccessful response shows feedback. History errors are ignored, while
  /// thrown download-start errors propagate to the caller.
  Future<void> _startDownload() async {
    if (_selectedVideoFormat == null &&
        _selectedAudioFormat == null &&
        _selectedMuxedFormat == null) {
      return;
    }
    if (_isStarting) return; // prevent duplicate taps

    final notifier = ref.read(downloadProvider.notifier);
    if (notifier.isDownloading(widget.url)) {
      ScaffoldMessenger.of(context).showSnackBar(
        styledSnackBar(context, 'Download already in progress for this link'),
      );
      return;
    }

    // Schedule gate: outside the window confirm instead of starting silently.
    final settings = ref.read(settingsProvider);
    if (!isWithinScheduleWindow(settings, DateTime.now()) && mounted) {
      final go = await _confirmOutsideSchedule(settings);
      if (!mounted || !go) return;
    }

    // Metered gate (Seal parity): explicit tap, but Wi-Fi Only is on —
    // confirm on metered links instead of silently spending data.
    if (mounted && !await ensureUnmeteredDownload(context: context, ref: ref)) {
      return;
    }

    // Already-downloaded / duplicate guard: warn instead of silently
    // replacing. Matches by exact URL or YouTube video id, so a video
    // previously saved as audio (or vice versa) still warns.
    try {
      final completed = await DownloadHistoryDb.instance.getCompleted().timeout(
        const Duration(milliseconds: 300),
        onTimeout: () => [],
      );
      final dup = findDuplicate(completed, widget.url);
      if (dup != null && mounted) {
        final again = await _confirmRedownload(dup);
        if (!mounted || !again) return;
      }
    } catch (_) {
      // History unavailable — proceed without the guard, never block.
    }

    AppLogger.info(
      'User initiated download for url: ${widget.url}',
      tag: 'FormatPickerScreen',
    );
    setState(() => _isStarting = true);

    final downloadId = _uuid.v4();
    final engine = ref.read(engineProvider);

    final isAudioOnly =
        _isAudioOnlyMode ||
        (_selectedVideoFormat == null &&
            _selectedMuxedFormat == null &&
            _selectedAudioFormat != null);

    final clipSpec = _clipRangeSpec;
    if (_clipEnabled && clipSpec == null) {
      if (!mounted) return;
      setState(() => _isStarting = false);
      ScaffoldMessenger.of(context).showSnackBar(
        styledSnackBar(context, _clipValidationError ?? 'Invalid clip range'),
      );
      return;
    }

    final customTmpl = _customFileNameController.text.trim();
    final effectiveTmpl = customTmpl.isNotEmpty
        ? customTmpl
        : (_fileNameTemplate ?? '');

    final config = <String, dynamic>{
      'container': _selectedContainer,
      // Forward user settings under exact engine contract keys
      // (config.py DEFAULT_CFG). Nulls dropped so defaults survive the
      // {**DEFAULT_CFG, **config} merge in build_ydl_opts().
      ...(await secureSettingsDownloadConfig(
        ref.read(settingsProvider.notifier),
      )),
      'quality_ceiling': _qualityCeiling,
      // Picker overrides for description/thumbnail per Phase 1.
      'write_description': _saveDescription,
      'embedthumbnail': _saveThumbnails,
      if (effectiveTmpl.isNotEmpty && _isSafeFileName(effectiveTmpl))
        'output_tmpl': effectiveTmpl,
      if (_embedSubtitles && !isAudioOnly) ...{
        'embed_subtitles': true,
        'download_subtitles': true,
      },
      if (_clipEnabled && clipSpec != null) ...{
        'download_sections': [clipSpec],
        'force_keyframes_at_cuts': true,
      },
      // Opt-in command template wins over settings (explicit format ids
      // below always win over everything — templates never touch them).
      if (_selectedTemplate != null && _selectedTemplate!.isNotEmpty)
        ...parseTemplateConfig(_selectedTemplate!).config,
      'explicit_format_id': _selectedMuxedFormat ?? _selectedVideoFormat,
      'explicit_audio_format_id': _selectedMuxedFormat != null
          ? null
          : _selectedAudioFormat,
      if (isAudioOnly) 'audio_only': true,
    };

    final result = await AppLogger.trace<Map<String, dynamic>>(
      'Start download for ${widget.url}',
      () => engine.startDownload(
        url: widget.url,
        downloadId: downloadId,
        config: config,
        networkType: 'wifi',
      ),
      tag: 'FormatPickerScreen',
    );

    if (result['success'] == true) {
      final wasQueued = result['queued'] == true;
      notifier.addDownload(
        DownloadItem(
          id: downloadId,
          title: _fetchedTitle.isNotEmpty ? _fetchedTitle : widget.title,
          url: widget.url,
          status: wasQueued ? 'queued' : 'downloading',
          config: config,
          networkType: 'wifi',
          // Forward the formats.py thumbnail URL fetched for the preview
          // header — otherwise single-download Library rows can never show
          // a thumbnail (task 03: remote URL now, engine thumbnail_path
          // supersedes it locally on finish).
          thumbnailUrl: _thumbnailUrl.isNotEmpty ? _thumbnailUrl : null,
        ),
      );

      if (_selectedPlaylist != null) {
        ref
            .read(playlistProvider.notifier)
            .addDownloadToPlaylist(_selectedPlaylist!.id, downloadId);
      }

      if (mounted) {
        Navigator.pop(context);
        final wasQueued = result['queued'] == true;
        ScaffoldMessenger.of(context).showSnackBar(
          styledSnackBar(
            context,
            wasQueued
                ? 'Queued — starts when a slot frees up'
                : 'Download started',
          ),
        );
      }
    } else {
      if (mounted) {
        setState(() => _isStarting = false);
        final err = result['error_type']?.toString();
        ScaffoldMessenger.of(context).showSnackBar(
          styledSnackBar(
            context,
            err == 'ERROR_ALREADY_ACTIVE'
                ? 'Download already in progress for this link'
                : 'Could not start download',
          ),
        );
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    final textTheme = Theme.of(context).textTheme;

    final validationError =
        _fileNameError ?? (_clipEnabled ? _clipValidationError : null);
    return Scaffold(
      appBar: AppBar(
        title: Text('Format picker', style: textTheme.sectionHeading),
        backgroundColor: colorScheme.surface,
        foregroundColor: colorScheme.primary,
        elevation: 0,
        actions: [
          if (!_isLoading && _error == null)
            IconButton(
              icon: const Icon(Icons.preview_outlined),
              tooltip: 'Preview selection',
              onPressed: _showPreview,
            ),
        ],
      ),
      bottomNavigationBar: _isLoading || _error != null
          ? null
          : SafeArea(
              top: false,
              child: Padding(
                padding: EdgeInsets.symmetric(
                  horizontal: GrablyticSpacing.pageInset(context),
                  vertical: GrablyticSpacing.md,
                ),
                child: Row(
                  children: [
                    Expanded(
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            _selectionValueLabel() ?? 'Select streams',
                            style: textTheme.componentTitle,
                          ),
                          Text(_selectedSizeLabel(), style: textTheme.mono),
                          if (validationError != null && !_advancedExpanded)
                            Semantics(
                              liveRegion: true,
                              child: Text(
                                validationError,
                                style: textTheme.supporting.copyWith(
                                  color: colorScheme.error,
                                ),
                              ),
                            ),
                        ],
                      ),
                    ),
                    const SizedBox(width: GrablyticSpacing.sm),
                    ElevatedButton(
                      onPressed:
                          !_isStarting &&
                              _selectionValueLabel() != null &&
                              validationError == null
                          ? _startDownload
                          : null,
                      style: ElevatedButton.styleFrom(
                        backgroundColor: colorScheme.primary,
                        foregroundColor: colorScheme.onPrimary,
                        elevation: 0,
                        minimumSize: const Size(48, 48),
                        shape: RoundedRectangleBorder(
                          borderRadius: BorderRadius.circular(
                            GrablyticRadii.md,
                          ),
                        ),
                      ),
                      child: Text(_isStarting ? 'Starting…' : 'Download Now'),
                    ),
                  ],
                ),
              ),
            ),
      body: SafeArea(
        child: _error != null
            ? Center(
                child: Padding(
                  padding: const EdgeInsets.all(24),
                  child: Column(
                    mainAxisAlignment: MainAxisAlignment.center,
                    children: [
                      Semantics(
                        label: _suggestsVpn ? 'VPN required' : 'Error',
                        child: Icon(
                          _suggestsVpn ? Icons.vpn_lock : Icons.error_outline,
                          size: 48,
                          color: colorScheme.error,
                        ),
                      ),
                      const SizedBox(height: 16),
                      Text(_error!, textAlign: TextAlign.center),
                      if (_suggestsVpn) ...[
                        const SizedBox(height: 16),
                        Container(
                          padding: const EdgeInsets.all(12),
                          decoration: BoxDecoration(
                            color: colorScheme.errorContainer.withValues(
                              alpha: 0.3,
                            ),
                            borderRadius: BorderRadius.circular(8),
                          ),
                          child: Text(
                            'This content may be restricted in your region. '
                            'Try using a VPN or proxy to access it.',
                            textAlign: TextAlign.center,
                            style: TextStyle(
                              color: colorScheme.onErrorContainer,
                              fontSize: 13,
                            ),
                          ),
                        ),
                        const SizedBox(height: 8),
                        TextButton.icon(
                          onPressed: _showVpnDialog,
                          icon: const Icon(Icons.info_outline, size: 16),
                          label: const Text('Learn more'),
                        ),
                      ],
                      const SizedBox(height: 16),
                      OutlinedButton(
                        onPressed: _fetchFormats,
                        child: const Text('Retry'),
                      ),
                    ],
                  ),
                ),
              )
            : _isLoading
            ? SingleChildScrollView(
                padding: EdgeInsets.symmetric(
                  horizontal: GrablyticSpacing.pageInset(context),
                  vertical: GrablyticSpacing.lg,
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    // Opaque loading header: the shimmer skeleton below can
                    // read as pure black on dark (frozen mid-sweep), so this
                    // guarantees visible pixels + a way out (Cancel pops;
                    // _fetchFormats is mounted-guarded).
                    Semantics(
                      label: 'Fetching formats',
                      child: Center(
                        key: const Key('picker_loading'),
                        child: Column(
                          children: [
                            const SizedBox(height: 24),
                            const CircularProgressIndicator(),
                            const SizedBox(height: 16),
                            Text(
                              'Fetching formats…',
                              style: textTheme.titleMedium?.copyWith(
                                fontWeight: FontWeight.w600,
                              ),
                            ),
                            const SizedBox(height: 6),
                            Text(
                              widget.url,
                              style: textTheme.bodySmall?.copyWith(
                                color: colorScheme.onSurfaceVariant,
                              ),
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              textAlign: TextAlign.center,
                            ),
                            const SizedBox(height: 8),
                            TextButton(
                              onPressed: () => Navigator.of(context).maybePop(),
                              child: const Text('Cancel'),
                            ),
                            const SizedBox(height: 8),
                          ],
                        ),
                      ),
                    ),
                    _buildPlaceholderView(colorScheme, textTheme),
                  ],
                ),
              )
            : SingleChildScrollView(
                padding: const EdgeInsets.symmetric(
                  horizontal: 20,
                  vertical: 16,
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    _buildHeaderCard(colorScheme, textTheme),
                    if (_videoFormats.isNotEmpty ||
                        _muxedFormats.isNotEmpty) ...[
                      SizedBox(
                        width: double.infinity,
                        child: SegmentedButton<bool>(
                          segments: const [
                            ButtonSegment<bool>(
                              value: false,
                              label: Text('Video + audio'),
                              icon: Icon(Icons.videocam_outlined),
                            ),
                            ButtonSegment<bool>(
                              value: true,
                              label: Text('Audio only'),
                              icon: Icon(Icons.audiotrack_outlined),
                            ),
                          ],
                          selected: {_isAudioOnlyMode},
                          onSelectionChanged: (v) => _setAudioOnly(v.first),
                          showSelectedIcon: false,
                        ),
                      ),
                      const SizedBox(height: 16),
                    ],
                    _buildOutputCard(colorScheme, textTheme),
                    const SizedBox(height: GrablyticSpacing.lg),
                    Text('Streams', style: textTheme.sectionHeading),
                    const SizedBox(height: GrablyticSpacing.sm),
                    TextField(
                      controller: _streamFilter,
                      decoration: InputDecoration(
                        hintText: 'Filter quality, codec or stream ID',
                        prefixIcon: const Icon(Icons.search),
                        suffixIcon: _filterQuery.isEmpty
                            ? null
                            : IconButton(
                                icon: const Icon(Icons.clear),
                                onPressed: () {
                                  _streamFilter.clear();
                                  setState(() => _filterQuery = '');
                                },
                              ),
                        filled: true,
                        fillColor: colorScheme.surfaceContainerLowest,
                        border: OutlineInputBorder(
                          borderRadius: BorderRadius.circular(14),
                          borderSide: BorderSide(
                            color: colorScheme.outlineVariant.withValues(
                              alpha: 0.3,
                            ),
                          ),
                        ),
                        enabledBorder: OutlineInputBorder(
                          borderRadius: BorderRadius.circular(14),
                          borderSide: BorderSide(
                            color: colorScheme.outlineVariant.withValues(
                              alpha: 0.3,
                            ),
                          ),
                        ),
                        focusedBorder: OutlineInputBorder(
                          borderRadius: BorderRadius.circular(14),
                          borderSide: BorderSide(
                            color: colorScheme.primary,
                            width: 1.5,
                          ),
                        ),
                        contentPadding: const EdgeInsets.symmetric(
                          horizontal: 16,
                          vertical: 12,
                        ),
                      ),
                      onChanged: (v) => setState(() => _filterQuery = v),
                    ),
                    const SizedBox(height: 12),
                    if (!_isAudioOnlyMode && _videoFormats.isNotEmpty)
                      _buildSectionTile(
                        title: 'Video streams',
                        count: _videoFormats.length,
                        selectedLabel: _selectedVideoFormat,
                        initiallyExpanded: true,
                        colorScheme: colorScheme,
                        textTheme: textTheme,
                        children: [
                          for (final fmt in _orderedForDisplay(
                            _videoFormats.where((f) => _matchesFilter(f, true)),
                            selectedId: _selectedVideoFormat,
                            recommendedId: _recommendedVideoFormatId,
                          ))
                            _buildFormatRow(fmt, true, colorScheme, textTheme),
                        ],
                      ),
                    if (!_isAudioOnlyMode && _muxedFormats.isNotEmpty)
                      _buildSectionTile(
                        title: 'Combined streams',
                        count: _muxedFormats.length,
                        selectedLabel: _selectedMuxedFormat,
                        initiallyExpanded: false,
                        colorScheme: colorScheme,
                        textTheme: textTheme,
                        children: [
                          for (final fmt in _orderedForDisplay(
                            _muxedFormats.where(
                              (f) => _matchesFilter(f, false),
                            ),
                            selectedId: _selectedMuxedFormat,
                          ))
                            _buildMuxedFormatRow(fmt, colorScheme, textTheme),
                        ],
                      ),
                    if (_audioFormats.isNotEmpty)
                      _buildSectionTile(
                        title: 'Audio streams',
                        count: _audioFormats.length,
                        selectedLabel: _selectedAudioFormat,
                        initiallyExpanded: _isAudioOnlyMode,
                        colorScheme: colorScheme,
                        textTheme: textTheme,
                        children: [
                          for (final fmt in _orderedForDisplay(
                            _audioFormats.where(
                              (f) => _matchesFilter(f, false),
                            ),
                            selectedId: _selectedAudioFormat,
                          ))
                            _buildFormatRow(fmt, false, colorScheme, textTheme),
                        ],
                      ),
                    const SizedBox(height: 12),
                    ExpansionTile(
                      maintainState: true,
                      onExpansionChanged: (expanded) =>
                          setState(() => _advancedExpanded = expanded),
                      expansionAnimationStyle: AnimationStyle(
                        duration: GrablyticMotion.duration(
                          context,
                          GrablyticMotion.drawerResize,
                        ),
                        curve: GrablyticMotion.curve,
                      ),
                      title: Text(
                        'Advanced options',
                        style: textTheme.sectionHeading,
                      ),
                      subtitle: const Text(
                        'Metadata, filename, playlist, trim',
                      ),
                      children: [
                        _buildQualityAndSubtitles(colorScheme, textTheme),
                        _buildMetadataCard(colorScheme, textTheme),
                        _buildNamingCard(colorScheme, textTheme),
                        _buildPlaylistAndTemplateCard(colorScheme, textTheme),
                        _buildClipCard(colorScheme, textTheme),
                      ],
                    ),
                  ],
                ),
              ),
      ),
    );
  }

  /// Mode switch backing the mockup `#fp-mode` seg. Moved verbatim from the
  /// old SegmentedButton handler: Audio-only clears video/muxed selection
  /// (hard rule — audio streams only) and picks audio-safe containers.
  void _setAudioOnly(bool audioOnly) {
    final activePreset = ref.read(presetsProvider).activePreset;
    setState(() {
      _isAudioOnlyMode = audioOnly;
      PickerSessionState.instance.audioOnly = _isAudioOnlyMode;
      if (_isAudioOnlyMode) {
        _selectedVideoFormat = null;
        _selectedMuxedFormat = null;
        _selectedAudioFormat ??= selectBestAudioFormat(_audioFormats);
        if (!['m4a', 'mp3', 'opus', 'flac'].contains(_selectedContainer)) {
          _selectedContainer = activePreset.audioOnly
              ? activePreset.preferredContainer
              : 'm4a';
        }
      } else {
        _selectedVideoFormat = selectBestVideoFormat(
          _videoFormats,
          targetHeight: targetHeightForCeiling(
            _qualityCeiling,
            activePreset.id,
          ),
          preferredCodec: activePreset.preferredCodec,
          fallbackRecommendedId: _recommendedVideoFormatId,
        );
        if (_videoFormats.isEmpty && _muxedFormats.isNotEmpty) {
          _selectedMuxedFormat = _muxedFormats.first['format_id'] as String?;
          _selectedVideoFormat = null;
        }
        _selectedAudioFormat ??= selectBestAudioFormat(_audioFormats);
        if (!['mkv', 'mp4', 'webm'].contains(_selectedContainer)) {
          _selectedContainer = 'mkv';
        }
      }
    });
  }

  Widget _buildHeaderCard(ColorScheme colors, TextTheme text) {
    final title = _fetchedTitle.isNotEmpty ? _fetchedTitle : widget.title;
    final host = Uri.tryParse(widget.url)?.host ?? '';
    final duration = _formatDuration(_durationSeconds);
    return Padding(
      padding: const EdgeInsets.only(bottom: GrablyticSpacing.lg),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              ClipRRect(
                borderRadius: BorderRadius.circular(GrablyticRadii.sm),
                child: CachedThumb(
                  width: 88,
                  url: _thumbnailUrl,
                  fallback: const Icon(Icons.movie_outlined),
                ),
              ),
              const SizedBox(width: GrablyticSpacing.md),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      title,
                      style: text.componentTitle,
                      maxLines: 3,
                      overflow: TextOverflow.ellipsis,
                    ),
                    Text(
                      [
                        if (host.isNotEmpty) host,
                        if (duration.isNotEmpty) duration,
                      ].join(' · '),
                      style: text.metadata,
                    ),
                    Text(
                      '${_videoFormats.length} video · ${_audioFormats.length} audio'
                      '${_muxedFormats.isEmpty ? '' : ' · ${_muxedFormats.length} combined'}',
                      style: text.supporting.copyWith(
                        color: colors.onSurfaceVariant,
                      ),
                    ),
                  ],
                ),
              ),
            ],
          ),
          TextButton.icon(
            onPressed: _showPreview,
            icon: const Icon(Icons.play_circle_outline),
            label: const Text('Media preview'),
          ),
        ],
      ),
    );
  }

  void _showPreview() {
    showGrablyticInsetSheet<void>(
      context,
      title: 'Media preview',
      subtitle: _fetchedTitle.isNotEmpty ? _fetchedTitle : widget.title,
      builder: (context) =>
          _MediaPreview(stream: _previewStream, thumbnail: _thumbnailUrl),
    );
  }

  Widget _buildOutputCard(ColorScheme colorScheme, TextTheme textTheme) {
    return Card(
      elevation: 0,
      color: colorScheme.surfaceContainerLowest,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(20),
        side: BorderSide(
          color: colorScheme.outlineVariant.withValues(alpha: 0.25),
        ),
      ),
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Icon(
                  Icons.video_settings_outlined,
                  size: 20,
                  color: colorScheme.primary,
                ),
                const SizedBox(width: 8),
                Text(
                  'Output',
                  style: textTheme.titleSmall?.copyWith(
                    fontWeight: FontWeight.w600,
                    color: colorScheme.onSurface,
                  ),
                ),
              ],
            ),
            const SizedBox(height: 12),
            Row(
              mainAxisAlignment: MainAxisAlignment.spaceBetween,
              children: [
                Expanded(
                  child: Text('Container', style: textTheme.contentBody),
                ),
                Semantics(
                  label: 'Format, currently $_selectedContainer',
                  child: DropdownButton<String>(
                    value: _selectedContainer,
                    dropdownColor: colorScheme.surfaceContainerHigh,
                    underline: const SizedBox.shrink(),
                    items: _isAudioOnlyMode
                        ? const [
                            DropdownMenuItem(value: 'm4a', child: Text('M4A')),
                            DropdownMenuItem(value: 'mp3', child: Text('MP3')),
                            DropdownMenuItem(
                              value: 'opus',
                              child: Text('Opus'),
                            ),
                            DropdownMenuItem(
                              value: 'flac',
                              child: Text('FLAC'),
                            ),
                          ]
                        : const [
                            DropdownMenuItem(value: 'mkv', child: Text('MKV')),
                            DropdownMenuItem(value: 'mp4', child: Text('MP4')),
                            DropdownMenuItem(
                              value: 'webm',
                              child: Text('WebM'),
                            ),
                          ],
                    onChanged: (val) {
                      if (val != null) setState(() => _selectedContainer = val);
                    },
                  ),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildQualityAndSubtitles(
    ColorScheme colorScheme,
    TextTheme textTheme,
  ) {
    return Column(
      children: [
        if (!_isAudioOnlyMode) ...[
          const Divider(height: 16),
          Row(
            mainAxisAlignment: MainAxisAlignment.spaceBetween,
            children: [
              Text(
                'Quality:',
                style: textTheme.bodyMedium?.copyWith(
                  fontWeight: FontWeight.w500,
                ),
              ),
              Semantics(
                label: 'Quality, currently $_qualityCeiling',
                child: DropdownButton<String>(
                  value: _qualityCeiling,
                  dropdownColor: colorScheme.surfaceContainerHigh,
                  underline: const SizedBox.shrink(),
                  items: const [
                    DropdownMenuItem(
                      value: 'best',
                      child: Text('Best Available'),
                    ),
                    DropdownMenuItem(value: '4k', child: Text('4K (2160p)')),
                    DropdownMenuItem(value: '1440p', child: Text('1440p (2K)')),
                    DropdownMenuItem(
                      value: '1080p',
                      child: Text('1080p (FHD)'),
                    ),
                    DropdownMenuItem(value: '720p', child: Text('720p (HD)')),
                    DropdownMenuItem(value: '480p', child: Text('480p (SD)')),
                    DropdownMenuItem(value: '360p', child: Text('360p')),
                  ],
                  onChanged: (val) {
                    if (val != null) _onQualityCeilingChanged(val);
                  },
                ),
              ),
            ],
          ),
        ],
        const Divider(height: 16),
        SwitchListTile(
          key: const Key('embed_subtitles_toggle'),
          title: const Text('Embed Subtitles'),
          subtitle: Text(
            _isAudioOnlyMode
                ? 'Requires video stream'
                : 'Embed subtitles directly into media file',
            style: textTheme.bodySmall?.copyWith(
              color: _isAudioOnlyMode ? colorScheme.outline : null,
            ),
          ),
          value: _isAudioOnlyMode ? false : _embedSubtitles,
          onChanged: _isAudioOnlyMode ? null : _onEmbedSubtitlesChanged,
          contentPadding: EdgeInsets.zero,
          secondary: Icon(
            Icons.subtitles_outlined,
            color: _isAudioOnlyMode ? colorScheme.outline : colorScheme.primary,
          ),
        ),
      ],
    );
  }

  /// Builds the session's description-file and thumbnail-embedding controls.
  Widget _buildMetadataCard(ColorScheme colorScheme, TextTheme textTheme) {
    return Card(
      elevation: 0,
      color: colorScheme.surfaceContainerLowest,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(20),
        side: BorderSide(
          color: colorScheme.outlineVariant.withValues(alpha: 0.25),
        ),
      ),
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Icon(
                  Icons.perm_media_outlined,
                  size: 20,
                  color: colorScheme.primary,
                ),
                const SizedBox(width: 8),
                Text(
                  'Metadata',
                  style: textTheme.titleSmall?.copyWith(
                    fontWeight: FontWeight.w600,
                    color: colorScheme.onSurface,
                  ),
                ),
              ],
            ),
            const SizedBox(height: 8),
            SwitchListTile(
              key: const Key('save_description_toggle'),
              title: const Text('Save Description'),
              subtitle: Text(
                'Save video description as .txt',
                style: textTheme.bodySmall?.copyWith(
                  color: colorScheme.onSurfaceVariant,
                ),
              ),
              value: _saveDescription,
              onChanged: _onSaveDescriptionChanged,
              contentPadding: EdgeInsets.zero,
              secondary: Icon(
                Icons.description_outlined,
                color: colorScheme.primary,
                size: 20,
              ),
            ),
            const Divider(height: 8),
            SwitchListTile(
              key: const Key('save_thumbnail_toggle'),
              title: const Text('Save Thumbnail'),
              subtitle: Text(
                'Embed or keep thumbnail next to file',
                style: textTheme.bodySmall?.copyWith(
                  color: colorScheme.onSurfaceVariant,
                ),
              ),
              value: _saveThumbnails,
              onChanged: _onSaveThumbnailsChanged,
              contentPadding: EdgeInsets.zero,
              secondary: Icon(
                Icons.image_outlined,
                color: colorScheme.primary,
                size: 20,
              ),
            ),
          ],
        ),
      ),
    );
  }

  /// Builds naming-template selection and the custom override with inline
  /// validation; leaving the override empty uses the selected template.
  Widget _buildNamingCard(ColorScheme colorScheme, TextTheme textTheme) {
    return Card(
      elevation: 0,
      color: colorScheme.surfaceContainerLowest,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(20),
        side: BorderSide(
          color: colorScheme.outlineVariant.withValues(alpha: 0.25),
        ),
      ),
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Icon(
                  Icons.drive_file_rename_outline,
                  size: 20,
                  color: colorScheme.primary,
                ),
                const SizedBox(width: 8),
                Text(
                  'File name',
                  style: textTheme.titleSmall?.copyWith(
                    fontWeight: FontWeight.w600,
                    color: colorScheme.onSurface,
                  ),
                ),
              ],
            ),
            const SizedBox(height: 12),
            DropdownButtonFormField<String?>(
              key: const Key('filename_template_dropdown'),
              initialValue: _fileNameTemplate,
              dropdownColor: colorScheme.surfaceContainerHigh,
              decoration: InputDecoration(
                labelText: 'Template',
                isDense: true,
                filled: true,
                fillColor: colorScheme.surfaceContainerHigh.withValues(
                  alpha: 0.3,
                ),
                border: OutlineInputBorder(
                  borderRadius: BorderRadius.circular(10),
                ),
              ),
              hint: const Text('Default'),
              items: [
                const DropdownMenuItem<String?>(
                  value: null,
                  child: Text('Default — %(uploader)s - %(title)s'),
                ),
                ..._predefinedFileNames.map(
                  (t) => DropdownMenuItem<String?>(
                    value: t,
                    child: Text(
                      t,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(fontSize: 13),
                    ),
                  ),
                ),
              ],
              onChanged: _onFileNameTemplateChanged,
            ),
            const SizedBox(height: 12),
            TextField(
              key: const Key('custom_filename_field'),
              controller: _customFileNameController,
              decoration: InputDecoration(
                labelText: 'Custom file name',
                hintText: 'e.g. %(title)s.%(ext)s',
                isDense: true,
                filled: true,
                fillColor: colorScheme.surfaceContainerHigh.withValues(
                  alpha: 0.3,
                ),
                border: OutlineInputBorder(
                  borderRadius: BorderRadius.circular(10),
                ),
                prefixIcon: const Icon(Icons.edit_outlined, size: 18),
                errorText: _fileNameError,
              ),
              style: textTheme.bodyMedium?.copyWith(
                fontFeatures: const [FontFeature.tabularFigures()],
              ),
              onChanged: (_) => _onCustomFileNameChanged(),
            ),
            const SizedBox(height: 6),
            Text(
              'Use yt-dlp placeholders like %(title)s, %(uploader)s, %(ext)s. Leave empty to use the template above.',
              style: textTheme.labelSmall?.copyWith(color: colorScheme.outline),
            ),
          ],
        ),
      ),
    );
  }

  /// Builds optional playlist and command-template selectors for this download.
  Widget _buildPlaylistAndTemplateCard(
    ColorScheme colorScheme,
    TextTheme textTheme,
  ) {
    return Card(
      elevation: 0,
      color: colorScheme.surfaceContainerLowest,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(20),
        side: BorderSide(
          color: colorScheme.outlineVariant.withValues(alpha: 0.25),
        ),
      ),
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Icon(
                  Icons.playlist_add_outlined,
                  size: 20,
                  color: colorScheme.primary,
                ),
                const SizedBox(width: 8),
                Text(
                  'Playlist & Advanced',
                  style: textTheme.titleSmall?.copyWith(
                    fontWeight: FontWeight.w600,
                    color: colorScheme.onSurface,
                  ),
                ),
              ],
            ),
            const SizedBox(height: 12),
            Row(
              mainAxisAlignment: MainAxisAlignment.spaceBetween,
              children: [
                Text('Add to Playlist:', style: textTheme.bodyMedium),
                Semantics(
                  label:
                      'Add to Playlist, ${_selectedPlaylist != null ? _selectedPlaylist!.name : "none"} selected',
                  child: DropdownButton<Playlist?>(
                    value: _selectedPlaylist,
                    dropdownColor: colorScheme.surfaceContainerHigh,
                    underline: const SizedBox.shrink(),
                    hint: const Text('None'),
                    items: [
                      const DropdownMenuItem<Playlist?>(
                        value: null,
                        child: Text('None'),
                      ),
                      ...ref
                          .watch(playlistProvider)
                          .map(
                            (p) => DropdownMenuItem<Playlist?>(
                              value: p,
                              child: Text(p.name),
                            ),
                          ),
                    ],
                    onChanged: (val) => setState(() => _selectedPlaylist = val),
                  ),
                ),
              ],
            ),
            const Divider(height: 16),
            Row(
              mainAxisAlignment: MainAxisAlignment.spaceBetween,
              children: [
                Text('Command Template:', style: textTheme.bodyMedium),
                Semantics(
                  label:
                      'Command Template, ${_selectedTemplate ?? "none"} selected',
                  child: DropdownButton<String?>(
                    value: _selectedTemplate,
                    dropdownColor: colorScheme.surfaceContainerHigh,
                    underline: const SizedBox.shrink(),
                    hint: const Text('None'),
                    items: [
                      const DropdownMenuItem<String?>(
                        value: null,
                        child: Text('None'),
                      ),
                      ...ref
                          .watch(settingsProvider)
                          .customTemplates
                          .map(
                            (t) => DropdownMenuItem<String?>(
                              value: t,
                              child: Text(
                                t.length > 24 ? '${t.substring(0, 24)}…' : t,
                                overflow: TextOverflow.ellipsis,
                              ),
                            ),
                          ),
                    ],
                    onChanged: (val) => setState(() => _selectedTemplate = val),
                  ),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildClipCard(ColorScheme colorScheme, TextTheme textTheme) {
    return Card(
      elevation: 0,
      color: colorScheme.surfaceContainerLowest,
      margin: const EdgeInsets.only(bottom: 12),
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(16),
        side: BorderSide(
          color: _clipValidationError != null
              ? colorScheme.error
              : colorScheme.outlineVariant.withValues(alpha: 0.25),
        ),
      ),
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              mainAxisAlignment: MainAxisAlignment.spaceBetween,
              children: [
                Row(
                  children: [
                    Icon(
                      Icons.content_cut,
                      size: 20,
                      color: _clipEnabled
                          ? colorScheme.primary
                          : colorScheme.outline,
                    ),
                    const SizedBox(width: 8),
                    Text(
                      'Clip / Trim Range',
                      style: textTheme.titleSmall?.copyWith(
                        fontWeight: FontWeight.bold,
                      ),
                    ),
                  ],
                ),
                Switch(
                  key: const Key('clip_range_switch'),
                  value: _clipEnabled,
                  onChanged: (val) {
                    setState(() {
                      _clipEnabled = val;
                      _onClipChanged();
                    });
                  },
                ),
              ],
            ),
            if (_clipEnabled) ...[
              const SizedBox(height: 12),
              Row(
                children: [
                  Expanded(
                    child: TextField(
                      key: const Key('clip_start_field'),
                      controller: _clipStartController,
                      style: textTheme.bodyMedium?.copyWith(
                        fontFeatures: const [FontFeature.tabularFigures()],
                      ),
                      decoration: InputDecoration(
                        labelText: 'Start Time',
                        hintText: '00:00',
                        isDense: true,
                        filled: true,
                        fillColor: colorScheme.surfaceContainerHigh.withValues(
                          alpha: 0.3,
                        ),
                        border: OutlineInputBorder(
                          borderRadius: BorderRadius.circular(10),
                        ),
                        prefixIcon: const Icon(Icons.timer_outlined, size: 18),
                      ),
                      keyboardType: TextInputType.text,
                      onChanged: (_) => _onClipChanged(),
                    ),
                  ),
                  const SizedBox(width: 12),
                  Expanded(
                    child: TextField(
                      key: const Key('clip_end_field'),
                      controller: _clipEndController,
                      style: textTheme.bodyMedium?.copyWith(
                        fontFeatures: const [FontFeature.tabularFigures()],
                      ),
                      decoration: InputDecoration(
                        labelText: 'End Time',
                        hintText: '01:30',
                        isDense: true,
                        filled: true,
                        fillColor: colorScheme.surfaceContainerHigh.withValues(
                          alpha: 0.3,
                        ),
                        border: OutlineInputBorder(
                          borderRadius: BorderRadius.circular(10),
                        ),
                        prefixIcon: const Icon(
                          Icons.timer_off_outlined,
                          size: 18,
                        ),
                      ),
                      keyboardType: TextInputType.text,
                      onChanged: (_) => _onClipChanged(),
                    ),
                  ),
                ],
              ),
              if (_durationSeconds != null) ...[
                const SizedBox(height: 6),
                Text(
                  'Total duration: ${_formatDuration(_durationSeconds)}',
                  style: textTheme.bodySmall?.copyWith(
                    color: colorScheme.outline,
                    fontFeatures: const [FontFeature.tabularFigures()],
                  ),
                ),
              ],
              if (_clipValidationError != null) ...[
                const SizedBox(height: 8),
                Row(
                  children: [
                    Icon(
                      Icons.error_outline,
                      size: 16,
                      color: colorScheme.error,
                    ),
                    const SizedBox(width: 6),
                    Expanded(
                      child: Text(
                        _clipValidationError!,
                        style: textTheme.bodySmall?.copyWith(
                          color: colorScheme.error,
                          fontWeight: FontWeight.w500,
                        ),
                      ),
                    ),
                  ],
                ),
              ],
            ],
          ],
        ),
      ),
    );
  }

  Widget _buildSectionTile({
    required String title,
    required int count,
    required String? selectedLabel,
    required bool initiallyExpanded,
    required ColorScheme colorScheme,
    required TextTheme textTheme,
    required List<Widget> children,
  }) {
    return Padding(
      padding: const EdgeInsets.only(bottom: 12),
      child: ExpansionTile(
        key: PageStorageKey(title),
        initiallyExpanded: initiallyExpanded,
        collapsedShape: const Border(),
        shape: const Border(),
        expansionAnimationStyle: AnimationStyle(
          duration: GrablyticMotion.duration(
            context,
            GrablyticMotion.drawerResize,
          ),
          curve: GrablyticMotion.curve,
        ),
        title: Text(
          '$title ($count)',
          style: textTheme.titleSmall?.copyWith(
            color: colorScheme.onSurface,
            fontWeight: FontWeight.w600,
            letterSpacing: 0,
          ),
        ),
        childrenPadding: const EdgeInsets.fromLTRB(12, 4, 12, 12),
        children: [
          if (children.isEmpty)
            Padding(
              padding: const EdgeInsets.all(12),
              child: Text(
                'No formats match the filter.',
                style: textTheme.labelSmall?.copyWith(
                  color: colorScheme.outline,
                ),
              ),
            )
          else
            ...children,
          if (selectedLabel != null)
            ExpansionTile(
              key: const PageStorageKey('selected-stream-id'),
              title: const Text('Selected stream ID'),
              children: [
                Padding(
                  padding: const EdgeInsets.all(GrablyticSpacing.md),
                  child: SelectableText(
                    selectedLabel,
                    key: const PageStorageKey('stream-id-text'),
                    style: textTheme.mono,
                  ),
                ),
              ],
            ),
        ],
      ),
    );
  }

  Widget _buildFormatRow(
    Map<String, dynamic> fmt,
    bool isVideo,
    ColorScheme colors,
    TextTheme text,
  ) {
    final id = fmt['format_id'] as String;
    final selected = isVideo
        ? _selectedVideoFormat == id
        : _selectedAudioFormat == id;
    return _streamRow(fmt, isVideo, selected, colors, text, () {
      setState(() {
        _selectedMuxedFormat = null;
        if (isVideo) {
          _selectedVideoFormat = selected ? null : id;
        } else {
          _selectedAudioFormat = selected && _selectedVideoFormat != null
              ? null
              : id;
        }
      });
    });
  }

  Widget _buildMuxedFormatRow(
    Map<String, dynamic> fmt,
    ColorScheme colors,
    TextTheme text,
  ) {
    final id = fmt['format_id'] as String;
    return _streamRow(fmt, true, _selectedMuxedFormat == id, colors, text, () {
      setState(() {
        _selectedMuxedFormat = id;
        _selectedVideoFormat = null;
        _selectedAudioFormat = null;
      });
    });
  }

  Widget _streamRow(
    Map<String, dynamic> format,
    bool video,
    bool selected,
    ColorScheme colors,
    TextTheme text,
    VoidCallback onTap,
  ) {
    final height = format['height'];
    final width = format['width'];
    final codec = format[video ? 'vcodec' : 'acodec']
        ?.toString()
        .split('.')
        .first;
    final bitrate = format['abr'] ?? format['tbr'];
    final fps = format['fps'];
    final size = format['filesize'] ?? format['filesize_approx'];
    final range = format['dynamic_range'];
    final title = video
        ? (height is num
              ? (width is num && width < height
                    ? '$width × $height'
                    : '${height}p')
              : 'Video stream')
        : (codec == null ? 'Audio stream' : '${codec.toUpperCase()} audio');
    final detail = [
      if (video && codec != null) codec.toUpperCase(),
      if (format['ext'] case final String ext) ext.toUpperCase(),
      if (fps is num && fps > 0) '${fps.toInt()} fps',
      if (bitrate is num && bitrate > 0) '${bitrate.toInt()} kbps',
      if (format['is_hdr'] == true)
        range is String && range.isNotEmpty && range != 'SDR' ? range : 'HDR',
      if (size is num && size >= 1) _formatSize(size.toInt()),
    ].join(' · ');
    return Semantics(
      selected: selected,
      child: ListTile(
        selected: selected,
        selectedTileColor: colors.surfaceContainer,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(GrablyticRadii.sm),
        ),
        leading: Icon(
          selected ? Icons.radio_button_checked : Icons.radio_button_unchecked,
        ),
        title: Text(title, style: text.componentTitle),
        subtitle: Text(
          detail,
          style: text.mono.copyWith(color: colors.onSurfaceVariant),
        ),
        onTap: onTap,
      ),
    );
  }

  Widget _buildPlaceholderView(ColorScheme colorScheme, TextTheme textTheme) {
    final shimmerBase = colorScheme.surfaceContainerHigh;
    final shimmerHighlight = colorScheme.surfaceContainerHighest;

    return SingleChildScrollView(
      padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 16),
      child: Shimmer.fromColors(
        baseColor: shimmerBase,
        highlightColor: shimmerHighlight,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            // Hero header card placeholder
            Container(
              margin: const EdgeInsets.only(bottom: 16),
              padding: const EdgeInsets.all(14),
              decoration: BoxDecoration(
                color: shimmerBase.withValues(alpha: 0.3),
                borderRadius: BorderRadius.circular(16),
              ),
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Container(
                    width: 112,
                    height: 64,
                    decoration: BoxDecoration(
                      color: shimmerBase,
                      borderRadius: BorderRadius.circular(12),
                    ),
                  ),
                  const SizedBox(width: 12),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Container(
                          height: 18,
                          width: double.infinity,
                          decoration: BoxDecoration(
                            color: shimmerBase,
                            borderRadius: BorderRadius.circular(4),
                          ),
                        ),
                        const SizedBox(height: 6),
                        Container(
                          height: 12,
                          width: 180,
                          decoration: BoxDecoration(
                            color: shimmerBase,
                            borderRadius: BorderRadius.circular(4),
                          ),
                        ),
                        const SizedBox(height: 8),
                        Container(
                          height: 14,
                          width: 140,
                          decoration: BoxDecoration(
                            color: shimmerBase,
                            borderRadius: BorderRadius.circular(4),
                          ),
                        ),
                      ],
                    ),
                  ),
                ],
              ),
            ),
            // Mode toggle placeholder
            Container(
              height: 40,
              width: double.infinity,
              decoration: BoxDecoration(
                color: shimmerBase,
                borderRadius: BorderRadius.circular(20),
              ),
            ),
            const SizedBox(height: 16),
            // Filter search box placeholder
            Container(
              height: 44,
              width: double.infinity,
              decoration: BoxDecoration(
                color: shimmerBase,
                borderRadius: BorderRadius.circular(14),
              ),
            ),
            const SizedBox(height: 24),
            // Section 1 header placeholder
            Container(
              height: 16,
              width: 140,
              decoration: BoxDecoration(
                color: shimmerBase,
                borderRadius: BorderRadius.circular(4),
              ),
            ),
            const SizedBox(height: 12),
            // 3 format cards placeholders (non-interactive)
            for (int i = 0; i < 3; i++) ...[
              Container(
                margin: const EdgeInsets.only(bottom: 8),
                padding: const EdgeInsets.symmetric(
                  horizontal: 16,
                  vertical: 14,
                ),
                decoration: BoxDecoration(
                  color: shimmerBase,
                  borderRadius: BorderRadius.circular(14),
                ),
                child: Row(
                  children: [
                    Container(
                      width: 20,
                      height: 20,
                      decoration: BoxDecoration(
                        shape: BoxShape.circle,
                        color: shimmerHighlight,
                      ),
                    ),
                    const SizedBox(width: 12),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Container(
                            height: 14,
                            width: 120,
                            decoration: BoxDecoration(
                              color: shimmerHighlight,
                              borderRadius: BorderRadius.circular(4),
                            ),
                          ),
                          const SizedBox(height: 6),
                          Container(
                            height: 11,
                            width: 180,
                            decoration: BoxDecoration(
                              color: shimmerHighlight,
                              borderRadius: BorderRadius.circular(4),
                            ),
                          ),
                        ],
                      ),
                    ),
                  ],
                ),
              ),
            ],
            const SizedBox(height: 24),
            // Disabled Download Now button placeholder
            SizedBox(
              width: double.infinity,
              child: ElevatedButton(
                onPressed: null,
                style: ElevatedButton.styleFrom(
                  padding: const EdgeInsets.symmetric(vertical: 16),
                  shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(14),
                  ),
                ),
                child: const Text('Download Now'),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// The route owns playback so closing the drawer also releases the decoder.
class _MediaPreview extends StatefulWidget {
  const _MediaPreview({required this.stream, required this.thumbnail});

  final Map<String, dynamic>? stream;
  final String thumbnail;

  @override
  State<_MediaPreview> createState() => _MediaPreviewState();
}

class _MediaPreviewState extends State<_MediaPreview> {
  VideoPlayerController? _controller;
  bool _loading = false;
  bool _failed = false;

  bool get _supportsPlayback =>
      kIsWeb ||
      switch (defaultTargetPlatform) {
        TargetPlatform.android ||
        TargetPlatform.iOS ||
        TargetPlatform.macOS => true,
        _ => false,
      };

  Future<void> _startPlayback() async {
    final stream = widget.stream;
    final rawUrl = stream?['url'];
    if (!_supportsPlayback || _loading || rawUrl is! String || rawUrl.isEmpty) {
      return;
    }
    final rawHeaders = stream?['headers'];
    final headers = <String, String>{
      if (rawHeaders is Map)
        for (final entry in rawHeaders.entries)
          if (entry.key != null && entry.value != null)
            entry.key.toString(): entry.value.toString(),
    };

    setState(() => _loading = true);
    try {
      final controller = VideoPlayerController.networkUrl(
        Uri.parse(rawUrl),
        httpHeaders: headers,
      );
      _controller = controller;
      await controller.initialize();
      if (!mounted) return;
      await controller.play();
    } on Exception {
      if (mounted) {
        _controller?.dispose();
        _controller = null;
        _failed = true;
      }
    } on UnimplementedError {
      if (mounted) {
        _controller?.dispose();
        _controller = null;
        _failed = true;
      }
    } finally {
      if (mounted) setState(() => _loading = false);
    }
  }

  @override
  void dispose() {
    _controller?.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final controller = _controller;
    final rawUrl = widget.stream?['url'];
    final previewAvailable =
        _supportsPlayback && rawUrl is String && rawUrl.isNotEmpty && !_failed;
    return Padding(
      padding: const EdgeInsets.all(GrablyticSpacing.lg),
      child: controller != null && controller.value.isInitialized && !_loading
          ? ValueListenableBuilder<VideoPlayerValue>(
              valueListenable: controller,
              builder: (context, value, child) => Column(
                children: [
                  Expanded(
                    child: Center(
                      child: value.hasError
                          ? const Text('This stream could not be played.')
                          : AspectRatio(
                              aspectRatio: value.aspectRatio,
                              child: VideoPlayer(controller),
                            ),
                    ),
                  ),
                  if (!value.hasError)
                    IconButton(
                      tooltip: value.isPlaying
                          ? 'Pause preview'
                          : 'Play preview',
                      onPressed: value.isPlaying
                          ? controller.pause
                          : controller.play,
                      icon: Icon(
                        value.isPlaying ? Icons.pause : Icons.play_arrow,
                      ),
                    ),
                ],
              ),
            )
          : Column(
              children: [
                Expanded(
                  child: Center(
                    child: widget.thumbnail.isEmpty
                        ? const Icon(Icons.movie_outlined)
                        : Image.network(
                            widget.thumbnail,
                            cacheWidth: thumbCacheWidthFor(360),
                            fit: BoxFit.contain,
                            errorBuilder: (_, _, _) =>
                                const Icon(Icons.broken_image_outlined),
                          ),
                  ),
                ),
                if (_loading)
                  const CircularProgressIndicator()
                else if (previewAvailable)
                  TextButton.icon(
                    onPressed: _startPlayback,
                    icon: const Icon(Icons.play_arrow),
                    label: const Text('Preview Stream'),
                  )
                else
                  const Text('Playback unavailable'),
              ],
            ),
    );
  }
}
