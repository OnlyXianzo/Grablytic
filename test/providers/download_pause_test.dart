import 'package:flutter_test/flutter_test.dart';
import 'package:grablytic/core/engine/mock_engine_service.dart';
import 'package:grablytic/providers/download_provider.dart';

class _PauseEngine extends MockEngineService {
  _PauseEngine({this.acceptPause = true, this.acceptResume = true});

  final bool acceptPause;
  final bool acceptResume;
  String? resumedId;
  String? cancelledId;
  Map<String, dynamic>? resumedConfig;

  @override
  Future<Map<String, dynamic>> pauseDownload(String downloadId) async => {
    'success': acceptPause,
    'pausing': acceptPause,
  };

  @override
  Future<Map<String, dynamic>> cancelDownload(String downloadId) async {
    cancelledId = downloadId;
    return {'success': true};
  }

  @override
  Future<Map<String, dynamic>> startDownload({
    required String url,
    required String downloadId,
    required Map<String, dynamic> config,
    required String networkType,
  }) async {
    resumedId = downloadId;
    resumedConfig = config;
    return {
      'success': acceptResume,
      if (!acceptResume) 'error_type': 'ERROR_QUEUE_FULL',
    };
  }
}

DownloadNotifier _active(_PauseEngine engine) {
  return DownloadNotifier(engine)..addDownload(
    DownloadItem(
      id: 'media',
      title: 'Clip',
      url: 'https://example.com/clip.mp4',
      status: 'downloading',
      downloadedBytes: 200,
      totalBytes: 1000,
      canPause: true,
      config: const {'format': 'mp4'},
    ),
  );
}

void _paused(DownloadNotifier notifier) {
  notifier.handleProgressEvent({
    'type': 'event',
    'event': 'paused',
    'download_id': 'media',
  });
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test(
    'pause waits for the engine checkpoint and resumes the same job',
    () async {
      final engine = _PauseEngine();
      final notifier = _active(engine);
      addTearDown(notifier.dispose);
      addTearDown(engine.dispose);

      expect(await notifier.pauseDownload('media'), isTrue);
      expect(notifier.state.single.status, 'pausing');
      notifier.handleProgressEvent({
        'type': 'event',
        'event': 'downloading',
        'download_id': 'media',
        'downloaded_bytes': 250,
        'total_bytes': 1000,
        'pause_available': true,
      });
      expect(notifier.state.single.status, 'pausing');
      _paused(notifier);
      expect(notifier.state.single.status, 'paused');
      expect(notifier.state.single.downloadedBytes, 250);
      expect(notifier.state.single.canPause, isFalse);

      await notifier.resumePaused('media');
      expect(engine.resumedId, 'media');
      expect(engine.resumedConfig, {'format': 'mp4'});
      expect(notifier.state.single.status, 'downloading');
      expect(notifier.state.single.downloadedBytes, 250);
    },
  );

  test('a rejected pause leaves the transfer active', () async {
    final engine = _PauseEngine(acceptPause: false);
    final notifier = _active(engine);
    addTearDown(notifier.dispose);
    addTearDown(engine.dispose);

    expect(await notifier.pauseDownload('media'), isFalse);
    expect(notifier.state.single.status, 'downloading');
  });

  test(
    'a rejected resume keeps the paused bytes and exposes the error',
    () async {
      final engine = _PauseEngine(acceptResume: false);
      final notifier = _active(engine);
      addTearDown(notifier.dispose);
      addTearDown(engine.dispose);

      await notifier.pauseDownload('media');
      _paused(notifier);
      await notifier.resumePaused('media');
      expect(notifier.state.single.status, 'paused');
      expect(notifier.state.single.downloadedBytes, 200);
      expect(notifier.state.single.errorType, 'ERROR_QUEUE_FULL');
    },
  );

  test('cancel overrides a pause that is waiting for a checkpoint', () async {
    final engine = _PauseEngine();
    final notifier = _active(engine);
    addTearDown(notifier.dispose);
    addTearDown(engine.dispose);

    await notifier.pauseDownload('media');
    notifier.cancelDownload('media');
    expect(engine.cancelledId, 'media');
    expect(notifier.state.single.status, 'cancelling');

    _paused(notifier);
    expect(notifier.state.single.status, 'cancelled');
  });
}
