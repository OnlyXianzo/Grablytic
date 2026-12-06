import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:grablytic/core/database/download_history_db.dart';
import 'package:grablytic/core/engine/desktop_engine_service.dart';
import 'package:grablytic/core/storage/cookie_secret_store.dart';
import 'package:grablytic/core/utils/crash_reports.dart';
import 'package:grablytic/core/utils/github_reporter.dart';
import 'package:grablytic/core/utils/pending_report.dart';
import 'package:grablytic/main.dart' show migrateLegacyCrashForTesting;
import 'package:grablytic/providers/settings_provider.dart';

import '../../support/fake_proxy_secret_store.dart';

class _CrashingProcess implements Process {
  final Completer<int> _exitCompleter = Completer<int>();

  @override
  int get pid => 88137;

  @override
  Future<int> get exitCode => _exitCompleter.future;

  @override
  Stream<List<int>> get stdout => const Stream.empty();

  @override
  Stream<List<int>> get stderr => const Stream.empty();

  @override
  IOSink get stdin => throw UnimplementedError();

  @override
  bool kill([ProcessSignal signal = ProcessSignal.sigterm]) {
    if (!_exitCompleter.isCompleted) {
      _exitCompleter.complete(-15);
    }
    return true;
  }

  void completeExit(int code) {
    if (!_exitCompleter.isCompleted) {
      _exitCompleter.complete(code);
    }
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  databaseFactory = databaseFactoryFfi;

  late Directory tempDir;

  setUp(() async {
    await DownloadHistoryDb.instance.closeForTesting();
    CrashReports.instance = null;
    tempDir = await Directory.systemTemp.createTemp('v005_upgrade_test_');
    DownloadHistoryDb.dbPathForTesting = p.join(tempDir.path, 'grablytic.db');
  });

  tearDown(() async {
    CrashReports.instance = null;
    await DownloadHistoryDb.instance.closeForTesting();
    DownloadHistoryDb.dbPathForTesting = null;
    try {
      await tempDir.delete(recursive: true);
    } catch (_) {}
  });

  test(
    'v0.0.5 schema v4 database upgrades cleanly to v8 with populated data',
    () async {
      final dbPath = DownloadHistoryDb.dbPathForTesting!;
      final oldDb = await openDatabase(
        dbPath,
        version: 4,
        onCreate: (db, version) async {
          await db.execute('''
            CREATE TABLE downloads (
              id TEXT PRIMARY KEY,
              url TEXT NOT NULL,
              title TEXT NOT NULL,
              platform TEXT,
              format TEXT,
              quality TEXT,
              fileSize INTEGER,
              filePath TEXT,
              status TEXT DEFAULT 'pending',
              progress REAL DEFAULT 0,
              timestamp TEXT NOT NULL,
              thumbnailUrl TEXT,
              thumbnailPath TEXT,
              configJson TEXT,
              queuePosition INTEGER,
              attempts INTEGER DEFAULT 0,
              lastErrorType TEXT,
              lastErrorMessage TEXT,
              bytesDownloaded INTEGER DEFAULT 0,
              totalBytes INTEGER,
              updatedAt TEXT
            )
          ''');
          await db.execute(
            'CREATE INDEX IF NOT EXISTS idx_downloads_status ON downloads(status)',
          );
          await db.execute('''
            CREATE TABLE seen_source_videos (
              source_url TEXT NOT NULL,
              video_id TEXT NOT NULL,
              seen_at TEXT NOT NULL,
              PRIMARY KEY (source_url, video_id)
            )
          ''');
        },
      );

      await oldDb.insert('downloads', {
        'id': 'dl-done',
        'url': 'https://example.com/done',
        'title': 'Finished Clip',
        'status': 'completed',
        'progress': 1.0,
        'timestamp': '2026-10-10T12:30:00.000',
        'updatedAt': '2026-10-10T12:31:00.000',
        'configJson': jsonEncode({
          'format': 'best',
          'proxy': 'http://alice:secret@proxy.test:8080',
        }),
      });
      await oldDb.insert('downloads', {
        'id': 'dl-active',
        'url': 'https://example.com/active',
        'title': 'Inflight Clip',
        'status': 'downloading',
        'progress': 0.42,
        'bytesDownloaded': 4200,
        'totalBytes': 10000,
        'timestamp': '2026-10-11T09:15:00.000',
        'updatedAt': '2026-10-11T09:15:05.000',
      });
      await oldDb.insert('seen_source_videos', {
        'source_url': 'https://youtube.com/@demo/videos',
        'video_id': 'vid-005',
        'seen_at': '2026-10-10T12:00:00.000Z',
      });
      await oldDb.close();

      final upgradedDb = await DownloadHistoryDb.instance.database;
      expect(await upgradedDb.getVersion(), DownloadHistoryDb.schemaVersion);

      final done = await DownloadHistoryDb.instance.getById('dl-done');
      expect(done, isNotNull);
      expect(done!.timestamp.endsWith('Z'), isTrue);
      expect(done.updatedAt!.endsWith('Z'), isTrue);
      expect(jsonDecode(done.configJson!), {'format': 'best'});

      final ftsMatches = await DownloadHistoryDb.instance.getAll(search: 'Finished');
      expect(ftsMatches.map((r) => r.id), contains('dl-done'));

      final seen = await DownloadHistoryDb.instance.getSeenSourceVideoIds(
        'https://youtube.com/@demo/videos',
      );
      expect(seen, contains('vid-005'));

      final swept = await DownloadHistoryDb.instance.sweepActiveToInterrupted();
      expect(swept, 1);
      final sweptRow = await DownloadHistoryDb.instance.getById('dl-active');
      expect(sweptRow!.status, 'interrupted');
    },
  );

  test(
    'v0.0.5 settings, FileCookieSecretStore, and legacy report queue migrate cleanly',
    () async {
      final cookieDir = Directory(p.join(tempDir.path, 'cookie_profiles'));
      await cookieDir.create(recursive: true);
      final cookieStore = FileCookieSecretStore(
        baseDir: () async => cookieDir,
      );
      final proxyStore = FakeProxySecretStore();

      SharedPreferences.setMockInitialValues({
        'wifiOnly': false,
        'downloadPath': '/storage/emulated/0/Download/Grablytic',
        'proxy': 'http://user:pw@proxy.example:8080',
        'cookieProfiles': [
          jsonEncode({
            'id': 'prof-v5',
            'url': 'https://youtube.com',
            'description': 'Primary',
            'enabled': true,
            'content': ['.youtube.com\tTRUE\t/\tTRUE\t0\tSID\tv5cookie'],
          }),
        ],
        'pending_crash_report': jsonEncode({
          'fingerprint': 'deadbeef',
          'title': '[Crash] Legacy crash',
          'body': 'Legacy report body',
          'captured_at': '2026-10-15T10:00:00.000Z',
        }),
      });
      final prefs = await SharedPreferences.getInstance();

      final settings = SettingsNotifier(
        prefs,
        proxySecretStore: proxyStore,
        cookieSecretStore: cookieStore,
      );
      await settings.proxyReady;
      await settings.cookieProfilesReady;

      expect(settings.state.wifiOnly, isFalse);
      expect(proxyStore.value, 'http://user:pw@proxy.example:8080');
      expect(prefs.getString('proxy'), isNull);

      final storedCookies = await cookieStore.readAll();
      expect(storedCookies['prof-v5'], isNotNull);
      expect(storedCookies['prof-v5']!.join('\n'), contains('v5cookie'));
      for (final raw in prefs.getStringList('cookieProfiles') ?? const <String>[]) {
        expect(raw, isNot(contains('v5cookie')));
      }

      final reportStore = await PendingReportStore.open(tempDir.path);
      expect(reportStore, isNotNull);
      await migrateLegacyCrashForTesting(reportStore, prefs);
      expect(prefs.getString('pending_crash_report'), isNull);

      final reports = CrashReports(store: reportStore);
      final candidate = await reports.promptCandidate();
      expect(candidate, isNotNull);
      expect(candidate!.fingerprint, 'deadbeef');
      expect(candidate.body, 'Legacy report body');
    },
  );

  test(
    'unexpected DesktopEngineService exit persists report across restart and tokenless auto-send stays manual',
    () async {
      final store = await PendingReportStore.open(tempDir.path);
      expect(store, isNotNull);
      final reportStore = store!;

      final baseTime = DateTime.now().subtract(const Duration(minutes: 5));
      CrashReports.instance = CrashReports(
        store: reportStore,
        clock: () => baseTime,
        autoSendLoader: () async => true,
      );

      final engine = DesktopEngineService();
      final proc = _CrashingProcess();
      engine.attachProcessForTesting(proc);
      proc.completeExit(137);

      var persisted = await reportStore.list();
      for (var i = 0; i < 40 && persisted.isEmpty; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 25));
        persisted = await reportStore.list();
      }
      engine.dispose();

      expect(persisted, hasLength(1));
      expect(persisted.single.summary, contains('137'));

      // Stock builds never embed a GitHub token, so auto-send leaves the queue intact.
      expect(GithubReporter().canPost, isFalse);
      await CrashReports.instance!.submitQueuedIfOptedIn();
      expect(await reportStore.list(), hasLength(1));

      // Simulate process restart with a fresh store handle and later session clock.
      final restartedStore = (await PendingReportStore.open(tempDir.path))!;
      final restartedReports = CrashReports(
        store: restartedStore,
        clock: () => baseTime.add(const Duration(minutes: 2)),
        autoSendLoader: () async => true,
      );
      expect(await restartedReports.autoSendEnabled(), isTrue);
      await restartedReports.submitQueuedIfOptedIn();
      expect(await restartedStore.list(), hasLength(1));

      final offered = await restartedReports.promptCandidate();
      expect(offered, isNotNull);
      expect(offered!.summary, contains('137'));
    },
  );
}
