import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:grablytic/core/engine/engine_provider.dart';
import 'package:grablytic/core/engine/engine_start_signal.dart';
import 'package:grablytic/core/engine/extraction_cache.dart';
import 'package:grablytic/core/engine/mock_engine_service.dart';
import 'package:grablytic/features/home/screens/home_screen.dart';
import 'package:grablytic/providers/download_provider.dart';
import 'package:grablytic/providers/resume_provider.dart';
import 'package:grablytic/providers/settings_provider.dart';

class _ControlledResumeNotifier extends ResumeNotifier {
  _ControlledResumeNotifier(
    super.ref,
    List<ResumeCandidate> initial, {
    required this.onDeleteFileOnly,
  }) : _initial = initial;

  final List<ResumeCandidate> _initial;
  final Future<bool> Function(ResumeCandidate candidate) onDeleteFileOnly;

  @override
  Future<void> scanIfNeeded() async {
    state = AsyncValue.data(_initial);
  }

  @override
  Future<void> scan() async {
    state = AsyncValue.data(_initial);
  }

  @override
  Future<bool> deleteFileOnly(ResumeCandidate candidate) async {
    final ok = await onDeleteFileOnly(candidate);
    if (ok) {
      removeCandidateFromList(candidate);
    }
    return ok;
  }
}

ResumeCandidate _candidate({
  String? url = 'https://x.test/v',
  bool expired = false,
  int attempts = 0,
  bool exhausted = false,
  String filename = 'sample.mp4.part',
}) =>
    ResumeCandidate(
      filename: filename,
      filepath: '/tmp/$filename',
      sizeBytes: 2048,
      ageSeconds: 120,
      likelyUrl: url,
      expired: expired,
      attempts: attempts,
      exhausted: exhausted,
    );

Future<List<String?>> _pumpResumeHome(
  WidgetTester tester,
  List<ResumeCandidate> candidates, {
  required Future<bool> Function(ResumeCandidate candidate) onDeleteFileOnly,
  MockEngineService? engine,
}) async {
  SharedPreferences.setMockInitialValues({'onboardingCompleted': true});
  final prefs = await SharedPreferences.getInstance();
  final eng = engine ?? MockEngineService();
  final observedSharedUrls = <String?>[];

  await tester.pumpWidget(
    ProviderScope(
      overrides: [
        sharedPreferencesProvider.overrideWithValue(prefs),
        engineProvider.overrideWithValue(eng),
        engineStartedProvider.overrideWith((ref) => Stream<void>.value(null)),
        downloadProvider.overrideWith((ref) => DownloadNotifier(eng)),
        resumeProvider.overrideWith(
          (ref) => _ControlledResumeNotifier(
            ref,
            candidates,
            onDeleteFileOnly: onDeleteFileOnly,
          ),
        ),
      ],
      child: MaterialApp(
        home: Consumer(
          builder: (context, ref, _) {
            ref.listen<String?>(sharedUrlProvider, (_, next) {
              if (next != null) observedSharedUrls.add(next);
            });
            return const HomeScreen();
          },
        ),
      ),
    ),
  );
  await tester.pumpAndSettle();
  return observedSharedUrls;
}

void main() {
  setUpAll(() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
      const MethodChannel('dev.fluttercommunity.plus/connectivity'),
      (MethodCall call) async {
        if (call.method == 'check') return ['wifi'];
        return null;
      },
    );
  });

  setUp(() => ExtractionCache.instance.clear());

  group('HomeScreen _ResumeScanSection actions', () {
    testWidgets('hides Retry and Resume when candidate has no source URL',
        (tester) async {
      var deletedCalls = 0;
      final urls = await _pumpResumeHome(
        tester,
        [_candidate(url: null, attempts: 3, exhausted: true)],
        onDeleteFileOnly: (_) async {
          deletedCalls++;
          return true;
        },
      );

      expect(find.text('Interrupted downloads'), findsOneWidget);
      expect(find.text('Retry'), findsNothing);
      expect(find.text('Resume'), findsNothing);
      expect(find.text('Delete'), findsOneWidget);
      expect(
        find.textContaining('no source link was saved'),
        findsOneWidget,
      );

      await tester.ensureVisible(find.text('Delete'));
      await tester.tap(find.text('Delete'));
      await tester.pumpAndSettle();

      expect(deletedCalls, 1);
      expect(urls, isEmpty);
      expect(find.text('sample.mp4.part'), findsNothing);
    });

    testWidgets('hides Retry for expired candidate with blank source URL',
        (tester) async {
      await _pumpResumeHome(
        tester,
        [_candidate(url: '   ', expired: true)],
        onDeleteFileOnly: (_) async => true,
      );

      expect(find.text('Retry'), findsNothing);
      expect(find.text('Resume'), findsNothing);
      expect(find.text('Delete'), findsOneWidget);
    });

    testWidgets('waits for cleanup before opening fresh download on Retry',
        (tester) async {
      final cleanupCompleter = Completer<bool>();
      const sourceUrl = 'https://x.test/fresh-retry';
      final urls = await _pumpResumeHome(
        tester,
        [_candidate(url: sourceUrl, attempts: 3, exhausted: true)],
        onDeleteFileOnly: (_) => cleanupCompleter.future,
      );

      expect(find.text('Retry'), findsOneWidget);
      expect(find.text('Delete'), findsOneWidget);
      expect(find.text('Resume'), findsNothing);

      await tester.ensureVisible(find.text('Retry'));
      await tester.tap(find.text('Retry'));
      await tester.pump();

      // Must NOT populate URL while cleanup is still running.
      expect(urls, isEmpty);
      final fieldBefore = tester.widget<TextField>(find.byType(TextField));
      expect(fieldBefore.controller?.text, isEmpty);

      cleanupCompleter.complete(true);
      await tester.pumpAndSettle();

      expect(urls, [sourceUrl]);
      final fieldAfter = tester.widget<TextField>(find.byType(TextField));
      expect(fieldAfter.controller?.text, sourceUrl);
      expect(find.text('sample.mp4.part'), findsNothing);
    });

    testWidgets('does not open fresh download when Retry cleanup fails',
        (tester) async {
      const sourceUrl = 'https://x.test/blocked-retry';
      final urls = await _pumpResumeHome(
        tester,
        [_candidate(url: sourceUrl, expired: true)],
        onDeleteFileOnly: (_) async => false,
      );

      await tester.ensureVisible(find.text('Retry'));
      await tester.tap(find.text('Retry'));
      await tester.pumpAndSettle();

      expect(urls, isEmpty);
      final field = tester.widget<TextField>(find.byType(TextField));
      expect(field.controller?.text, isEmpty);
      expect(find.text('sample.mp4.part'), findsOneWidget);
      expect(
        find.text('Could not delete local partial files before retry.'),
        findsOneWidget,
      );
    });

    testWidgets('shows Resume and Delete when fresh candidate has URL',
        (tester) async {
      await _pumpResumeHome(
        tester,
        [_candidate(url: 'https://x.test/ok')],
        onDeleteFileOnly: (_) async => true,
      );

      expect(find.text('Resume'), findsOneWidget);
      expect(find.text('Delete'), findsOneWidget);
      expect(find.text('Retry'), findsNothing);
    });
  });
}
