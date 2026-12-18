import 'dart:math' as math;

import 'package:cloud_firestore/cloud_firestore.dart';

import '../utils/exercise_utils.dart';
import 'elbow_world_assessment.dart';
import 'exercise_rules.dart';
import 'local_test_config.dart';

/// How the target angle for one patient and exercise is chosen.
enum CalibrationMode { standard, adaptive, manual }

/// The doctor's choice, stored at `users/{patient}/calibrations/{exercise}`.
class CalibrationSettings {
  final CalibrationMode mode;
  final double? manualTarget;
  const CalibrationSettings({
    this.mode = CalibrationMode.standard,
    this.manualTarget,
  });

  static const standard = CalibrationSettings();

  factory CalibrationSettings.fromMap(Map<String, dynamic>? data) {
    final mode = CalibrationMode.values.where(
      (value) => value.name == data?['mode'],
    );
    final manual = data?['manualTarget'];
    return CalibrationSettings(
      mode: mode.isEmpty ? CalibrationMode.standard : mode.first,
      manualTarget: manual is num && manual.isFinite ? manual.toDouble() : null,
    );
  }
}

/// The target actually used in a session, recorded on every repetition.
class CalibrationResult {
  final String exercise;

  /// `standard`, `adaptive`, `manual`, `insufficient_history` or `unsupported`.
  final String status;
  final double target;
  final double minimumRom;
  final double standardTarget;
  final double? capability;
  final int repsUsed;
  final int sessionsUsed;

  /// Locked side this result was computed for (`left`/`right`), or null.
  final String? side;

  /// Which doctor setting applied when a side is locked: `side` (the
  /// `{exercise}__{side}` doc), `exercise` (the exercise doc) or `standard`.
  final String? settingsSource;

  const CalibrationResult({
    required this.exercise,
    required this.status,
    required this.target,
    required this.minimumRom,
    required this.standardTarget,
    this.capability,
    this.repsUsed = 0,
    this.sessionsUsed = 0,
    this.side,
    this.settingsSource,
  });

  CalibrationResult _forSide(String side, String source) => CalibrationResult(
    exercise: exercise,
    status: status,
    target: target,
    minimumRom: minimumRom,
    standardTarget: standardTarget,
    capability: capability,
    repsUsed: repsUsed,
    sessionsUsed: sessionsUsed,
    side: side,
    settingsSource: source,
  );

  bool get personalised => status == 'adaptive' || status == 'manual';

  Map<String, dynamic> toMap() => {
    'status': status,
    'target': double.parse(target.toStringAsFixed(1)),
    'minimumRom': double.parse(minimumRom.toStringAsFixed(1)),
    'standardTarget': standardTarget,
    if (capability != null)
      'capability': double.parse(capability!.toStringAsFixed(1)),
    'repsUsed': repsUsed,
    'sessionsUsed': sessionsUsed,
    'algorithm': PatientCalibration.algorithmVersion,
    if (side != null) 'side': side,
    if (settingsSource != null) 'settingsSource': settingsSource,
  };
}

/// Adaptive, patient-specific targets for the angle-rule exercises.
///
/// The patient's capability is a robust high percentile of the peak angle
/// they actually reached in recent sessions (p80 of maxima for exercises that
/// increase the angle, p20 of minima for those that decrease it), so one
/// tracking spike cannot move it. The target is set a small progression step
/// beyond that capability, and is always bounded:
///
/// * never beyond the standard target, so it is never harder or deeper than
///   the default prescription (this also keeps the mini-squat depth limit);
/// * at least [minimumMovement] degrees past the rep-onset angle, so a
///   repetition still requires real movement.
///
/// Elbow flexion/extension and shoulder rotation use thresholds measured from
/// supplied calibration files and are deliberately excluded. The one
/// exception: with one arm locked, a doctor may set a MANUAL per-arm flexion
/// target for elbow flexion/extension (see [elbowSideManual]); it overrides a
/// person-specific reference, not a clinical target. Adaptive mode and a
/// both-arms setting stay unsupported for that exercise.
class PatientCalibration {
  static const algorithmVersion = 'adaptive_rom_v1';
  static const minimumReps = 6;
  static const minimumSessions = 2;
  static const historyWindow = Duration(days: 30);
  static const progressionStep = 3.0;
  static const minimumMovement = 15.0;

  static const supportedExercises = {
    kAssistedShoulderFlexion,
    kAssistedElbowFlexionV5,
    kHeelSlide,
    kMiniSquat,
    kSeatedKneeExtension,
    kStraightLegRaise,
    kTerminalKneeExtension,
    kSquat,
  };

  static bool supports(String exercise) =>
      supportedExercises.contains(normalizeExerciseId(exercise));

  /// Exercises with a per-side doctor setting: calibration-supported
  /// exercises that also offer a side choice.
  static bool supportsSide(String exercise) =>
      ExerciseSide.supports(exercise) &&
      (supports(exercise) ||
          normalizeExerciseId(exercise) == kElbowFlexionExtension);

  /// Only a manual target may be set (no adaptive mode).
  static bool manualOnly(String exercise) =>
      normalizeExerciseId(exercise) == kElbowFlexionExtension;

  /// Only per-side settings exist (no default/both-arms doc).
  static bool sideOnly(String exercise) =>
      normalizeExerciseId(exercise) == kElbowFlexionExtension;

  /// Per-arm manual flexion target for elbow flexion & extension.
  ///
  /// The doctor's target T is bounded to [flexion reference, extension
  /// reference - 15 deg]: never harder than the arm's person-specific
  /// reference, and always at least [minimumMovement] of bend. The minimum
  /// ROM follows [compute]'s `romFor` shape, with the arm's extension
  /// reference in place of the onset angle: min(arm ROM min, max(15,
  /// 0.8 x (extension reference - T))). A target equal to the reference keeps
  /// the reference ROM min. Extension and return-error references are not
  /// changed.
  static ({double target, double minimumRom}) elbowSideManual(
    String side,
    double manualTarget,
  ) {
    final left = side == ExerciseSide.left;
    final extension = left
        ? ElbowWorldAssessment.leftExtensionMin
        : ElbowWorldAssessment.rightExtensionMin;
    final flexion = left
        ? ElbowWorldAssessment.leftFlexionMax
        : ElbowWorldAssessment.rightFlexionMax;
    final romMin = left
        ? ElbowWorldAssessment.leftRomMin
        : ElbowWorldAssessment.rightRomMin;
    final target = manualTarget
        .clamp(flexion, extension - minimumMovement)
        .toDouble();
    final rom = target == flexion
        ? romMin
        : math.min(
            romMin,
            math.max(minimumMovement, 0.8 * (extension - target)),
          );
    return (target: target, minimumRom: rom);
  }

  /// Firestore id of the settings doc: `{exercise}` for the default, or
  /// `{exercise}__left` / `{exercise}__right` for a locked side.
  static String docId(String exercise, [String? side]) {
    final id = normalizeExerciseId(exercise);
    final locked = ExerciseSide.parse(side, id);
    return locked == null ? id : '${id}__$locked';
  }

  /// Settings for a locked side: the side doc if it exists, else the
  /// exercise doc, else the standard rule. Returns the settings and which
  /// doc they came from (`side`, `exercise` or `standard`).
  static (CalibrationSettings, String) resolveSettings({
    Map<String, dynamic>? sideDoc,
    Map<String, dynamic>? exerciseDoc,
  }) {
    if (sideDoc != null) return (CalibrationSettings.fromMap(sideDoc), 'side');
    if (exerciseDoc != null) {
      return (CalibrationSettings.fromMap(exerciseDoc), 'exercise');
    }
    return (CalibrationSettings.standard, 'standard');
  }

  /// Pure computation; [history] holds saved repetition records
  /// (`users/{uid}/assessments`). With a locked [side], adaptive mode uses
  /// only rows saved with the same `side`; rows without one (recorded
  /// before single-side mode) are excluded.
  static CalibrationResult compute({
    required String exercise,
    required CalibrationSettings settings,
    required List<Map<String, dynamic>> history,
    required DateTime now,
    String? side,
  }) {
    final id = normalizeExerciseId(exercise);
    final locked = supportsSide(id) ? ExerciseSide.parse(side, id) : null;
    if (id == kElbowFlexionExtension && locked != null) {
      return _computeElbowSide(locked, settings);
    }
    final rule = ExerciseRule.forExercise(id);
    final standard = CalibrationResult(
      exercise: id,
      status: 'standard',
      target: rule.target,
      minimumRom: rule.minimumRom,
      standardTarget: rule.target,
    );
    if (!supports(id) || rule.relative) {
      return CalibrationResult(
        exercise: id,
        status: 'unsupported',
        target: rule.target,
        minimumRom: rule.minimumRom,
        standardTarget: rule.target,
      );
    }
    final direction = rule.increasing ? 1.0 : -1.0;
    final easiest = rule.enter + direction * minimumMovement;

    double bounded(double value) => rule.increasing
        ? value.clamp(math.min(easiest, rule.target), rule.target).toDouble()
        : value.clamp(rule.target, math.max(easiest, rule.target)).toDouble();

    double romFor(double target) => math.min(
      rule.minimumRom,
      math.max(minimumMovement, 0.8 * (target - rule.enter).abs()),
    );

    switch (settings.mode) {
      case CalibrationMode.standard:
        return standard;
      case CalibrationMode.manual:
        final manual = settings.manualTarget;
        if (manual == null) return standard;
        final target = bounded(manual);
        return CalibrationResult(
          exercise: id,
          status: 'manual',
          target: target,
          minimumRom: romFor(target),
          standardTarget: rule.target,
        );
      case CalibrationMode.adaptive:
        break;
    }

    final peaks = <double>[];
    final sessions = <String>{};
    for (final row in history) {
      if (normalizeExerciseId(row['exercise']?.toString()) != id) continue;
      // Sided sessions use only their own side's rows; an unlocked session
      // leaves out rows recorded with one side locked.
      if (locked != null && row['side'] != locked) continue;
      if (locked == null &&
          (row['side'] == ExerciseSide.left ||
              row['side'] == ExerciseSide.right)) {
        continue;
      }
      final created = row['createdAt'];
      final when = created is Timestamp
          ? created.toDate()
          : created is DateTime
          ? created
          : null;
      if (when == null || now.difference(when) > historyWindow) continue;
      final peak = row[rule.increasing ? 'maximumAngle' : 'minimumAngle'];
      if (peak is! num || !peak.isFinite || peak < 0 || peak > 180) continue;
      peaks.add(peak.toDouble());
      final session = row['sessionId'];
      if (session is String && session.isNotEmpty) sessions.add(session);
    }
    if (peaks.length < minimumReps || sessions.length < minimumSessions) {
      return CalibrationResult(
        exercise: id,
        status: 'insufficient_history',
        target: rule.target,
        minimumRom: rule.minimumRom,
        standardTarget: rule.target,
        repsUsed: peaks.length,
        sessionsUsed: sessions.length,
      );
    }
    final capability = percentile(peaks, rule.increasing ? 0.8 : 0.2);
    final target = bounded(capability + direction * progressionStep);
    return CalibrationResult(
      exercise: id,
      status: 'adaptive',
      target: target,
      minimumRom: romFor(target),
      standardTarget: rule.target,
      capability: capability,
      repsUsed: peaks.length,
      sessionsUsed: sessions.length,
    );
  }

  static CalibrationResult _computeElbowSide(
    String side,
    CalibrationSettings settings,
  ) {
    final left = side == ExerciseSide.left;
    final reference = left
        ? ElbowWorldAssessment.leftFlexionMax
        : ElbowWorldAssessment.rightFlexionMax;
    final referenceRom = left
        ? ElbowWorldAssessment.leftRomMin
        : ElbowWorldAssessment.rightRomMin;
    final manual = settings.manualTarget;
    if (settings.mode == CalibrationMode.manual && manual != null) {
      final value = elbowSideManual(side, manual);
      return CalibrationResult(
        exercise: kElbowFlexionExtension,
        status: 'manual',
        target: value.target,
        minimumRom: value.minimumRom,
        standardTarget: reference,
      );
    }
    return CalibrationResult(
      exercise: kElbowFlexionExtension,
      status: settings.mode == CalibrationMode.adaptive
          ? 'unsupported'
          : 'standard',
      target: reference,
      minimumRom: referenceRom,
      standardTarget: reference,
    );
  }

  /// Linear-interpolated percentile, [fraction] in 0..1.
  static double percentile(List<double> values, double fraction) {
    final sorted = [...values]..sort();
    if (sorted.length == 1) return sorted.first;
    final position = fraction.clamp(0.0, 1.0) * (sorted.length - 1);
    final lower = position.floor();
    final upper = position.ceil();
    return sorted[lower] + (sorted[upper] - sorted[lower]) * (position - lower);
  }

  /// Loads the doctor's setting and recent history for the signed-in patient.
  /// Any failure falls back to the standard target; it never blocks a session.
  static Future<CalibrationResult> load(String exercise, {String? side}) async {
    final id = normalizeExerciseId(exercise);
    final locked = supportsSide(id) ? ExerciseSide.parse(side, id) : null;
    if (locked != null) return _loadSide(id, locked);
    final uid = LocalTestConfig.auth.currentUser?.uid;
    final fallback = compute(
      exercise: id,
      settings: CalibrationSettings.standard,
      history: const [],
      now: DateTime.now(),
    );
    if (uid == null || !supports(id)) return fallback;
    try {
      final user = LocalTestConfig.database.collection('users').doc(uid);
      final settings = CalibrationSettings.fromMap(
        (await user
                .collection('calibrations')
                .doc(id)
                .get()
                .timeout(const Duration(seconds: 3)))
            .data(),
      );
      if (settings.mode != CalibrationMode.adaptive) {
        return compute(
          exercise: id,
          settings: settings,
          history: const [],
          now: DateTime.now(),
        );
      }
      final history = await user
          .collection('assessments')
          .orderBy('createdAt', descending: true)
          .limit(300)
          .get()
          .timeout(const Duration(seconds: 4));
      return compute(
        exercise: id,
        settings: settings,
        history: [for (final doc in history.docs) doc.data()],
        now: DateTime.now(),
      );
    } catch (_) {
      return fallback;
    }
  }

  static Future<CalibrationResult> _loadSide(String id, String side) async {
    final fallback = compute(
      exercise: id,
      settings: CalibrationSettings.standard,
      history: const [],
      now: DateTime.now(),
      side: side,
    )._forSide(side, 'standard');
    final uid = LocalTestConfig.auth.currentUser?.uid;
    if (uid == null) return fallback;
    try {
      final user = LocalTestConfig.database.collection('users').doc(uid);
      final docs = user.collection('calibrations');
      final results = await Future.wait([
        docs.doc(docId(id, side)).get(),
        docs.doc(id).get(),
      ]).timeout(const Duration(seconds: 3));
      final (settings, source) = resolveSettings(
        sideDoc: results[0].exists ? results[0].data() : null,
        // Elbow flexion & extension has no both-arms setting to fall back to.
        exerciseDoc: results[1].exists && !sideOnly(id)
            ? results[1].data()
            : null,
      );
      var history = const <Map<String, dynamic>>[];
      if (settings.mode == CalibrationMode.adaptive && !manualOnly(id)) {
        final rows = await user
            .collection('assessments')
            .orderBy('createdAt', descending: true)
            .limit(300)
            .get()
            .timeout(const Duration(seconds: 4));
        history = [for (final doc in rows.docs) doc.data()];
      }
      return compute(
        exercise: id,
        settings: settings,
        history: history,
        now: DateTime.now(),
        side: side,
      )._forSide(side, source);
    } catch (_) {
      return fallback;
    }
  }

  /// Doctor or admin: set the mode for one patient and exercise, either the
  /// default (no [side]) or one locked side (`left`/`right`).
  static Future<void> saveSettings({
    required String patientId,
    required String exercise,
    required CalibrationMode mode,
    double? manualTarget,
    String? side,
  }) async {
    final uid = LocalTestConfig.auth.currentUser?.uid;
    if (uid == null) throw StateError('Please sign in.');
    await LocalTestConfig.database
        .collection('users')
        .doc(patientId)
        .collection('calibrations')
        .doc(docId(exercise, side))
        .set({
          'mode': mode.name,
          if (mode == CalibrationMode.manual) 'manualTarget': manualTarget,
          'updatedBy': uid,
          'updatedAt': FieldValue.serverTimestamp(),
        });
  }
}
