// Regression: with no `side`, every side-capable engine must produce exactly
// the output it produced before single-side mode existed. The golden file was
// written from the unchanged engines (main @ 1e85c3d) by running this test with
// --dart-define=UPDATE_SIDE_GOLDEN=true; do not regenerate it to make a
// failing change pass.
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;

import 'package:flutter_test/flutter_test.dart';
import 'package:haemophilia_app/services/elbow_world_assessment.dart';
import 'package:haemophilia_app/services/exercise_rules.dart';
import 'package:haemophilia_app/services/lower_body_assessment.dart';
import 'package:haemophilia_app/utils/exercise_utils.dart';

import 'helpers/side_fixtures.dart';

const _update = bool.fromEnvironment('UPDATE_SIDE_GOLDEN');
const _goldenPath = 'test/fixtures/side_default_regression_golden.json';

Map<String, dynamic> _summary(
  dynamic engine,
  List<Map<String, dynamic>> reps,
  List<String> feedback,
) => {
  'rep_count': engine.repCount,
  'correct_count': engine.correctCount,
  'reps': reps,
  'field_sets': [for (final rep in reps) (rep.keys.toList()..sort())],
  'feedback': feedback,
};

Map<String, dynamic> _scenarios() {
  final out = <String, dynamic>{};

  // Elbow flexion & extension, directly and through the dispatcher.
  for (final via in ['direct', 'dispatcher']) {
    ElbowDriver driver() => ElbowDriver(
      via == 'direct'
          ? ElbowWorldAssessment()
          : ExerciseRulesAssessment(kElbowFlexionExtension),
    );
    final clean = driver();
    for (var i = 0; i < 3; i++) {
      clean.cycle();
    }
    out['elbow_$via/clean_x3'] = _summary(
      clean.engine,
      clean.completed,
      clean.feedback,
    );
    final leftMiss = driver()..cycle(targetLeft: 95);
    out['elbow_$via/left_miss'] = _summary(
      leftMiss.engine,
      leftMiss.completed,
      leftMiss.feedback,
    );
    final rightMiss = driver()..cycle(targetRight: 110);
    out['elbow_$via/right_miss'] = _summary(
      rightMiss.engine,
      rightMiss.completed,
      rightMiss.feedback,
    );
    final asymmetric = driver()..cycle(targetLeft: 65, targetRight: 140);
    out['elbow_$via/asymmetric'] = _summary(
      asymmetric.engine,
      asymmetric.completed,
      asymmetric.feedback,
    );
    final oneArm = driver()..cycle(initialRight: null, targetRight: null);
    out['elbow_$via/right_out_of_frame'] = _summary(
      oneArm.engine,
      oneArm.completed,
      oneArm.feedback,
    );
  }

  // Assisted elbow flexion.
  for (final right in [false, true]) {
    final engine = ExerciseRulesAssessment(kAssistedElbowFlexionV5);
    final feedback = <String>[];
    final reps = runAssisted(
      engine,
      assistedMovement(),
      right: right,
      feedback: feedback,
    );
    out['assisted/${right ? 'right' : 'left'}'] = _summary(
      engine,
      reps,
      feedback,
    );
  }
  {
    final engine = ExerciseRulesAssessment(kAssistedElbowFlexionV5);
    final feedback = <String>[];
    final reps = <Map<String, dynamic>>[];
    for (var i = 0; i < 3; i++) {
      reps.addAll(
        runAssisted(
          engine,
          assistedMovement(),
          start: i * 8.0,
          feedback: feedback,
        ),
      );
    }
    out['assisted/left_x3'] = _summary(engine, reps, feedback);
  }
  {
    // Provisional support-arm movement, then the right arm works (role swap).
    final engine = ExerciseRulesAssessment(kAssistedElbowFlexionV5);
    final feedback = <String>[];
    final reps = [
      ...runAssisted(
        engine,
        [
          ...List.filled(12, 170.0),
          for (var i = 1; i <= 8; i++) 170 - 40 * i / 8,
        ],
        supported: (_) => false,
        feedback: feedback,
      ),
      ...runAssisted(
        engine,
        assistedMovement(),
        right: true,
        start: 2,
        feedback: feedback,
      ),
    ];
    out['assisted/role_swap'] = _summary(engine, reps, feedback);
  }
  {
    final engine = ExerciseRulesAssessment(kAssistedElbowFlexionV5);
    final feedback = <String>[];
    final reps = runAssisted(
      engine,
      assistedMovement(peak: 110),
      feedback: feedback,
    );
    out['assisted/partial'] = _summary(engine, reps, feedback);
  }

  // Lower body.
  for (final entry in lowerProfiles.entries) {
    final id = entry.key, p = entry.value;
    for (final (name, peak, adjust) in [
      ('clean', p.peak, null),
      ('shallow', p.shallow, null),
      ('right_near_side', p.peak, rightNearSide),
    ]) {
      final engine = LowerBodyAssessment(id);
      final feedback = <String>[];
      final reps = runLower(
        engine,
        id,
        lowerAngles(p.rest, peak),
        adjustPose: adjust,
        feedback: feedback,
      );
      out['lower_$id/$name'] = _summary(engine, reps, feedback);
    }
  }
  return out;
}

/// Exact comparison, except that doubles may differ by floating-point
/// rounding (the last printed digit varies between platforms).
void _compare(Object? actual, Object? golden, String path, List<String> out) {
  if (out.length > 5) return;
  if (actual is num &&
      golden is num &&
      (actual is double || golden is double)) {
    final tolerance = 1e-9 * math.max(1, golden.abs());
    if ((actual - golden).abs() > tolerance) {
      out.add('$path: $actual != $golden');
    }
  } else if (actual is Map && golden is Map) {
    if (actual.length != golden.length ||
        !golden.keys.every(actual.containsKey)) {
      out.add('$path: keys ${actual.keys} != ${golden.keys}');
      return;
    }
    for (final k in golden.keys) {
      _compare(actual[k], golden[k], '$path.$k', out);
    }
  } else if (actual is List && golden is List) {
    if (actual.length != golden.length) {
      out.add('$path: length ${actual.length} != ${golden.length}');
      return;
    }
    for (var i = 0; i < golden.length; i++) {
      _compare(actual[i], golden[i], '$path[$i]', out);
    }
  } else if (actual != golden) {
    out.add('$path: $actual != $golden');
  }
}

void main() {
  test('engines without a side match the pre-feature golden output', () {
    final actual = jsonDecode(jsonEncode(_scenarios())) as Map<String, dynamic>;
    final file = File(_goldenPath);
    if (_update) {
      file.writeAsStringSync(const JsonEncoder.withIndent(' ').convert(actual));
      return;
    }
    final golden = jsonDecode(file.readAsStringSync()) as Map<String, dynamic>;
    expect(actual.keys.toSet(), golden.keys.toSet());
    for (final key in golden.keys) {
      final differences = <String>[];
      _compare(actual[key], golden[key], key, differences);
      expect(differences, isEmpty, reason: 'scenario $key changed');
    }
  });

  test('golden scenarios exercise counting, errors and leg choice', () {
    final golden = jsonDecode(
      File(_goldenPath).readAsStringSync(),
    ) as Map<String, dynamic>;
    int reps(String key) => golden[key]['rep_count'] as int;
    int correct(String key) => golden[key]['correct_count'] as int;
    expect(reps('elbow_direct/clean_x3'), 3);
    expect(correct('elbow_direct/clean_x3'), 3);
    expect(correct('elbow_direct/left_miss'), 0);
    expect(reps('elbow_direct/right_out_of_frame'), 0);
    expect(reps('assisted/left_x3'), 3);
    expect(golden['assisted/role_swap']['reps'][0]['hand'], 'Right');
    for (final id in [
      kHeelSlide,
      kStraightLegRaise,
      kSeatedKneeExtension,
      kTerminalKneeExtension,
    ]) {
      expect(correct('lower_$id/clean'), 1, reason: id);
      expect(golden['lower_$id/right_near_side']['reps'][0]['hand'], 'Right');
    }
  });
}
