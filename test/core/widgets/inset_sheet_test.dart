import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:grablytic/core/widgets/inset_sheet.dart';

void main() {
  for (final width in [320.0, 360.0, 393.0, 430.0, 1024.0]) {
    testWidgets(
      'drawer resizes and returns to the previous screen at ${width.toInt()}dp',
      (tester) async {
        tester.view.physicalSize = Size(width, 850);
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);
        const contentKey = Key('drawer-content');

        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: Builder(
                builder: (context) => TextButton(
                  onPressed: () => showGrablyticInsetSheet<void>(
                    context,
                    title: 'Live logs',
                    builder: (_) => const SizedBox.expand(key: contentKey),
                  ),
                  child: const Text('Open'),
                ),
              ),
            ),
          ),
        );
        await tester.tap(find.text('Open'));
        await tester.pumpAndSettle();
        final content = find.byKey(contentKey);
        final collapsedHeight = tester.getSize(content).height;

        await tester.tap(find.byTooltip('Expand drawer'));
        await tester.pumpAndSettle();
        expect(
          tester.getSize(content).height - collapsedHeight,
          closeTo(236, 3),
        );

        final handle = find.byKey(const Key('inset-sheet-handle'));
        await tester.drag(handle, const Offset(0, 85));
        await tester.pumpAndSettle();
        expect(tester.getSize(content).height, closeTo(collapsedHeight, 1));

        await tester.binding.handlePopRoute();
        await tester.pumpAndSettle();
        expect(content, findsNothing);
        expect(find.text('Open'), findsOneWidget);
        expect(tester.takeException(), isNull);
      },
    );
  }
}
