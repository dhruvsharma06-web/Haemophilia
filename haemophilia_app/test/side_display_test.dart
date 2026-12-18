import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:haemophilia_app/utils/app_localizations.dart';
import 'package:haemophilia_app/utils/exercise_utils.dart';
import 'package:haemophilia_app/widgets/exercise_demo/exercise_demo_dialog.dart';
import 'package:haemophilia_app/widgets/exercise_thresholds.dart';
import 'package:haemophilia_app/widgets/rep_movement_stats.dart';

Widget _wrap(Widget child) => MaterialApp(
  builder: (context, c) => MediaQuery(
    data: MediaQuery.of(
      context,
    ).copyWith(textScaler: const TextScaler.linear(1.4)),
    child: c!,
  ),
  home: Scaffold(
    body: SingleChildScrollView(
      child: Padding(padding: const EdgeInsets.all(16), child: child),
    ),
  ),
);

List<String> _texts(WidgetTester tester) => tester
    .widgetList<Text>(find.byType(Text))
    .map((t) => t.data ?? t.textSpan?.toPlainText() ?? '')
    .toList();

void main() {
  setUp(() => AppLocaleService.currentLocale.value = 'en');
  tearDown(() => AppLocaleService.currentLocale.value = 'en');

  testWidgets('elbow thresholds show the side and drop "Both arms"', (
    tester,
  ) async {
    await tester.pumpWidget(
      _wrap(
        const ExerciseThresholds(exercise: kElbowFlexionExtension, side: 'left'),
      ),
    );
    expect(find.textContaining(tr('Left arm')), findsOneWidget);
    expect(find.textContaining('Both arms'), findsNothing);
  });

  testWidgets('a side-less or unsupported side renders as today', (
    tester,
  ) async {
    for (final exercise in [kElbowFlexionExtension, kHeelSlide]) {
      await tester.pumpWidget(_wrap(ExerciseThresholds(exercise: exercise)));
      final base = _texts(tester);
      await tester.pumpWidget(
        _wrap(ExerciseThresholds(exercise: exercise, side: null)),
      );
      expect(_texts(tester), base);
      await tester.pumpWidget(
        _wrap(ExerciseThresholds(exercise: exercise, side: 'both')),
      );
      expect(_texts(tester), base);
      expect(find.textContaining('Side:'), findsNothing);
    }
  });

  for (final language in ['en', 'hi']) {
    testWidgets('side panels fit 320 px at 1.4x text in $language', (
      tester,
    ) async {
      tester.view.physicalSize = const Size(320, 780);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      AppLocaleService.currentLocale.value = language;
      const cases = {
        kElbowFlexionExtension: 'left',
        kAssistedElbowFlexionV5: 'right',
        kHeelSlide: 'left',
      };
      for (final entry in cases.entries) {
        for (final compact in [false, true]) {
          await tester.pumpWidget(
            _wrap(
              ExerciseThresholds(
                exercise: entry.key,
                side: entry.value,
                compact: compact,
              ),
            ),
          );
          expect(tester.takeException(), isNull, reason: entry.key);
          expect(
            find.textContaining(
              tr(ExerciseSide.activeLabel(entry.key, entry.value)!),
            ),
            findsOneWidget,
          );
        }
      }
    });

    testWidgets('rep stats show the side row in $language', (tester) async {
      AppLocaleService.currentLocale.value = language;
      await tester.pumpWidget(
        _wrap(
          const RepMovementStats(
            rep: {
              'exercise': 'heel_slide',
              'side': 'right',
              'hand': 'Right',
              'minimumAngle': 90,
              'maximumAngle': 150,
            },
          ),
        ),
      );
      expect(find.text('${tr('Side')}: ${tr('Right leg')}'), findsOneWidget);
      if (language == 'hi') expect(find.textContaining('दायां पैर'), findsOneWidget);
    });
  }

  testWidgets('rep stats show no side row for both or missing side', (
    tester,
  ) async {
    for (final side in ['both', null]) {
      await tester.pumpWidget(
        _wrap(
          RepMovementStats(
            rep: {
              'exercise': 'heel_slide',
              'side': ?side,
              'hand': 'Right',
              'minimumAngle': 90,
              'maximumAngle': 150,
            },
          ),
        ),
      );
      expect(find.textContaining('Side:'), findsNothing);
      expect(find.textContaining('Arm:'), findsOneWidget);
    }
  });

  testWidgets('demo dialog shows the side and passes it to the thresholds', (
    tester,
  ) async {
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: Builder(
            builder: (context) => TextButton(
              onPressed: () => showExerciseDemoDialog(
                context,
                exerciseName: kAssistedElbowFlexionV5,
                side: 'right',
              ),
              child: const Text('Open'),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('Open'));
    await tester.pump(const Duration(milliseconds: 400));
    expect(find.textContaining('Right arm'), findsWidgets);
    expect(
      tester.widget<ExerciseThresholds>(find.byType(ExerciseThresholds)).side,
      'right',
    );
    expect(tester.takeException(), isNull);
  });
}
