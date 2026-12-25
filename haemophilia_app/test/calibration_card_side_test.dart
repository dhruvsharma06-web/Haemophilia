import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:haemophilia_app/services/elbow_world_assessment.dart';
import 'package:haemophilia_app/services/patient_calibration.dart';
import 'package:haemophilia_app/utils/app_localizations.dart';
import 'package:haemophilia_app/widgets/patient_calibration_card.dart';

void main() {
  tearDown(() => AppLocaleService.currentLocale.value = 'en');

  test('side options only for exercises with per-side support', () {
    expect(sideOptionsFor('assisted_elbow_flexion_v5'), [
      null,
      'left',
      'right',
    ]);
    expect(sideOptionsFor('heel_slide'), [null, 'left', 'right']);
    expect(sideOptionsFor('elbow_flexion_extension'), ['left', 'right']);
    expect(sideOptionsFor('squat'), [null]);
    expect(sideOptionsFor('assisted_shoulder_flexion'), [null]);
  });

  test('doc ids parse to exercise and side, unknown suffixes ignored', () {
    expect(parseCalibrationDocId('heel_slide'), ('heel_slide', null));
    expect(parseCalibrationDocId('heel_slide__right'), ('heel_slide', 'right'));
    expect(parseCalibrationDocId('heel_slide__both'), isNull);
    expect(parseCalibrationDocId('squat__left'), isNull);
    expect(parseCalibrationDocId('elbow_flexion_extension__right'), (
      'elbow_flexion_extension',
      'right',
    ));
    expect(parseCalibrationDocId('elbow_flexion_extension'), isNull);
  });

  test('groupCalibrationDocs groups by exercise and side', () {
    const manual = CalibrationSettings(
      mode: CalibrationMode.manual,
      manualTarget: 80,
    );
    final grouped = groupCalibrationDocs({
      'heel_slide': CalibrationSettings.standard,
      'heel_slide__right': manual,
      'heel_slide__both': manual,
      'squat__left': manual,
    });
    expect(grouped.keys, ['heel_slide']);
    expect(grouped['heel_slide']![null], CalibrationSettings.standard);
    expect(grouped['heel_slide']!['right'], manual);
    expect(grouped['heel_slide']!.containsKey('left'), false);
  });

  for (final language in ['en', 'hi']) {
    testWidgets('side selector and line fit 320px x1.4 in $language', (
      tester,
    ) async {
      tester.view.physicalSize = const Size(320, 780);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      AppLocaleService.currentLocale.value = language;
      for (final exercise in ['assisted_elbow_flexion_v5', 'heel_slide']) {
        await tester.pumpWidget(
          MaterialApp(
            builder: (context, child) => MediaQuery(
              data: MediaQuery.of(context)
                  .copyWith(textScaler: const TextScaler.linear(1.4)),
              child: child!,
            ),
            home: Scaffold(
              body: SingleChildScrollView(
                child: Padding(
                  padding: const EdgeInsets.all(16),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      CalibrationSideSelector(
                        exercise: exercise,
                        side: 'left',
                        onChanged: (_) {},
                      ),
                      CalibrationSideLine(
                        exercise: exercise,
                        side: 'right',
                        settings: const CalibrationSettings(
                          mode: CalibrationMode.manual,
                          manualTarget: 90,
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ),
        );
        expect(tester.takeException(), isNull, reason: exercise);
        expect(find.byType(ChoiceChip), findsNWidgets(3));
      }
    });
  }

  for (final language in ['en', 'hi']) {
    testWidgets('elbow selector and warning fit 320px x1.4 in $language', (
      tester,
    ) async {
      tester.view.physicalSize = const Size(320, 780);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      AppLocaleService.currentLocale.value = language;
      await tester.pumpWidget(
        MaterialApp(
          builder: (context, child) => MediaQuery(
            data: MediaQuery.of(context)
                .copyWith(textScaler: const TextScaler.linear(1.4)),
            child: child!,
          ),
          home: Scaffold(
            body: SingleChildScrollView(
              child: Padding(
                padding: const EdgeInsets.all(16),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    CalibrationSideSelector(
                      exercise: 'elbow_flexion_extension',
                      side: 'left',
                      onChanged: (_) {},
                    ),
                    Text(
                      tr(
                        'Per-arm manual target only. It overrides a person-specific reference, not a clinical target.',
                      ),
                    ),
                    Text(tr('Person-specific reference for each arm')),
                  ],
                ),
              ),
            ),
          ),
        ),
      );
      expect(tester.takeException(), isNull);
      expect(find.byType(ChoiceChip), findsNWidgets(2));
    });
  }

  testWidgets('selector renders nothing for unsupported exercise', (
    tester,
  ) async {
    await tester.pumpWidget(
      MaterialApp(
        home: CalibrationSideSelector(
          exercise: 'squat',
          side: null,
          onChanged: (_) {},
        ),
      ),
    );
    expect(find.byType(ChoiceChip), findsNothing);
  });

  test('elbow manual bounds are per arm and match the clamp', () {
    for (final side in ['left', 'right']) {
      final b = elbowManualBounds(side);
      expect(
        b.low,
        side == 'left'
            ? ElbowWorldAssessment.leftFlexionMax
            : ElbowWorldAssessment.rightFlexionMax,
      );
      // Values inside the accepted range are not altered by the clamp.
      for (final t in [b.low, (b.low + b.high) / 2, b.high]) {
        expect(PatientCalibration.elbowSideManual(side, t).target, t);
      }
    }
    // 80 deg is harder than the right arm's reference: rejected.
    expect(80 < elbowManualBounds('right').low, isTrue);
  });
}
