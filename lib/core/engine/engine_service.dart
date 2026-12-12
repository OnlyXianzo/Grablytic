abstract class EngineService {
  Future<Map<String, dynamic>> bootstrap();
  Future<void> setPaths(Map<String, dynamic> paths);
  Future<Map<String, dynamic>> startDownload({
    required String url,
    required String downloadId,
    required Map<String, dynamic> config,
    required String networkType,
  });
  Future<Map<String, dynamic>> cancelDownload(String downloadId);
  Future<Map<String, dynamic>> pauseDownload(String downloadId);
  Stream<Map<String, dynamic>> get progressStream;
  Future<Map<String, dynamic>> getFormats({
    required String url,
    required Map<String, dynamic> config,
  });
  Future<Map<String, dynamic>> getPlaylistInfo({
    required String url,
    required Map<String, dynamic> config,
  });
  Future<Map<String, dynamic>> search({
    required String query,
    String site = 'youtube',
    int limit = 20,
    required Map<String, dynamic> config,
  });
  Future<String?> getSharedUrl();
  Stream<String> get sharedUrlStream;
  Future<Map<String, dynamic>> scanResumeCandidates({required String cacheDir});

  /// Records the outcome of one resume try so the engine can strike-count
  /// repeated failures (`exhausted` at 3). Never throws — returns
  /// `{'success', 'attempts'}`.
  Future<Map<String, dynamic>> reportResumeAttempt({
    required String cacheDir,
    required String filepath,
    required bool success,
  });
  Future<Map<String, dynamic>> updateCheck();
  Future<Map<String, dynamic>> setUpdateChannel(String channel);
  Stream<Map<String, dynamic>> get logStream;

  /// Copies an app-private log file to the public Downloads folder so the
  /// user can reach it without root/PC (scoped storage blocks browsing
  /// app-private dirs on Android 12+). Returns
  /// `{'success': true, 'path': <human-readable location>}` or
  /// `{'success': false, ...}` — never throws.
  Future<Map<String, dynamic>> exportLogToDownloads({
    required String sourcePath,
    required String displayName,
  });

  /// Background-execution permissions (Android only; other platforms
  /// return `{'success': false, 'supported': false}`).
  /// `batteryExemptionStatus` → `{'success', 'supported', 'exempt'}`.
  /// `requestBatteryExemption` opens the system exemption screen and
  /// returns `{'success': <launched>}` — never throws.
  Future<Map<String, dynamic>> batteryExemptionStatus();
  Future<Map<String, dynamic>> requestBatteryExemption();

  /// Metered-network verdict for the Wi-Fi Only gate (Seal parity:
  /// `CELLULAR_DOWNLOAD || !isActiveNetworkMetered`). Returns
  /// `{'success', 'supported', 'metered'}` — never throws. Android
  /// reports `ConnectivityManager.isActiveNetworkMetered` (catches
  /// metered Wi-Fi hotspots, not just cell radios); desktop derives it
  /// from transport types. Transport failures report metered (prompt
  /// the user rather than silently spending data).
  Future<Map<String, dynamic>> networkMeteredStatus();

  /// Notification permission (Android 13+; older Android is always
  /// granted, other platforms unsupported). `requestNotificationPermission`
  /// shows the system prompt once and completes with the verdict —
  /// never throws.
  Future<Map<String, dynamic>> notificationPermissionStatus();
  Future<Map<String, dynamic>> requestNotificationPermission();

  /// Download queue (engine backstop; Dart owns the queued UI state).
  /// `queueStatus` → `{'success': true, 'active': [...ids], 'queued': [...ids], 'max_concurrent': N}`.
  /// `setConcurrency` clamps 1–5, returns `{'success', 'max_concurrent'}`.
  /// Never throws — unsupported platforms return `{'success': false}`.
  Future<Map<String, dynamic>> queueStatus();
  Future<Map<String, dynamic>> setConcurrency(int maxConcurrent);

  /// Delete the engine download-archive file (recovery for archive-skipped
  /// re-downloads). Returns `{'success', 'removed', 'path'}` — never throws.
  Future<Map<String, dynamic>> clearArchive();

  /// Open the OS notification settings for this app (Android 13+ denial
  /// recovery). Returns `{'success', 'launched'}` — never throws.
  Future<Map<String, dynamic>> openNotificationSettings();

  /// Open an http(s) URL with the system resolver (ACTION_VIEW on Android:
  /// registered app wins, else browser). Returns `{'success'}` — never
  /// throws; UI falls back to clipboard copy on `false`.
  Future<Map<String, dynamic>> openUrl(String url);

  /// Open a downloaded media file in the system player (ACTION_VIEW with a
  /// FileProvider content URI on Android, xdg-open/open/explorer on
  /// desktop). Returns `{'success'}` — never throws; UI shows the file
  /// path fallback on `false`.
  Future<Map<String, dynamic>> openFile(String path);

  /// Synchronizes background scheduler parameters with the native platform
  /// for observed sources periodic background polling. Never throws.
  Future<Map<String, dynamic>> syncSchedule({
    required bool enabled,
    int intervalMinutes = 60,
    bool wifiOnly = true,
    bool requiresCharging = false,
  });

  /// Synchronizes offline queue reminder parameters with native WorkManager.
  /// Never throws.
  Future<Map<String, dynamic>> syncQueueReminder({
    required bool enabled,
    int intervalMinutes = 180,
  });

  /// Displays a system notification for download/extraction failure
  /// (posted to CHANNEL_ERROR). Never throws.
  Future<void> showErrorNotification({
    required String downloadId,
    required String title,
    required String error,
  });

  /// Requests a success/completion notification where supported.
  ///
  /// On Android, [downloadId] identifies the notification to post or replace
  /// in the completion channel. Completion does not confirm that a notification
  /// was displayed; permission denial and unsupported platforms may be silent.
  Future<void> showSuccessNotification({
    required String downloadId,
    required String title,
    required String message,
  });

  /// Releases transport resources (broadcast controllers, native process
  /// handles, pending completers). Idempotent, never throws. The provider
  /// calls it for every implementation on dispose — previously only the
  /// mock was disposed, leaking the platform/desktop transports on
  /// provider refresh.
  void dispose();
}
