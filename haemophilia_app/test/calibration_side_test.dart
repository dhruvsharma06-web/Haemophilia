import 'package:flutter_test/flutter_test.dart';
import 'package:haemophilia_app/services/exercise_rules.dart';
import 'package:haemophilia_app/services/patient_calibration.dart';
import 'package:haemophilia_app/utils/exercise_utils.dart';

final _now = DateTime(2026, 6, 30, 12);
const _adaptive = CalibrationSettings(mode: CalibrationMode.adaptive);

Map<String, dynamic> _row({
  required String exercise,
  required double peak,
  required String session,
  String? side,
  int daysAgo = 1,
}) {
  final rule = ExerciseRule.forExercise(exercise);
  return {
    'exercise': exercise,
    'createdAt': _now.subtract(Duration(days: daysAgo)),
    rule.increasing ? 'maximumAngle' : 'minimumAngle': peak,
    'sessionId': session,
    'side': ?side,
  };
}

List<Map<String, dynamic>> _rows(
  String exercise,
  int count, {
  String? side,
  double base = 60,
  int daysAgo = 1,
  String prefix = 's',
}) => [
  for (var i = 0; i < count; i++)
    _row(
      exercise: exercise,
      peak: base + i,
      session: '$prefix${i % 2}',
      side: side,
      daysAgo: daysAgo,
    ),
];

void main() {
  group('supportsSide', () {
    test('true for sided exercises', () {
      for (final id in [
        kAssistedElbowFlexionV5,
        kHeelSlide,
        kStraightLegRaise,
        kSeatedKneeExtension,
        kTerminalKneeExtension,
      ]) {
        expect(PatientCalibration.supportsSide(id), isTrue, reason: id);
      }
    });

    test('false for the rest', () {
      for (final id in [
        kSquat,
        'mini_squat',
        'assisted_shoulder_flexion',
        'shoulder_rotation',
      ]) {
        expect(PatientCalibration.supportsSide(id), isFalse, reason: id);
      }
    });

    test('elbow flexion/extension: per arm only (manual target)', () {
      expect(PatientCalibration.supportsSide(kElbowFlexionExtension), isTrue);
      expect(PatientCalibration.supports(kElbowFlexionExtension), isFalse);
    });
  });

  group('docId', () {
    test('no side', () {
      expect(PatientCalibration.docId('heel_slide'), 'heel_slide');
    });
    test('left and right', () {
      expect(
        PatientCalibration.docId('heel_slide', 'left'),
        'heel_slide__left',
      );
      expect(
        PatientCalibration.docId('heel_slide', 'right'),
        'heel_slide__right',
      );
    });
    test('invalid side falls back to exercise id', () {
      expect(PatientCalibration.docId('heel_slide', 'Left'), 'heel_slide');
      expect(PatientCalibration.docId('heel_slide', 'both'), 'heel_slide');
    });
    test('side on unsupported exercise is ignored', () {
      expect(PatientCalibration.docId('squat', 'left'), 'squat');
    });
    test('accepts display names', () {
      expect(PatientCalibration.docId('Heel Slide'), 'heel_slide');
      expect(
        PatientCalibration.docId('Heel Slide', 'left'),
        'heel_slide__left',
      );
    });
  });

  group('resolveSettings', () {
    test('side doc wins over exercise doc', () {
      final (settings, source) = PatientCalibration.resolveSettings(
        sideDoc: {'mode': 'manual', 'manualTarget': 70},
        exerciseDoc: {'mode': 'adaptive'},
      );
      expect(source, 'side');
      expect(settings.mode, CalibrationMode.manual);
      expect(settings.manualTarget, 70);
    });

    test('exercise doc used when side doc missing', () {
      final (settings, source) = PatientCalibration.resolveSettings(
        exerciseDoc: {'mode': 'manual', 'manualTarget': 55},
      );
      expect(source, 'exercise');
      expect(settings.mode, CalibrationMode.manual);
      expect(settings.manualTarget, 55);
    });

    test('standard when both missing', () {
      final (settings, source) = PatientCalibration.resolveSettings();
      expect(source, 'standard');
      expect(settings.mode, CalibrationMode.standard);
      expect(settings.manualTarget, isNull);
    });

    test('manual target comes from the chosen doc only', () {
      final (settings, _) = PatientCalibration.resolveSettings(
        sideDoc: {'mode': 'adaptive'},
        exerciseDoc: {'mode': 'manual', 'manualTarget': 40},
      );
      expect(settings.mode, CalibrationMode.adaptive);
      expect(settings.manualTarget, isNull);
    });
  });

  group('sided adaptive compute', () {
    const id = kHeelSlide;
    final rule = ExerciseRule.forExercise(id);
    final fraction = rule.increasing ? 0.8 : 0.2;

    List<Map<String, dynamic>> noise() => [
      ..._rows(id, 8, side: 'right', base: 30, prefix: 'r'),
      ..._rows(id, 8, side: 'both', base: 31, prefix: 'b'),
      ..._rows(id, 8, base: 32, prefix: 'n'),
    ];

    test('only matching-side rows count', () {
      final left = _rows(id, 6, side: 'left', base: 80, prefix: 'l');
      final result = PatientCalibration.compute(
        exercise: id,
        settings: _adaptive,
        history: [...noise(), ...left],
        now: _now,
        side: 'left',
      );
      final peaks = [
        for (final r in left)
          (r[rule.increasing ? 'maximumAngle' : 'minimumAngle'] as num)
              .toDouble(),
      ];
      expect(result.status, 'adaptive');
      expect(result.repsUsed, 6);
      expect(result.capability, PatientCalibration.percentile(peaks, fraction));
    });

    test('5 left rows plus legacy rows is insufficient', () {
      final result = PatientCalibration.compute(
        exercise: id,
        settings: _adaptive,
        history: [
          ..._rows(id, 5, side: 'left', base: 80, prefix: 'l'),
          ..._rows(id, 10, base: 70, prefix: 'n'),
        ],
        now: _now,
        side: 'left',
      );
      expect(result.status, 'insufficient_history');
      expect(result.repsUsed, 5);
    });

    test('left rows older than 30 days are excluded', () {
      final result = PatientCalibration.compute(
        exercise: id,
        settings: _adaptive,
        history: [
          ..._rows(id, 3, side: 'left', base: 80, prefix: 'l'),
          ..._rows(id, 6, side: 'left', base: 80, daysAgo: 31, prefix: 'o'),
        ],
        now: _now,
        side: 'left',
      );
      expect(result.status, 'insufficient_history');
      expect(result.repsUsed, 3);
    });

    test('left-only history does not serve right', () {
      final result = PatientCalibration.compute(
        exercise: id,
        settings: _adaptive,
        history: _rows(id, 8, side: 'left', base: 80, prefix: 'l'),
        now: _now,
        side: 'right',
      );
      expect(result.status, 'insufficient_history');
      expect(result.repsUsed, 0);
    });

    test('null side uses legacy and unlocked rows, not one-side rows', () {
      final history = [
        ..._rows(id, 6, side: 'left', base: 80, prefix: 'l'),
        ..._rows(id, 8, side: 'right', base: 30, prefix: 'r'),
        ..._rows(id, 8, side: 'both', base: 31, prefix: 'b'),
        ..._rows(id, 8, base: 32, prefix: 'n'),
      ];
      final result = PatientCalibration.compute(
        exercise: id,
        settings: _adaptive,
        history: history,
        now: _now,
      );
      // 8 'both' + 8 legacy rows; the 14 left/right rows are left out.
      expect(result.repsUsed, 16);
      expect(result.status, 'adaptive');
    });

    test('null side with only legacy rows behaves as before', () {
      final history = _rows(id, 8, base: 32, prefix: 'n');
      final result = PatientCalibration.compute(
        exercise: id,
        settings: _adaptive,
        history: history,
        now: _now,
      );
      expect(result.repsUsed, history.length);
    });

    test('manual mode with a side behaves like no side', () {
      const manual = CalibrationSettings(
        mode: CalibrationMode.manual,
        manualTarget: 70,
      );
      final plain = PatientCalibration.compute(
        exercise: id,
        settings: manual,
        history: const [],
        now: _now,
      );
      final sided = PatientCalibration.compute(
        exercise: id,
        settings: manual,
        history: const [],
        now: _now,
        side: 'left',
      );
      expect(sided.status, 'manual');
      expect(sided.target, plain.target);
      expect(sided.minimumRom, plain.minimumRom);
    });
  });

  group('side ignored on unsupported exercise', () {
    test('squat result equals side-null result', () {
      final history = [
        ..._rows(kSquat, 8, side: 'left', base: 80, prefix: 'l'),
        ..._rows(kSquat, 8, base: 70, prefix: 'n'),
      ];
      final plain = PatientCalibration.compute(
        exercise: kSquat,
        settings: _adaptive,
        history: history,
        now: _now,
      );
      final sided = PatientCalibration.compute(
        exercise: kSquat,
        settings: _adaptive,
        history: history,
        now: _now,
        side: 'left',
      );
      expect(sided.toMap(), plain.toMap());
      expect(sided.repsUsed, plain.repsUsed);
    });
  });

  group('CalibrationResult.toMap', () {
    test('default result keeps the original key set', () {
      final result = PatientCalibration.compute(
        exercise: kHeelSlide,
        settings: _adaptive,
        history: _rows(kHeelSlide, 8, base: 80),
        now: _now,
      );
      expect(result.toMap().keys.toSet(), {
        'status',
        'target',
        'minimumRom',
        'standardTarget',
        'capability',
        'repsUsed',
        'sessionsUsed',
        'algorithm',
      });
      final standard = PatientCalibration.compute(
        exercise: kHeelSlide,
        settings: CalibrationSettings.standard,
        history: const [],
        now: _now,
      );
      expect(standard.toMap().keys.toSet(), {
        'status',
        'target',
        'minimumRom',
        'standardTarget',
        'repsUsed',
        'sessionsUsed',
        'algorithm',
      });
    });

    test('compute does not set side or settingsSource', () {
      final result = PatientCalibration.compute(
        exercise: kHeelSlide,
        settings: _adaptive,
        history: _rows(kHeelSlide, 8, side: 'left', base: 80),
        now: _now,
        side: 'left',
      );
      expect(result.side, isNull);
      expect(result.settingsSource, isNull);
      expect(result.toMap().containsKey('side'), isFalse);
      expect(result.toMap().containsKey('settingsSource'), isFalse);
    });

    test('side and settingsSource appear when set', () {
      const result = CalibrationResult(
        exercise: kHeelSlide,
        status: 'standard',
        target: 1,
        minimumRom: 1,
        standardTarget: 1,
        side: 'left',
        settingsSource: 'side',
      );
      final map = result.toMap();
      expect(map['side'], 'left');
      expect(map['settingsSource'], 'side');
    });
  });

  test('assisted elbow: sided adaptive uses only matching-arm history', () {
    final rule = ExerciseRule.forExercise(kAssistedElbowFlexionV5);
    expect(rule.relative, false);
    final now = DateTime(2026, 12, 18);
    final field = rule.increasing ? 'maximumAngle' : 'minimumAngle';
    final rows = <Map<String, dynamic>>[
      for (var i = 0; i < 6; i++)
        {
          'exercise': kAssistedElbowFlexionV5,
          'createdAt': now.subtract(Duration(days: i)),
          field: 80.0 + i,
          'sessionId': 's${i % 2}',
          'side': 'right',
        },
      for (var i = 0; i < 6; i++)
        {
          'exercise': kAssistedElbowFlexionV5,
          'createdAt': now.subtract(Duration(days: i)),
          field: 40.0,
          'sessionId': 'b${i % 2}',
          'side': 'both',
        },
    ];
    final right = PatientCalibration.compute(
      exercise: kAssistedElbowFlexionV5,
      settings: const CalibrationSettings(mode: CalibrationMode.adaptive),
      history: rows,
      now: now,
      side: 'right',
    );
    expect(right.status, 'adaptive');
    expect(right.repsUsed, 6);
    expect(
      right.capability,
      PatientCalibration.percentile([
        for (var i = 0; i < 6; i++) 80.0 + i,
      ], rule.increasing ? .8 : .2),
    );
    final left = PatientCalibration.compute(
      exercise: kAssistedElbowFlexionV5,
      settings: const CalibrationSettings(mode: CalibrationMode.adaptive),
      history: rows,
      now: now,
      side: 'left',
    );
    expect(left.status, 'insufficient_history');
    expect(left.repsUsed, 0);
  });
}
