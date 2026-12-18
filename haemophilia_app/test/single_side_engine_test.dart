// Single-side (left / right) engine behaviour. Synthetic poses only.
import 'package:flutter_test/flutter_test.dart';
import 'package:haemophilia_app/services/elbow_world_assessment.dart';
import 'package:haemophilia_app/services/exercise_rules.dart';
import 'package:haemophilia_app/services/lower_body_assessment.dart';
import 'package:haemophilia_app/utils/app_localizations.dart';
import 'package:haemophilia_app/utils/exercise_utils.dart';

import 'helpers/side_fixtures.dart';

void main() {
  group('elbow flexion & extension, single arm', () {
    for (final side in ['left', 'right']) {
      final label = side == 'left' ? 'Left' : 'Right';
      final key = side.toUpperCase();
      // Angles for (active arm, other arm) mapped onto (left, right).
      (double?, double?) arms(double? active, double? other) =>
          side == 'left' ? (active, other) : (other, active);

      void cycle(
        ElbowDriver d, {
        double? active = 65,
        double? other,
        double? otherRest,
      }) {
        final rest = arms(170, otherRest);
        final target = arms(active, other ?? otherRest);
        d.cycle(
          initialLeft: rest.$1,
          initialRight: rest.$2,
          targetLeft: target.$1,
          targetRight: target.$2,
        );
      }

      test('$side-only: clean cycle counts with the other arm out of frame', () {
        final d = ElbowDriver(ElbowWorldAssessment(side: side));
        for (var i = 0; i < 3; i++) {
          cycle(d);
        }
        expect(d.engine.repCount, 3);
        expect(d.engine.correctCount, 3);
        final rep = d.completed.first;
        expect(rep['form'], 'correct', reason: '${rep['feedback_details']}');
        expect(rep['hand'], label);
        expect(rep['side'], side);
        expect(rep['feedback'], contains('$label elbow'));
        expect(d.feedback.join(), isNot(contains('both')));
        expect(d.feedback.join(), contains('your $side elbow'));
      });

      test('$side-only: the other arm moving alone does not count', () {
        final d = ElbowDriver(ElbowWorldAssessment(side: side));
        final rest = arms(170, 170);
        final moved = arms(170, 60);
        d.cycle(
          initialLeft: rest.$1,
          initialRight: rest.$2,
          targetLeft: moved.$1,
          targetRight: moved.$2,
        );
        expect(d.engine.repCount, 0);
        expect(d.completed, isEmpty);
      });

      test('$side-only: missing this arm\'s flexion target is incorrect', () {
        final d = ElbowDriver(ElbowWorldAssessment(side: side));
        // Both arms' references are below 92 deg; 100 deg misses either.
        cycle(d, active: 100);
        expect(d.engine.repCount, 1);
        expect(d.engine.correctCount, 0);
        final rep = d.completed.single;
        expect(rep['form'], 'incorrect');
        expect(rep['error_codes'], contains('${key}_TARGET_NOT_HELD'));
        expect(rep['error_type'], '${key}_TARGET_NOT_HELD');
        expect(rep['target_reached'], false);
      });

      test('$side-only: bilateral checks are skipped, not passed', () {
        final d = ElbowDriver(ElbowWorldAssessment(side: side));
        // The other arm stays straight: a two-arm session would flag a large
        // angle and range difference here.
        cycle(d, otherRest: 170, other: 170);
        final rep = d.completed.single;
        expect(rep['form'], 'correct', reason: '${rep['feedback_details']}');
        expect(
          (rep['error_codes'] as List).where(
            (code) => code.toString().startsWith('BILATERAL'),
          ),
          isEmpty,
        );
        expect(rep.containsKey('bilateral_metrics'), true);
        expect(rep['bilateral_metrics'], isNull);
        expect(rep['bilateral_checks'], 'not_applicable');
        expect((rep['arm_metrics'] as Map).keys, [side]);
        expect(rep['score_components']['posture'], isNull);
        expect(rep['required_target'], side == 'left'
            ? ElbowWorldAssessment.leftFlexionMax
            : ElbowWorldAssessment.rightFlexionMax);

        final both = ElbowDriver(ElbowWorldAssessment())
          ..cycle(
            targetLeft: arms(65, 170).$1,
            targetRight: arms(65, 170).$2,
          );
        expect(
          both.completed.single['error_codes'],
          contains('BILATERAL_ANGLE_DIFFERENCE'),
        );
      });

      test('$side-only works through the exercise dispatcher', () {
        final d = ElbowDriver(
          ExerciseRulesAssessment(kElbowFlexionExtension, side: side),
        );
        cycle(d);
        expect(d.engine.repCount, 1);
        expect(d.engine.correctCount, 1);
        expect(d.completed.single['hand'], label);
      });

      test('$side-only feedback has Hindi text', () {
        AppLocaleService.currentLocale.value = 'hi';
        addTearDown(() => AppLocaleService.currentLocale.value = 'en');
        final d = ElbowDriver(ElbowWorldAssessment(side: side));
        cycle(d);
        cycle(d, active: 100);
        final messages = {
          for (final f in d.feedback) f.split('|').last,
          for (final rep in d.completed) rep['feedback'] as String,
        };
        for (final message in messages) {
          expect(
            RegExp(r'[\u0900-\u097f]').hasMatch(tr(message)),
            true,
            reason: message,
          );
        }
      });
    }

    test('invalid side values fall back to both arms', () {
      for (final side in ['Left', 'both', '']) {
        expect(ElbowWorldAssessment(side: side).side, isNull);
        expect(
          ExerciseRulesAssessment(kElbowFlexionExtension, side: side).side,
          isNull,
        );
      }
    });
  });

  group('assisted elbow flexion, locked arm', () {
    test('locked left: three accepted reps stay on the left', () {
      final e = ExerciseRulesAssessment(
        kAssistedElbowFlexionV5,
        hand: 'Right',
        side: 'left',
      );
      expect(e.hand, 'Left');
      final reps = <Map<String, dynamic>>[];
      for (var i = 0; i < 3; i++) {
        reps.addAll(runAssisted(e, assistedMovement(), start: i * 8.0));
      }
      expect(reps, hasLength(3));
      expect(reps.map((r) => r['hand']), everyElement('Left'));
      expect(reps.map((r) => r['form']), everyElement('correct'));
      expect(e.hand, 'Left');
    });

    test('locked right: the other arm cannot take over after a rep', () {
      List<Map<String, dynamic>> session(ExerciseRulesAssessment e,
          List<String> feedback) => [
        ...runAssisted(e, assistedMovement(), right: true, feedback: feedback),
        ...runAssisted(e, assistedMovement(), start: 8, feedback: feedback),
      ];
      final defaultFeedback = <String>[];
      final unlocked = session(
        ExerciseRulesAssessment(kAssistedElbowFlexionV5, hand: 'Right'),
        defaultFeedback,
      );
      // Today the engine follows the supported arm.
      expect(unlocked.map((r) => r['hand']), ['Right', 'Left']);

      final feedback = <String>[];
      final e = ExerciseRulesAssessment(
        kAssistedElbowFlexionV5,
        side: 'right',
      );
      final reps = session(e, feedback);
      expect(reps.map((r) => r['hand']), ['Right']);
      expect(e.hand, 'Right');
      expect(e.repCount, 1);
      expect(
        feedback.any((f) => f.endsWith('Use your right arm for this exercise.')),
        true,
        reason: feedback.join('\n'),
      );
    });

    test('locked left: a role-swap scenario does not switch arms', () {
      final feedback = <String>[];
      final e = ExerciseRulesAssessment(kAssistedElbowFlexionV5, side: 'left');
      final reps = [
        ...runAssisted(
          e,
          [
            ...List.filled(12, 170.0),
            for (var i = 1; i <= 8; i++) 170 - 40 * i / 8,
          ],
          supported: (_) => false,
          feedback: feedback,
        ),
        ...runAssisted(
          e,
          assistedMovement(),
          right: true,
          start: 2,
          feedback: feedback,
        ),
      ];
      expect(reps, isEmpty);
      expect(e.repCount, 0);
      expect(e.hand, 'Left');
      expect(
        feedback.any((f) => f.endsWith('Use your left arm for this exercise.')),
        true,
        reason: feedback.join('\n'),
      );
    });

    test('locked left: an incorrect rep retries the same side', () {
      final e = ExerciseRulesAssessment(kAssistedElbowFlexionV5, side: 'left');
      final first = runAssisted(e, assistedMovement(peak: 110));
      expect(first.single['form'], 'incorrect');
      expect(first.single['hand'], 'Left');
      final second = runAssisted(e, assistedMovement(), start: 8);
      expect(second.single['form'], 'correct');
      expect(second.single['hand'], 'Left');
      expect(e.correctCount, 1);
      expect(e.repCount, 2);
    });

    test('locked-arm feedback has Hindi text', () {
      AppLocaleService.currentLocale.value = 'hi';
      addTearDown(() => AppLocaleService.currentLocale.value = 'en');
      for (final message in [
        'Use your left arm for this exercise.',
        'Use your right arm for this exercise.',
      ]) {
        expect(RegExp(r'[\u0900-\u097f]').hasMatch(tr(message)), true);
      }
    });
  });

  group('single-leg lower body, locked leg', () {
    test('locked right heel slide ignores left-leg movement', () {
      final p = lowerProfiles[kHeelSlide]!;
      final e = LowerBodyAssessment(kHeelSlide, side: 'right');
      final ignored = runLower(e, kHeelSlide, lowerAngles(p.rest, p.peak));
      expect(ignored, isEmpty);
      expect(e.repCount, 0);
      // The same left-leg cycle counts when no leg is locked.
      final auto = LowerBodyAssessment(kHeelSlide);
      expect(runLower(auto, kHeelSlide, lowerAngles(p.rest, p.peak)), hasLength(1));

      final counted = runLower(
        e,
        kHeelSlide,
        lowerAngles(p.rest, p.peak),
        startTime: 10,
        adjustPose: rightNearSide,
      );
      expect(counted, hasLength(1));
      expect(counted.single['hand'], 'Right');
      expect(counted.single['form'], 'correct',
          reason: '${counted.single['feedback_details']}');
    });

    test('locked leg not visible: no count and a leg-specific message', () {
      final p = lowerProfiles[kHeelSlide]!;
      final feedback = <String>[];
      final e = LowerBodyAssessment(kHeelSlide, side: 'right');
      final reps = runLower(
        e,
        kHeelSlide,
        lowerAngles(p.rest, p.peak),
        adjustPose: (points) {
          for (final i in [24, 26, 28, 30]) {
            points[i]['visibility'] = .1;
          }
          return points;
        },
        feedback: feedback,
      );
      expect(reps, isEmpty);
      expect(e.repCount, 0);
      expect(
        feedback.every(
          (f) => f.endsWith(
            'Show your right leg clearly, then return to the starting position.',
          ),
        ),
        true,
        reason: feedback.join('\n'),
      );
      AppLocaleService.currentLocale.value = 'hi';
      addTearDown(() => AppLocaleService.currentLocale.value = 'en');
      expect(
        RegExp(r'[\u0900-\u097f]').hasMatch(
          tr('Show your right leg clearly, then return to the starting position.'),
        ),
        true,
      );
    });

    for (final id in ExerciseSide.singleLegExercises) {
      test('$id: locked left counts the left leg and never switches', () {
        final p = lowerProfiles[id]!;
        final e = LowerBodyAssessment(id, side: 'left');
        final reps = runLower(e, id, lowerAngles(p.rest, p.peak));
        expect(reps, hasLength(1));
        expect(reps.single['hand'], 'Left');
        expect(reps.single['form'], 'correct',
            reason: '${reps.single['feedback_details']}');
        final mirrored = runLower(
          e,
          id,
          lowerAngles(p.rest, p.peak),
          startTime: 10,
          adjustPose: rightNearSide,
        );
        expect(mirrored, isEmpty);
      });
    }

    test('squat and mini squat ignore a side', () {
      for (final id in [kSquat, kMiniSquat]) {
        expect(LowerBodyAssessment(id, side: 'left').side, isNull);
      }
    });
  });
}
