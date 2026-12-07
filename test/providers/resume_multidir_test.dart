import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:grablytic/core/engine/engine_provider.dart';
import 'package:grablytic/core/engine/mock_engine_service.dart';
import 'package:grablytic/providers/download_provider.dart';
import 'package:grablytic/providers/resume_provider.dart';
import 'package:grablytic/providers/settings_provider.dart';

import 'package:path/path.dart' as p;

class _MultiDirMockEngine extends MockEngineService {
  final Map<String, List<Map<String, dynamic>>> dirCandidates = {};
  final Map<String, Map<String, dynamic>> dirMeta = {};
  final List<String> scannedDirs = [];

  @override
  Future<Map<String, dynamic>> scanResumeCandidates({required String cacheDir}) async {
    scannedDirs.add(cacheDir);
    for (final entry in dirCandidates.entries) {
      if (p.canonicalize(entry.key) == p.canonicalize(cacheDir)) {
        return {
          'success': true,
          'candidates': entry.value,
          ...?dirMeta[entry.key],
        };
      }
    }
    return {
      'success': true,
      'candidates': dirCandidates[cacheDir] ?? [],
    };
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('ResumeNotifier Multi-Directory & Active Filter Tests', () {
    late Directory tempCache;
    late Directory tempDownload;

    setUp(() async {
      tempCache = await Directory.systemTemp.createTemp('cache_test');
      tempDownload = await Directory.systemTemp.createTemp('dl_test');
    });

    tearDown(() async {
      try {
        await tempCache.delete(recursive: true);
      } catch (_) {}
      try {
        await tempDownload.delete(recursive: true);
      } catch (_) {}
    });

    test('scan discovers candidates in both cacheDir and downloadDir', () async {
      final mockEngine = _MultiDirMockEngine();
      final cacheFile = '${tempCache.path}/cache_video.part';
      final dlFile = '${tempDownload.path}/dl_video.part';

      mockEngine.dirCandidates[tempCache.path] = [
        {
          'filename': 'cache_video.part',
          'filepath': cacheFile,
          'size_bytes': 100,
          'age_seconds': 10,
          'likely_url': 'https://x.test/c',
          'expired': false,
        }
      ];
      mockEngine.dirCandidates[tempDownload.path] = [
        {
          'filename': 'dl_video.part',
          'filepath': dlFile,
          'size_bytes': 200,
          'age_seconds': 20,
          'likely_url': 'https://x.test/d',
          'expired': false,
        }
      ];

      SharedPreferences.setMockInitialValues({});
      final prefs = await SharedPreferences.getInstance();

      late ResumeNotifier notifier;
      final container = ProviderContainer(overrides: [
        sharedPreferencesProvider.overrideWithValue(prefs),
        engineProvider.overrideWithValue(mockEngine),
        downloadProvider.overrideWith((ref) => DownloadNotifier(mockEngine)),
        resumeProvider.overrideWith((ref) => ResumeNotifier(
              ref,
              resolveCacheDir: () async => tempCache.path,
              resolveDownloadDir: () async => tempDownload.path,
            )),
      ]);
      addTearDown(container.dispose);

      notifier = container.read(resumeProvider.notifier);

      await notifier.scan();
      final candidates = notifier.state.value ?? [];

      expect(candidates, hasLength(2));
      final paths = candidates.map((c) => c.filepath).toSet();
      expect(paths.contains(cacheFile), isTrue);
      expect(paths.contains(dlFile), isTrue);
    });

    test('scan filters out active in-progress downloads', () async {
      final mockEngine = _MultiDirMockEngine();
      final activeFile = '${tempDownload.path}/active.mp4.part';
      final idleFile = '${tempDownload.path}/idle.mp4.part';

      mockEngine.dirCandidates[tempDownload.path] = [
        {
          'filename': 'active.mp4.part',
          'filepath': activeFile,
          'size_bytes': 500,
          'age_seconds': 5,
          'likely_url': 'https://x.test/active',
          'expired': false,
        },
        {
          'filename': 'idle.mp4.part',
          'filepath': idleFile,
          'size_bytes': 300,
          'age_seconds': 50,
          'likely_url': 'https://x.test/idle',
          'expired': false,
        }
      ];

      SharedPreferences.setMockInitialValues({});
      final prefs = await SharedPreferences.getInstance();

      final container = ProviderContainer(overrides: [
        sharedPreferencesProvider.overrideWithValue(prefs),
        engineProvider.overrideWithValue(mockEngine),
        downloadProvider.overrideWith((ref) => DownloadNotifier(mockEngine)),
        resumeProvider.overrideWith((ref) => ResumeNotifier(
              ref,
              resolveCacheDir: () async => tempCache.path,
              resolveDownloadDir: () async => tempDownload.path,
            )),
      ]);
      addTearDown(container.dispose);

      // Add active download to downloadProvider
      container.read(downloadProvider.notifier).addDownload(
            DownloadItem(
              id: 'd1',
              title: 'Active Download',
              url: 'https://x.test/active',
              status: 'downloading',
              filePath: '${tempDownload.path}/active.mp4',
            ),
          );

      final notifier = container.read(resumeProvider.notifier);

      await notifier.scan();
      final candidates = notifier.state.value ?? [];

      // Active download must be filtered out
      expect(candidates, hasLength(1));
      expect(candidates.single.filepath, idleFile);
    });

    test('scan deduplicates symlinked directories and tracks truncation counts', () async {
      final mockEngine = _MultiDirMockEngine();
      final symlinkDir = Directory('${tempCache.parent.path}/symlink_${DateTime.now().microsecondsSinceEpoch}');
      final link = Link(symlinkDir.path)..createSync(tempCache.path);
      addTearDown(() async {
        try {
          await link.delete();
        } catch (_) {}
      });

      final file = '${tempCache.path}/shared.mp4.part';
      await File(file).writeAsString('data');
      mockEngine.dirCandidates[tempCache.path] = [
        {
          'filename': 'shared.mp4.part',
          'filepath': file,
          'size_bytes': 4,
          'age_seconds': 15,
          'likely_url': 'https://x.test/shared',
          'expired': false,
        }
      ];
      mockEngine.dirMeta[tempCache.path] = {
        'total': 75,
        'truncated': true,
      };

      SharedPreferences.setMockInitialValues({});
      final prefs = await SharedPreferences.getInstance();
      final container = ProviderContainer(overrides: [
        sharedPreferencesProvider.overrideWithValue(prefs),
        engineProvider.overrideWithValue(mockEngine),
        downloadProvider.overrideWith((ref) => DownloadNotifier(mockEngine)),
        resumeProvider.overrideWith((ref) => ResumeNotifier(
              ref,
              resolveCacheDir: () async => tempCache.path,
              resolveDownloadDir: () async => link.path,
            )),
      ]);
      addTearDown(container.dispose);

      final notifier = container.read(resumeProvider.notifier);
      await notifier.scan();

      expect(mockEngine.scannedDirs, hasLength(1));
      expect(notifier.state.value, hasLength(1));
      expect(notifier.totalFound, 75);
      expect(notifier.isTruncated, isTrue);

      // Concurrent/duplicate dismiss must decrement totalFound only once.
      await Future.wait([
        notifier.dismiss(notifier.state.value!.single),
        notifier.dismiss(notifier.state.value!.single),
      ]);
      expect(notifier.state.value, isEmpty);
      expect(notifier.totalFound, 74);
    });

    test('nested overlapping dirs exclude duplicate candidates from totalFound',
        () async {
      final nestedCache = Directory('${tempDownload.path}/nested_cache')
        ..createSync();
      final sharedFile = '${nestedCache.path}/overlap.mp4.part';
      await File(sharedFile).writeAsString('data');

      final mockEngine = _MultiDirMockEngine();
      final item = {
        'filename': 'overlap.mp4.part',
        'filepath': sharedFile,
        'size_bytes': 4,
        'age_seconds': 15,
        'likely_url': 'https://x.test/overlap',
        'expired': false,
      };
      mockEngine.dirCandidates[nestedCache.path] = [item];
      mockEngine.dirMeta[nestedCache.path] = {'total': 1, 'truncated': false};
      mockEngine.dirCandidates[tempDownload.path] = [item];
      mockEngine.dirMeta[tempDownload.path] = {'total': 1, 'truncated': false};

      SharedPreferences.setMockInitialValues({});
      final prefs = await SharedPreferences.getInstance();
      final container = ProviderContainer(overrides: [
        sharedPreferencesProvider.overrideWithValue(prefs),
        engineProvider.overrideWithValue(mockEngine),
        downloadProvider.overrideWith((ref) => DownloadNotifier(mockEngine)),
        resumeProvider.overrideWith((ref) => ResumeNotifier(
              ref,
              resolveCacheDir: () async => nestedCache.path,
              resolveDownloadDir: () async => tempDownload.path,
            )),
      ]);
      addTearDown(container.dispose);

      final notifier = container.read(resumeProvider.notifier);
      await notifier.scan();

      expect(notifier.state.value, hasLength(1));
      expect(notifier.totalFound, 1);
      expect(notifier.isTruncated, isFalse);
    });
  });
}
