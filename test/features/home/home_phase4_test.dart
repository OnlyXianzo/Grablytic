import 'package:grablytic/core/widgets/grablytic_components.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:grablytic/core/database/download_history_db.dart';
import 'package:grablytic/core/engine/engine_provider.dart';
import 'package:grablytic/core/engine/extraction_cache.dart';
import 'package:grablytic/core/engine/mock_engine_service.dart';
import 'package:grablytic/features/home/screens/home_screen.dart';
import 'package:grablytic/features/home/screens/format_picker_screen.dart';
import 'package:grablytic/features/settings/screens/presets_screen.dart';
import 'package:grablytic/providers/download_history_provider.dart';
import 'package:grablytic/providers/download_provider.dart';
import 'package:grablytic/providers/resume_provider.dart';
import 'package:grablytic/providers/settings_provider.dart';

class _NoopResumeNotifier extends ResumeNotifier {
  _NoopResumeNotifier(super.ref);

  @override
  Future<void> scan() async {
    state = const AsyncValue.data([]);
  }
}

Future<void> _pumpHome(
  WidgetTester tester,
  SharedPreferences prefs,
  MockEngineService engine, {
  List<DownloadItem> items = const [],
  List<DownloadRecord> history = const [],
  VoidCallback? onSeeAll,
}) async {
  await tester.pumpWidget(
    ProviderScope(
      overrides: [
        sharedPreferencesProvider.overrideWithValue(prefs),
        engineProvider.overrideWithValue(engine),
        resumeProvider.overrideWith((ref) => _NoopResumeNotifier(ref)),
        recentDownloadsProvider.overrideWith((ref, _) async => history),
        downloadProvider.overrideWith((ref) {
          final notifier = DownloadNotifier(engine);
          for (final item in items) {
            notifier.addDownload(item);
          }
          return notifier;
        }),
      ],
      child: MaterialApp(home: HomeScreen(onSeeAll: onSeeAll)),
    ),
  );
  await tester.pumpAndSettle();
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

  testWidgets('URL input survives desktop layout resize', (tester) async {
    tester.view.physicalSize = const Size(393, 850);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    SharedPreferences.setMockInitialValues({});
    final prefs = await SharedPreferences.getInstance();
    await _pumpHome(tester, prefs, MockEngineService());

    final field = find.byType(TextField);
    const url = 'https://example.com/video';
    await tester.enterText(field, url);
    tester.view.physicalSize = const Size(1024, 850);
    await tester.pumpAndSettle();

    expect(tester.widget<TextField>(field).controller!.text, url);
  });

  setUp(() => ExtractionCache.instance.clear());

  group('Home P4-3 fidelity (hero + pill + opts + sections)', () {
    testWidgets(
      'brand and download box appear without the promotional headline',
      (tester) async {
        SharedPreferences.setMockInitialValues({'onboardingCompleted': true});
        final prefs = await SharedPreferences.getInstance();
        await _pumpHome(tester, prefs, MockEngineService());
        expect(find.text('Grablytic'), findsWidgets);
        expect(find.text('Save media offline'), findsNothing);
        expect(find.text('Grab'), findsOneWidget);
        await tester.enterText(
          find.byType(TextField),
          'https://www.youtube.com/watch?v=dQw4w9WgXcQ',
        );
        await tester.pump();
        await tester.tap(find.text('Grab'));
        await tester.pumpAndSettle();
        expect(find.byType(FormatPickerScreen), findsOneWidget);
      },
    );

    testWidgets('opts tiles show real defaults and navigate', (tester) async {
      SharedPreferences.setMockInitialValues({
        'onboardingCompleted': true,
        'activePresetId': 'preset_720p',
        'downloadPath': '/storage/emulated/0/Download/Grablytic',
      });
      final prefs = await SharedPreferences.getInstance();
      await _pumpHome(tester, prefs, MockEngineService());
      expect(find.text('Video'), findsOneWidget);
      expect(find.text('720p'), findsOneWidget);
      expect(find.text('Grablytic'), findsWidgets);
      await tester.tap(find.text('720p'));
      await tester.pumpAndSettle();
      expect(find.byType(PresetsScreen), findsOneWidget);
    });

    testWidgets('opts tiles reflect audio preset as Audio + OPUS (bug fix)', (
      tester,
    ) async {
      SharedPreferences.setMockInitialValues({
        'onboardingCompleted': true,
        'activePresetId': 'preset_opus',
        'downloadPath': '/storage/emulated/0/Download/Grablytic',
      });
      final prefs = await SharedPreferences.getInstance();
      await _pumpHome(tester, prefs, MockEngineService());
      expect(find.text('Audio'), findsOneWidget);
      expect(find.text('OPUS'), findsOneWidget);
    });

    testWidgets('downloading and recent sections render with See-all', (
      tester,
    ) async {
      SharedPreferences.setMockInitialValues({'onboardingCompleted': true});
      final prefs = await SharedPreferences.getInstance();
      var seenAll = false;
      await _pumpHome(
        tester,
        prefs,
        MockEngineService(),
        items: [
          DownloadItem(
            id: 'dl-1',
            title: 'Live One',
            url: 'https://example.com/1',
            status: 'downloading',
            progress: 0.2,
            downloadedBytes: 20,
            totalBytes: 100,
          ),
        ],
        history: [
          DownloadRecord(
            id: 'dl-2',
            title: 'Done One',
            url: 'https://example.com/2',
            status: 'completed',
          ),
        ],
        onSeeAll: () => seenAll = true,
      );
      expect(find.widgetWithText(SectionLabel, 'Downloading'), findsOneWidget);
      expect(find.text('Live One'), findsOneWidget);
      expect(find.text('Recent downloads'), findsOneWidget);
      expect(find.text('Done One'), findsOneWidget);
      await tester.ensureVisible(find.text('See all'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('See all'));
      await tester.pumpAndSettle();
      expect(seenAll, isTrue);
    });

    testWidgets(
      'tactile progress groove and calibrated telemetry rows render properly',
      (tester) async {
        SharedPreferences.setMockInitialValues({'onboardingCompleted': true});
        final prefs = await SharedPreferences.getInstance();
        await _pumpHome(
          tester,
          prefs,
          MockEngineService(),
          items: [
            DownloadItem(
              id: 'dl-test',
              title: 'Live Stream',
              url: 'https://example.com/test',
              status: 'downloading',
              progress: 0.45,
              downloadedBytes: 45000000,
              totalBytes: 100000000,
              speed: 5242880,
              eta: 125,
            ),
          ],
        );

        // Colors are asserted against theme roles, not literal hexes, so the
        // dark-mode palette stays covered by the same fidelity checks.
        final scheme = Theme.of(
          tester.element(find.byType(HomeScreen)),
        ).colorScheme;

        final progressFinder = find.byType(LinearProgressIndicator);
        expect(progressFinder, findsOneWidget);
        final indicator = tester.widget<LinearProgressIndicator>(
          progressFinder,
        );
        expect(indicator.minHeight, 5);
        expect(indicator.backgroundColor, scheme.surfaceContainer);
        expect(indicator.value, closeTo(0.45, 0.01));

        for (final label in [
          '42.9 MB / 95.4 MB',
          '45%',
          '5.0 MB/s',
          '2m 5s left',
        ]) {
          final metric = tester.widget<Text>(find.text(label));
          expect(metric.style?.fontFamily, 'JetBrainsMonoNL');
          expect(
            metric.style?.fontFeatures?.any((f) => f.feature == 'tnum'),
            isTrue,
          );
        }
        expect(find.text('View logs'), findsOneWidget);
      },
    );

    testWidgets('Grab button uses primary signal color', (tester) async {
      SharedPreferences.setMockInitialValues({'onboardingCompleted': true});
      final prefs = await SharedPreferences.getInstance();
      await _pumpHome(tester, prefs, MockEngineService());

      final scheme = Theme.of(
        tester.element(find.byType(HomeScreen)),
      ).colorScheme;
      final buttonFinder = find.byWidgetPredicate(
        (w) => w is Material && w.color == scheme.primary,
      );
      expect(buttonFinder, findsWidgets);
    });
  });
}
