// Per-arm manual elbow flexion target (Phase 3, approved formula).
import 'package:flutter_test/flutter_test.dart';
import 'package:haemophilia_app/services/elbow_world_assessment.dart';
import 'package:haemophilia_app/services/exercise_rules.dart';
import 'package:haemophilia_app/services/patient_calibration.dart';
import 'package:haemophilia_app/utils/app_localizations.dart';
import 'package:haemophilia_app/utils/exercise_utils.dart';
import 'package:haemophilia_app/widgets/exercise_thresholds.dart';

import 'helpers/side_fixtures.dart';

CalibrationResult _manual(String side, double target) {
  final value = PatientCalibration.elbowSideManual(side, target);
  return CalibrationResult(
    exercise: kElbowFlexionExtension,
    status: 'manual',
    target: value.target,
    minimumRom: value.minimumRom,
    standardTarget: side == 'left'
        ? ElbowWorldAssessment.leftFlexionMax
        : ElbowWorldAssessment.rightFlexionMax,
    side: side,
    settingsSource: 'side',
  );
}

void main() {
  tearDown(() => AppLocaleService.currentLocale.value = 'en');

  group('formula', () {
    const left = ElbowWorldAssessment.leftExtensionMin;
    const right = ElbowWorldAssessment.rightExtensionMin;

    test('ROM min follows 0.8 x (extension reference - target)', () {
      final l = PatientCalibration.elbowSideManual('left', 100);
      expect(l.target, 100);
      expect(l.minimumRom, closeTo(.8 * (left - 100), 1e-9));
      expect(l.minimumRom, closeTo(42.07, .01));
      final r = PatientCalibration.elbowSideManual('right', 110);
      expect(r.minimumRom, closeTo(.8 * (right - 110), 1e-9));
      expect(r.minimumRom, closeTo(34.89, .01));
    });

    test('target is bounded and ROM min floors at 15 deg', () {
      final shallow = PatientCalibration.elbowSideManual('left', 145);
      expect(shallow.target, closeTo(left - 15, 1e-9));
      expect(shallow.minimumRom, 15);
      final straight = PatientCalibration.elbowSideManual('right', 175);
      expect(straight.target, closeTo(right - 15, 1e-9));
    });

    test(
      'never harder than the reference; at the reference ROM min is kept',
      () {
        for (final (side, flexion, rom) in [
          (
            'left',
            ElbowWorldAssessment.leftFlexionMax,
            ElbowWorldAssessment.leftRomMin,
          ),
          (
            'right',
            ElbowWorldAssessment.rightFlexionMax,
            ElbowWorldAssessment.rightRomMin,
          ),
        ]) {
          for (final requested in [20.0, flexion]) {
            final value = PatientCalibration.elbowSideManual(side, requested);
            expect(value.target, flexion, reason: '$side $requested');
            expect(value.minimumRom, rom, reason: '$side $requested');
          }
        }
      },
    );

    test('ROM min never exceeds the arm reference', () {
      for (var t = 0.0; t <= 180; t += 5) {
        expect(
          PatientCalibration.elbowSideManual('left', t).minimumRom,
          lessThanOrEqualTo(ElbowWorldAssessment.leftRomMin),
        );
        expect(
          PatientCalibration.elbowSideManual('right', t).minimumRom,
          lessThanOrEqualTo(ElbowWorldAssessment.rightRomMin),
        );
      }
    });
  });

  group('compute', () {
    final now = DateTime(2026, 12, 18);
    CalibrationResult compute(CalibrationSettings settings, String? side) =>
        PatientCalibration.compute(
          exercise: kElbowFlexionExtension,
          settings: settings,
          history: const [],
          now: now,
          side: side,
        );

    test('per-arm manual applies the formula', () {
      final result = compute(
        const CalibrationSettings(
          mode: CalibrationMode.manual,
          manualTarget: 100,
        ),
        'left',
      );
      expect(result.status, 'manual');
      expect(result.personalised, true);
      expect(result.target, 100);
      expect(result.minimumRom, closeTo(42.07, .01));
      expect(result.standardTarget, ElbowWorldAssessment.leftFlexionMax);
    });

    test('adaptive stays unsupported and standard keeps the reference', () {
      final adaptive = compute(
        const CalibrationSettings(mode: CalibrationMode.adaptive),
        'right',
      );
      expect(adaptive.status, 'unsupported');
      expect(adaptive.personalised, false);
      expect(adaptive.target, ElbowWorldAssessment.rightFlexionMax);
      final standard = compute(CalibrationSettings.standard, 'right');
      expect(standard.status, 'standard');
      expect(standard.minimumRom, ElbowWorldAssessment.rightRomMin);
    });

    test('without a side elbow stays unsupported, as before', () {
      final result = compute(
        const CalibrationSettings(
          mode: CalibrationMode.manual,
          manualTarget: 100,
        ),
        null,
      );
      expect(result.status, 'unsupported');
      expect(PatientCalibration.supports(kElbowFlexionExtension), false);
      expect(PatientCalibration.supportsSide(kElbowFlexionExtension), true);
      expect(PatientCalibration.manualOnly(kElbowFlexionExtension), true);
      expect(PatientCalibration.sideOnly(kElbowFlexionExtension), true);
      expect(PatientCalibration.manualOnly(kHeelSlide), false);
      expect(PatientCalibration.sideOnly(kAssistedElbowFlexionV5), false);
    });
  });

  group('engine', () {
    ElbowDriver leftCycle(ExerciseRulesAssessment engine, double target) {
      final d = ElbowDriver(engine);
      d.cycle(initialRight: null, targetLeft: target, targetRight: null);
      return d;
    }

    test('a per-arm target lets a shallower bend count on that arm', () {
      final reference = leftCycle(
        ExerciseRulesAssessment(kElbowFlexionExtension, side: 'left'),
        95,
      );
      expect(reference.completed.single['form'], 'incorrect');

      final d = leftCycle(
        ExerciseRulesAssessment(
          kElbowFlexionExtension,
          side: 'left',
          calibration: _manual('left', 100),
        ),
        95,
      );
      final rep = d.completed.single;
      expect(rep['form'], 'correct', reason: '${rep['feedback_details']}');
      expect(rep['required_target'], 100);
      final override = rep['threshold_override'] as Map;
      expect(override['source'], 'doctor_manual_per_arm');
      expect(override['flexion_max_deg'], 100);
      expect(override['rom_min_deg'], closeTo(42.07, .01));
      expect(override['replaces'], 'person_specific_candidate');
      // Extension and return references are unchanged.
      expect(rep['arm_metrics']['left']['return_completed'], true);
      expect(
        rep['thresholds']['left']['extension_min_deg'],
        ElbowWorldAssessment.leftExtensionMin,
      );
    });

    test('a target for the other arm, or an unlocked session, is ignored', () {
      final other = leftCycle(
        ExerciseRulesAssessment(
          kElbowFlexionExtension,
          side: 'left',
          calibration: _manual('right', 120),
        ),
        95,
      );
      expect(other.completed.single['form'], 'incorrect');
      expect(other.completed.single.containsKey('threshold_override'), false);

      final unlocked = ExerciseRulesAssessment(
        kElbowFlexionExtension,
        calibration: _manual('left', 100),
      );
      expect(
        identical(
          unlocked.rule,
          ExerciseRule.forExercise(kElbowFlexionExtension),
        ),
        true,
      );
      final d = ElbowDriver(unlocked)..cycle(targetLeft: 95);
      expect(d.completed.single['form'], 'incorrect');
      expect(d.completed.single['hand'], 'Both');
    });

    test('an elbow target never changes the two-arm references', () {
      final engine = ElbowWorldAssessment(flexionTarget: 120, minimumRom: 20);
      expect(engine.flexionTarget, isNull);
      expect(engine.minimumRom, isNull);
      final d = ElbowDriver(engine)..cycle(targetLeft: 95);
      expect(d.completed.single['form'], 'incorrect');
    });
  });

  group('panel', () {
    final custom = ExerciseRule.forExercise(kElbowFlexionExtension)
        .withTarget(100, 42.07);

    for (final language in ['en', 'hi']) {
      test('shows the doctor-set arm target ($language)', () {
        AppLocaleService.currentLocale.value = language;
        final text = localizedThresholds(custom, side: 'left');
        expect(text, contains('100.00'));
        expect(text, contains('42.07'));
        expect(
          text,
          isNot(
            contains(ElbowWorldAssessment.leftFlexionMax.toStringAsFixed(2)),
          ),
        );
        if (language == 'hi') {
          expect(RegExp(r'[\u0900-\u097f]').hasMatch(text), true);
        } else {
          expect(text, contains('Doctor-set target'));
        }
      });
    }

    test('without an override the reference is shown', () {
      final text = localizedThresholds(
        ExerciseRule.forExercise(kElbowFlexionExtension),
        side: 'left',
      );
      expect(
        text,
        contains(ElbowWorldAssessment.leftFlexionMax.toStringAsFixed(2)),
      );
      expect(text, isNot(contains('Doctor-set')));
    });
  });
}
