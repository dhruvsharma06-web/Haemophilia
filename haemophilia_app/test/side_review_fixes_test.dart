// Fixes from the Phase 1-2 review of single-side mode.
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:haemophilia_app/services/elbow_world_assessment.dart';
import 'package:haemophilia_app/services/exercise_rules.dart';
import 'package:haemophilia_app/services/lower_body_assessment.dart';
import 'package:haemophilia_app/utils/app_localizations.dart';
import 'package:haemophilia_app/utils/exercise_utils.dart';
import 'package:haemophilia_app/widgets/exercise_thresholds.dart';

import 'helpers/side_fixtures.dart';

void main() {
  tearDown(() => AppLocaleService.currentLocale.value = 'en');

  group('single-arm elbow threshold text', () {
    final rule = ExerciseRule.forExercise(kElbowFlexionExtension);

    for (final language in ['en', 'hi']) {
      test('left only shows only left numbers and no bilateral limit ($language)', () {
        AppLocaleService.currentLocale.value = language;
        final text = localizedThresholds(rule, side: 'left');
        expect(
          text,
          contains(ElbowWorldAssessment.leftFlexionMax.toStringAsFixed(2)),
        );
        expect(
          text,
          isNot(contains(ElbowWorldAssessment.rightFlexionMax.toStringAsFixed(2))),
        );
        expect(
          text,
          isNot(
            contains(ElbowWorldAssessment.maximumAngleDifference.toStringAsFixed(2)),
          ),
        );
        if (language == 'hi') {
          expect(RegExp(r'[\u0900-\u097f]').hasMatch(text), true);
        }
      });

      test('right only shows only right numbers ($language)', () {
        AppLocaleService.currentLocale.value = language;
        final text = localizedThresholds(rule, side: 'right');
        expect(
          text,
          contains(ElbowWorldAssessment.rightRomMin.toStringAsFixed(2)),
        );
        expect(
          text,
          isNot(contains(ElbowWorldAssessment.leftRomMin.toStringAsFixed(2))),
        );
      });
    }

    test('no side keeps the two-arm text exactly', () {
      for (final language in ['en', 'hi']) {
        AppLocaleService.currentLocale.value = language;
        expect(localizedThresholds(rule, side: null), localizedThresholds(rule));
      }
    });

    testWidgets('panel renders the single-arm text', (tester) async {
      await tester.pumpWidget(
        const MaterialApp(
          home: Scaffold(
            body: ExerciseThresholds(
              exercise: kElbowFlexionExtension,
              side: 'right',
            ),
          ),
        ),
      );
      expect(
        find.textContaining('right arm only'),
        findsOneWidget,
      );
      expect(
        find.textContaining(
          ElbowWorldAssessment.maximumRomDifference.toStringAsFixed(2),
        ),
        findsNothing,
      );
    });
  });

  test('locked assisted elbow keeps asking for its arm after a role swap', () {
    final e = ExerciseRulesAssessment(kAssistedElbowFlexionV5, side: 'left');
    runAssisted(
      e,
      [...List.filled(12, 170.0), for (var i = 1; i <= 8; i++) 170 - 40 * i / 8],
      supported: (_) => false,
    );
    const prompt = 'Use your left arm for this exercise.';
    final perFrame = <String>[];
    final values = assistedMovement();
    for (var i = 0; i < values.length; i++) {
      final p = assistedFrame(values[i], right: true);
      perFrame.add(
        e.update(
              p.image,
              1000,
              1000,
              2 + i * .08,
              worldLandmarks: p.world,
              angleSource: 'pose_world_landmarks',
            )['feedback']
            as String,
      );
    }
    final first = perFrame.indexOf(prompt);
    expect(first, isNonNegative, reason: perFrame.toSet().join('\n'));
    // Shown for longer than the live screen's 250 ms update throttle.
    final run = perFrame.skip(first).takeWhile((f) => f == prompt).length;
    expect(run * .08, greaterThanOrEqualTo(.5), reason: '$run frames');
    expect(e.repCount, 0);
  });

  test('locked leg is reported before the first valid frame', () {
    final e = LowerBodyAssessment(kHeelSlide, side: 'right');
    final state = e.update(const [], 1000, 1000, 0);
    expect(state['expected_hand'], 'Right');
    expect(LowerBodyAssessment(kHeelSlide).update(const [], 1000, 1000, 0)['expected_hand'], 'Left');
  });

  test('"both" is the unlocked default and is not treated as unknown', () {
    expect(ExerciseSide.parse('both', kHeelSlide), isNull);
    expect(ExerciseSide.activeLabel(kHeelSlide, 'both'), isNull);
  });
}
