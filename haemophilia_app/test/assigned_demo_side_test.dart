// The pre-session "How to perform" demo shows the doctor-assigned side.
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:haemophilia_app/screens/patient/assigned_assessment_screen.dart';
import 'package:haemophilia_app/utils/app_localizations.dart';
import 'package:haemophilia_app/utils/exercise_utils.dart';
import 'package:haemophilia_app/widgets/exercise_thresholds.dart';

Future<void> _open(WidgetTester tester, Map<String, dynamic> entry) async {
  await tester.pumpWidget(
    MaterialApp(
      home: Scaffold(
        body: Builder(
          builder: (context) => TextButton(
            onPressed: () => showAssignedExerciseDemo(context, entry),
            child: const Text('Open'),
          ),
        ),
      ),
    ),
  );
  await tester.tap(find.text('Open'));
  await tester.pump(const Duration(milliseconds: 400));
}

String? _panelSide(WidgetTester tester) =>
    tester.widget<ExerciseThresholds>(find.byType(ExerciseThresholds)).side;

void main() {
  tearDown(() => AppLocaleService.currentLocale.value = 'en');

  for (final language in ['en', 'hi']) {
    testWidgets('one-arm elbow entry shows the arm ($language)', (
      tester,
    ) async {
      AppLocaleService.currentLocale.value = language;
      await _open(tester, {
        'exercise': kElbowFlexionExtension,
        'targetReps': 10,
        'side': 'left',
      });
      expect(_panelSide(tester), 'left');
      expect(find.textContaining(tr('Left arm')), findsWidgets);
      expect(tester.takeException(), isNull);
    });
  }

  testWidgets('a locked leg entry shows the leg', (tester) async {
    await _open(tester, {'exercise': kHeelSlide, 'side': 'right'});
    expect(_panelSide(tester), 'right');
    expect(find.textContaining('Right leg'), findsWidgets);
  });

  testWidgets('entries without a side, or with an unsupported one, show none', (
    tester,
  ) async {
    for (final entry in [
      {'exercise': kElbowFlexionExtension, 'targetReps': 10},
      {'exercise': kSquat, 'side': 'left'},
      {'exercise': kElbowFlexionExtension, 'side': 'both'},
    ]) {
      await _open(tester, entry);
      expect(_panelSide(tester), isNull, reason: '$entry');
      expect(find.textContaining('Left arm'), findsNothing, reason: '$entry');
      expect(find.textContaining('Left leg'), findsNothing, reason: '$entry');
      Navigator.of(tester.element(find.byType(ExerciseThresholds))).pop();
      await tester.pumpAndSettle();
    }
  });
}
