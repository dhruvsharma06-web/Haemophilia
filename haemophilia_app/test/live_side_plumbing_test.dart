import 'package:flutter_test/flutter_test.dart';
import 'package:haemophilia_app/services/exercise_rules.dart';
import 'package:haemophilia_app/services/local_rules_factory.dart';
import 'package:haemophilia_app/services/lower_body_assessment.dart';
import 'package:haemophilia_app/utils/exercise_utils.dart';

void main() {
  group('createLocalRules', () {
    test('elbow with side left', () {
      final r = createLocalRules('elbow_flexion_extension', side: 'left');
      expect(r, isA<ExerciseRulesAssessment>());
      expect(r, isNot(isA<LowerBodyAssessment>()));
      expect(r.side, 'left');
    });
    test('heel slide with side right', () {
      final r = createLocalRules('heel_slide', side: 'right');
      expect(r, isA<LowerBodyAssessment>());
      expect(r.side, 'right');
    });
    test('no side keeps defaults', () {
      final r = createLocalRules('elbow_flexion_extension');
      expect(r.side, isNull);
      expect(r.hand, 'Left');
    });
    test('hand Right without side', () {
      final r = createLocalRules('elbow_flexion_extension', hand: 'Right');
      expect(r.hand, 'Right');
    });
  });

  group('sessionSide', () {
    test('practice ignores side', () {
      expect(
        sessionSide(
          assignedMode: false,
          entry: {'exercise': 'heel_slide', 'side': 'left'},
        ),
        isNull,
      );
    });
    test('assigned uses side', () {
      expect(
        sessionSide(
          assignedMode: true,
          entry: {'exercise': 'heel_slide', 'side': 'left'},
        ),
        'left',
      );
    });
    test('unsupported exercise, wrong case, null entry', () {
      expect(
        sessionSide(
          assignedMode: true,
          entry: {'exercise': 'squat', 'side': 'left'},
        ),
        isNull,
      );
      expect(
        sessionSide(
          assignedMode: true,
          entry: {'exercise': 'heel_slide', 'side': 'Left'},
        ),
        isNull,
      );
      expect(sessionSide(assignedMode: true, entry: null), isNull);
    });
  });

  group('initialHand', () {
    test('no side alternates as today', () {
      expect(initialHand(side: null, correctReps: 0), 'Left');
      expect(initialHand(side: null, correctReps: 1), 'Right');
    });
    test('side locks hand', () {
      expect(initialHand(side: 'left', correctReps: 1), 'Left');
      expect(initialHand(side: 'right', correctReps: 0), 'Right');
    });
  });

  group('ExerciseSide.recordValue', () {
    test('values', () {
      expect(ExerciseSide.recordValue('elbow_flexion_extension', null), 'both');
      expect(ExerciseSide.recordValue('heel_slide', 'right'), 'right');
      expect(ExerciseSide.recordValue('squat', null), isNull);
    });
  });
}
