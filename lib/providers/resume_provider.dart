import 'dart:io';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import '../core/engine/engine_provider.dart';
import '../core/utils/app_logger.dart';
import '../core/utils/trust_boundary.dart';
import 'download_provider.dart';
import 'settings_provider.dart';

/// Remove one trailing '.part' only; the sibling '.info.json' path is derived
/// from the original filename without changing embedded '.part' segments.
///
/// replaceAll would mangle names like 'my.part.video.f137.part' and orphan
/// the real sidecar on dismiss/delete. This mirrors the engine helper.
String stripPartSuffix(String path) =>
    path.endsWith('.part') ? path.substring(0, path.length - 5) : path;

bool _isPathInAllowedDirs(String path, List<String> allowedDirs) {
  for (final dir in allowedDirs) {
    if (dir.isNotEmpty && isPathWithinDir(path, dir)) {
      return true;
    }
  }
  return false;
}

class ResumeCandidate {
  final String filename;
  final String filepath;
  final int sizeBytes;
  final int ageSeconds;
  final String? likelyUrl;
  final bool expired;
  final int attempts;
  final bool exhausted;
  final bool hasAria2Control;

  ResumeCandidate({
    required this.filename,
    required this.filepath,
    required this.sizeBytes,
    required this.ageSeconds,
    this.likelyUrl,
    required this.expired,
    this.attempts = 0,
    this.exhausted = false,
    this.hasAria2Control = false,
  });

  /// Defensive JSON parser enforcing the trust boundary.
  ///
  /// Returns null if the JSON is malformed, missing required fields, or if
  /// the path fails validation (relative, path traversal, missing '.part', or
  /// outside [allowedDirs] if specified).
  static ResumeCandidate? fromJson(
    Map<String, dynamic> json, {
    List<String>? allowedDirs,
  }) {
    try {
      final rawPath = json['filepath'];
      if (rawPath is! String || rawPath.trim().isEmpty) return null;

      final cleanPath = sanitizeEngineFilePath(rawPath);
      if (cleanPath == null) return null;
      if (!cleanPath.endsWith('.part')) return null;

      if (allowedDirs != null && allowedDirs.isNotEmpty) {
        if (!_isPathInAllowedDirs(cleanPath, allowedDirs)) {
          return null;
        }
      }

      final rawName = json['filename'];
      final filename = (rawName is String && rawName.trim().isNotEmpty)
          ? sanitizeExportFileName(rawName, fallback: p.basename(cleanPath))
          : p.basename(cleanPath);

      final sizeBytes = json['size_bytes'];
      final ageSeconds = json['age_seconds'];
      final likelyUrl = json['likely_url'];
      final expired = json['expired'];
      final rawAttempts = json['attempts'];
      final attempts = rawAttempts is num ? rawAttempts.toInt() : 0;
      final rawExhausted = json['exhausted'];
      final exhausted =
          rawExhausted is bool ? rawExhausted : attempts >= 3;
      final rawAria2 = json['has_aria2_control'];
      final hasAria2Control = rawAria2 is bool ? rawAria2 : false;

      return ResumeCandidate(
        filename: filename,
        filepath: cleanPath,
        sizeBytes: sizeBytes is num ? sizeBytes.toInt() : 0,
        ageSeconds: ageSeconds is num ? ageSeconds.toInt() : 0,
        likelyUrl: likelyUrl is String && likelyUrl.isNotEmpty ? likelyUrl : null,
        expired: expired is bool ? expired : false,
        attempts: attempts,
        exhausted: exhausted,
        hasAria2Control: hasAria2Control,
      );
    } catch (_) {
      return null;
    }
  }
}

class ResumeNotifier extends StateNotifier<AsyncValue<List<ResumeCandidate>>> {
  final Ref _ref;
  final Future<String> Function()? resolveCacheDir;
  final Future<String?> Function()? resolveDownloadDir;
  final List<DownloadItem> Function()? resolveActiveDownloads;

  ResumeNotifier(
    this._ref, {
    this.resolveCacheDir,
    this.resolveDownloadDir,
    this.resolveActiveDownloads,
  }) : super(const AsyncValue.loading());

  bool _hasScanned = false;
  int _totalFound = 0;
  bool _isTruncated = false;

  /// Total candidates reported across scanned roots before the per-scan cap.
  int get totalFound => _totalFound;

  /// Whether any scanned directory hit the per-scan result limit.
  bool get isTruncated => _isTruncated;

  /// Runs the scan unless one has already run this session.
  ///
  /// The constructor used to call `scan()` unconditionally (#91). That made
  /// merely *constructing* this notifier start the engine — and
  /// `downloadProvider` reads it, so the engine started on the first frame
  /// of every launch whether or not the interrupted-downloads card was even
  /// rendered. Home now calls this once the engine is already up.
  Future<void> scanIfNeeded() {
    if (_hasScanned) return Future<void>.value();
    return scan();
  }

  Future<List<String>> _rawConfiguredDirs() async {
    final dirs = <String>[];
    try {
      if (resolveCacheDir != null) {
        final d = await resolveCacheDir!();
        if (d.isNotEmpty) dirs.add(d);
      } else {
        final d = (await getTemporaryDirectory()).path;
        if (d.isNotEmpty) dirs.add(d);
      }
    } catch (_) {}

    try {
      final dl = resolveDownloadDir != null
          ? await resolveDownloadDir!()
          : _ref.read(settingsProvider).downloadPath;
      if (dl != null && dl.isNotEmpty) dirs.add(dl);
    } catch (_) {}
    return dirs;
  }

  Future<List<String>> _allowedDirectories([List<String>? configuredDirs]) async {
    final dirs = configuredDirs ?? await _rawConfiguredDirs();
    final canonical = <String>[];
    for (final d in dirs) {
      final norm = p.normalize(p.absolute(d));
      canonical.add(norm);
      try {
        final dirObj = Directory(norm);
        if (dirObj.existsSync()) {
          canonical.add(p.normalize(dirObj.resolveSymbolicLinksSync()));
        }
      } catch (_) {}
    }
    return canonical.toSet().toList();
  }

  List<String> _scanRootsFromConfigured(List<String> dirs) {
    final seenReal = <String>{};
    final roots = <String>[];
    for (final d in dirs) {
      final norm = p.normalize(p.absolute(d));
      var real = norm;
      try {
        final dirObj = Directory(norm);
        if (dirObj.existsSync()) {
          real = p.normalize(dirObj.resolveSymbolicLinksSync());
        }
      } on FileSystemException {
        // Unresolved path falls back to normalized literal for dedup.
      }
      if (seenReal.add(real)) {
        roots.add(norm);
      }
    }
    return roots;
  }

  String _canonicalCandidatePath(String filepath) {
    try {
      final file = File(filepath);
      if (file.existsSync()) {
        return p.normalize(file.resolveSymbolicLinksSync());
      }
      final parent = file.parent;
      if (parent.existsSync()) {
        return p.join(
          p.normalize(parent.resolveSymbolicLinksSync()),
          p.basename(filepath),
        );
      }
    } on FileSystemException {
      // Fall through to normalized path when filesystem resolution is unavailable.
    }
    return p.normalize(filepath);
  }

  Future<void> scan() async {
    _hasScanned = true;
    _totalFound = 0;
    _isTruncated = false;
    state = const AsyncValue.loading();
    try {
      final configuredDirs = await _rawConfiguredDirs();
      final allowedDirs = await _allowedDirectories(configuredDirs);
      final scanRoots = _scanRootsFromConfigured(configuredDirs);
      final engine = _ref.read(engineProvider);
      final List<ResumeCandidate> candidatesList = [];
      final Set<String> seenPaths = {};
      var totalReported = 0;
      var preDedupEligibleCount = 0;
      var anyTruncated = false;

      for (final dir in scanRoots) {
        if (dir.isEmpty) continue;
        try {
          final result = await engine.scanResumeCandidates(cacheDir: dir);
          if (result['success'] == true) {
            final rawList = result['candidates'] as List? ?? [];
            final rawTotal = result['total'];
            totalReported += rawTotal is num ? rawTotal.toInt() : rawList.length;
            if (result['truncated'] == true) {
              anyTruncated = true;
            }
            for (final item in rawList) {
              if (item is! Map) continue;
              final candidate = ResumeCandidate.fromJson(
                Map<String, dynamic>.from(item),
                allowedDirs: allowedDirs,
              );
              if (candidate != null) {
                preDedupEligibleCount++;
                if (seenPaths.add(_canonicalCandidatePath(candidate.filepath))) {
                  candidatesList.add(candidate);
                }
              }
            }
          }
        } catch (e) {
          AppLogger.warn('Scan skipped for $dir: $e', tag: 'resume');
        }
      }

      final duplicateCount = preDedupEligibleCount - candidatesList.length;
      if (duplicateCount > 0) {
        totalReported =
            totalReported > duplicateCount ? totalReported - duplicateCount : 0;
      }

      // Filter out candidates matching active in-progress or pending downloads
      try {
        final downloads = resolveActiveDownloads != null
            ? resolveActiveDownloads!()
            : _ref.read(downloadProvider);
        final activePaths = <String>{};
        for (final d in downloads) {
          if (d.status == 'downloading' ||
              d.status == 'pending' ||
              d.status == 'cancelling') {
            final fp = d.filePath;
            if (fp != null && fp.isNotEmpty) {
              activePaths.add(_canonicalCandidatePath(fp));
              activePaths.add(_canonicalCandidatePath('$fp.part'));
            }
          }
        }
        final beforeFilter = candidatesList.length;
        candidatesList.removeWhere((c) {
          final canonical = _canonicalCandidatePath(c.filepath);
          final canonicalBase = _canonicalCandidatePath(stripPartSuffix(c.filepath));
          return activePaths.contains(canonical) ||
              activePaths.contains(canonicalBase);
        });
        final filteredOut = beforeFilter - candidatesList.length;
        if (totalReported >= filteredOut) {
          totalReported -= filteredOut;
        }
      } catch (_) {}

      _totalFound = totalReported > candidatesList.length
          ? totalReported
          : candidatesList.length;
      _isTruncated = anyTruncated || _totalFound > candidatesList.length;
      state = AsyncValue.data(candidatesList);
    } catch (e, stack) {
      state = AsyncValue.error(e, stack);
    }
  }

  Future<bool> _deleteIfContained(
    String rawPath,
    List<String> allowedDirs, {
    String label = 'file',
  }) async {
    final safePath = sanitizeEngineFilePath(rawPath);
    if (safePath == null || !_isPathInAllowedDirs(safePath, allowedDirs)) {
      AppLogger.warn('$label outside allowed dirs: $rawPath', tag: 'resume');
      return false;
    }
    final target = File(safePath);
    if (!await target.exists()) return true;
    try {
      final realPath = await target.resolveSymbolicLinks();
      if (_isPathInAllowedDirs(realPath, allowedDirs)) {
        await target.delete();
        return !await target.exists();
      }
      AppLogger.warn(
        '$label realpath outside allowed dirs: $realPath',
        tag: 'resume',
      );
      return false;
    } on FileSystemException catch (e) {
      AppLogger.warn('$label delete failed ($safePath): $e', tag: 'resume');
      return false;
    }
  }

  Future<bool> _deleteCandidateFiles(ResumeCandidate candidate) async {
    final cleanPath = sanitizeEngineFilePath(candidate.filepath);
    if (cleanPath == null || !cleanPath.endsWith('.part')) {
      AppLogger.warn('Delete refused: invalid path: ${candidate.filepath}', tag: 'resume');
      return false;
    }

    final allowedDirs = await _allowedDirectories();
    if (!_isPathInAllowedDirs(cleanPath, allowedDirs)) {
      AppLogger.warn('Delete refused: path outside allowed dirs: $cleanPath', tag: 'resume');
      return false;
    }

    final base = stripPartSuffix(cleanPath);
    // 1. Delete .part payload
    final partDeleted = await _deleteIfContained(
      cleanPath,
      allowedDirs,
      label: 'Delete',
    );
    // 2. Delete .info.json sidecar
    final infoDeleted = await _deleteIfContained(
      '$base.info.json',
      allowedDirs,
      label: 'Sidecar',
    );
    // 3. Delete aria2c control file (<file>.part.aria2) if present
    final aria2Deleted = await _deleteIfContained(
      '$cleanPath.aria2',
      allowedDirs,
      label: 'Aria2 control',
    );
    // 4. Delete yt-dlp fragment state (<file>.ytdl) and legacy <file>.part.ytdl
    final ytdlDeleted = await _deleteIfContained(
      '$base.ytdl',
      allowedDirs,
      label: 'Ytdl state',
    );
    final legacyYtdlDeleted = await _deleteIfContained(
      '${candidate.filepath}.ytdl',
      allowedDirs,
      label: 'Legacy ytdl state',
    );

    final cleaned = partDeleted &&
        infoDeleted &&
        aria2Deleted &&
        ytdlDeleted &&
        legacyYtdlDeleted;
    if (!cleaned) {
      return false;
    }

    // 5. Clear strike count only once local files are removed so a fresh
    // download at the same path does not inherit stale exhaustion.
    String? strikeDir;
    for (final d in allowedDirs) {
      if (isPathWithinDir(cleanPath, d)) {
        strikeDir = d;
        break;
      }
    }
    strikeDir ??= resolveCacheDir != null
        ? await resolveCacheDir!()
        : (await getTemporaryDirectory()).path;
    try {
      await _ref.read(engineProvider).reportResumeAttempt(
            cacheDir: strikeDir,
            filepath: cleanPath,
            success: true,
          );
    } on Exception catch (e) {
      AppLogger.warn('Strike reset failed ($cleanPath): $e', tag: 'resume');
    }
    return true;
  }

  Future<bool> dismiss(ResumeCandidate candidate) => deleteFileOnly(candidate);

  Future<bool> deleteFileOnly(ResumeCandidate candidate) async {
    final deleted = await _deleteCandidateFiles(candidate);
    if (deleted) {
      removeCandidateFromList(candidate);
    }
    return deleted;
  }

  void removeCandidateFromList(ResumeCandidate candidate) {
    final currentList = state.value ?? [];
    final next = currentList.where((c) => c.filepath != candidate.filepath).toList();
    final removed = currentList.length - next.length;
    if (removed > 0) {
      _totalFound = _totalFound >= removed ? _totalFound - removed : 0;
    }
    if (_totalFound < next.length) {
      _totalFound = next.length;
    }
    _isTruncated = _totalFound > next.length;
    state = AsyncValue.data(next);
  }

  /// Claim a resume candidate for restart.
  ///
  /// Returns the [ResumeCandidate.likelyUrl] to re-open in the format flow
  /// and drops the candidate from the list, or null when there is nothing
  /// resumable (missing URL, expired stream URLs, or exhausted attempts).
  /// Keeping the engine restart in the format flow preserves yt-dlp
  /// `continuedl` resume-by-filename without inventing Range logic here.
  ///
  /// Stashes url -> filepath so [reportAttempt] can count terminal outcomes;
  /// the stash is one-shot per resume tap.
  final Map<String, String> _resumeOrigins = {};

  Future<String?> resumeDownload(ResumeCandidate candidate) async {
    final url = candidate.likelyUrl;
    if (url == null ||
        url.isEmpty ||
        candidate.expired ||
        candidate.exhausted) {
      return null;
    }
    _resumeOrigins[url] = candidate.filepath;
    removeCandidateFromList(candidate);
    return url;
  }

  /// Records one resume outcome for a previously stashed [url].
  /// Unknown urls (normal downloads) are a silent no-op. Never throws.
  /// [cacheDir] overrides directory resolution (tests; production passes
  /// nothing and the temp dir is resolved like [scan] does).
  Future<void> reportAttempt(
      {required String url, required bool success, String? cacheDir}) async {
    final filepath = _resumeOrigins.remove(url);
    if (filepath == null) return;
    try {
      String? dir = cacheDir;
      if (dir == null) {
        final allowed = await _allowedDirectories();
        for (final d in allowed) {
          if (isPathWithinDir(filepath, d)) {
            dir = d;
            break;
          }
        }
        dir ??= (resolveCacheDir != null
            ? await resolveCacheDir!()
            : (await getTemporaryDirectory()).path);
      }
      final engine = _ref.read(engineProvider);
      await engine.reportResumeAttempt(
          cacheDir: dir, filepath: filepath, success: success);
    } catch (_) {}
  }
}

final resumeProvider = StateNotifierProvider<ResumeNotifier, AsyncValue<List<ResumeCandidate>>>((ref) {
  return ResumeNotifier(
    ref,
    resolveDownloadDir: () async => ref.read(settingsProvider).downloadPath,
  );
});
