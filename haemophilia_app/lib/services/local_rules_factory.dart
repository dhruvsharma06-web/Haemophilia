import '../utils/exercise_utils.dart';
import 'exercise_rules.dart';
import 'lower_body_assessment.dart';
import 'patient_calibration.dart';

/// Builds the on-device rule engine for [exercise]. [side] is the side locked
/// by the doctor's assignment, or null for the default behaviour.
ExerciseRulesAssessment createLocalRules(
  String exercise, {
  String hand = 'Left',
  CalibrationResult? calibration,
  String? side,
}) {
  final rule = ExerciseRule.forExercise(exercise);
  return rule.isUpperBody
      ? ExerciseRulesAssessment(
          exercise,
          hand: hand,
          calibration: calibration,
          side: side,
        )
      : LowerBodyAssessment(exercise, calibration: calibration, side: side);
}

/// Side for the live session. Practice sessions ignore any side.
String? sessionSide({
  required bool assignedMode,
  Map<String, dynamic>? entry,
}) => assignedMode ? ExerciseSide.fromEntry(entry) : null;

/// Starting hand for the engine: the locked side, else alternate by reps.
String initialHand({required String? side, required int correctReps}) =>
    ExerciseSide.engineHand(side) ?? (correctReps.isOdd ? 'Right' : 'Left');
