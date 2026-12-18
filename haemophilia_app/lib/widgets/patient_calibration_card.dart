import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:flutter/material.dart';

import '../services/elbow_world_assessment.dart';
import '../services/exercise_rules.dart';
import '../services/local_test_config.dart';
import '../services/patient_calibration.dart';
import '../utils/app_localizations.dart';
import '../utils/exercise_utils.dart';
import '../utils/firebase_errors.dart';

/// Side choices offered in the edit dialog: null (the default doc) first,
/// then left and right for exercises that support a per-side setting.
/// Side-only exercises (elbow flexion & extension) have no default option.
List<String?> sideOptionsFor(String id) => PatientCalibration.sideOnly(id)
    ? const [ExerciseSide.left, ExerciseSide.right]
    : PatientCalibration.supportsSide(id)
    ? const [null, ExerciseSide.left, ExerciseSide.right]
    : const [null];

/// Person-specific reference used as the default manual target per arm.
double _elbowReference(String? side) => side == ExerciseSide.right
    ? ElbowWorldAssessment.rightFlexionMax
    : ElbowWorldAssessment.leftFlexionMax;

/// Accepted per-arm manual elbow target range: from the arm's
/// person-specific flexion reference (hardest allowed) to its extension
/// reference minus the minimum movement (easiest allowed).
({double low, double high}) elbowManualBounds(String side) => (
  low: _elbowReference(side),
  high:
      (side == ExerciseSide.right
          ? ElbowWorldAssessment.rightExtensionMin
          : ElbowWorldAssessment.leftExtensionMin) -
      PatientCalibration.minimumMovement,
);

/// Splits a calibrations doc id into (exercise, side). `heel_slide` gives
/// (heel_slide, null); `heel_slide__left` gives (heel_slide, left). Unknown
/// suffixes, or a side on an exercise without per-side support, give null.
(String, String?)? parseCalibrationDocId(String docId) {
  final index = docId.indexOf('__');
  if (index < 0) {
    return PatientCalibration.sideOnly(docId) ? null : (docId, null);
  }
  final exercise = docId.substring(0, index);
  final side = docId.substring(index + 2);
  if (side != ExerciseSide.left && side != ExerciseSide.right) return null;
  if (!PatientCalibration.supportsSide(exercise)) return null;
  return (exercise, side);
}

/// Groups the stream's docs as exercise -> side -> settings. The default doc
/// is stored under the null side key.
Map<String, Map<String?, CalibrationSettings>> groupCalibrationDocs(
  Map<String, CalibrationSettings> byDocId,
) {
  final grouped = <String, Map<String?, CalibrationSettings>>{};
  byDocId.forEach((docId, settings) {
    final parsed = parseCalibrationDocId(docId);
    if (parsed == null) return;
    grouped.putIfAbsent(parsed.$1, () => {})[parsed.$2] = settings;
  });
  return grouped;
}

String _modeLabel(CalibrationMode mode) => switch (mode) {
  CalibrationMode.standard => 'Standard targets',
  CalibrationMode.adaptive => 'Adaptive (from recent sessions)',
  CalibrationMode.manual => 'Manual target',
};

/// "Apply to" choice in the edit dialog: default, left or right.
class CalibrationSideSelector extends StatelessWidget {
  final String exercise;
  final String? side;
  final ValueChanged<String?>? onChanged;

  const CalibrationSideSelector({
    super.key,
    required this.exercise,
    required this.side,
    required this.onChanged,
  });

  @override
  Widget build(BuildContext context) {
    final options = sideOptionsFor(exercise);
    if (options.length < 2) return const SizedBox.shrink();
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(tr('Side'), style: Theme.of(context).textTheme.labelLarge),
        const SizedBox(height: 4),
        Wrap(
          spacing: 8,
          runSpacing: 8,
          children: [
            for (final option in options)
              ChoiceChip(
                label: Text(
                  tr(
                    option == null
                        ? ExerciseSide.optionLabel(exercise, null)
                        : ExerciseSide.activeLabel(exercise, option)!,
                  ),
                ),
                selected: side == option,
                onSelected: onChanged == null
                    ? null
                    : (_) => onChanged!(option),
              ),
          ],
        ),
        const SizedBox(height: 12),
      ],
    );
  }
}

/// Extra list line for an existing side doc.
class CalibrationSideLine extends StatelessWidget {
  final String exercise;
  final String side;
  final CalibrationSettings settings;

  const CalibrationSideLine({
    super.key,
    required this.exercise,
    required this.side,
    required this.settings,
  });

  @override
  Widget build(BuildContext context) {
    final target =
        settings.mode == CalibrationMode.manual && settings.manualTarget != null
        ? ' (${settings.manualTarget!.toStringAsFixed(0)}°)'
        : '';
    return Text(
      '${tr('Side')}: ${tr(ExerciseSide.activeLabel(exercise, side)!)} · '
      '${tr(_modeLabel(settings.mode))}$target',
      style: Theme.of(context).textTheme.bodySmall,
    );
  }
}

/// Doctor view: choose standard, adaptive or manual targets per exercise and
/// preview the adaptive target computed from the patient's recent history.
class PatientCalibrationCard extends StatelessWidget {
  final String patientId;
  final List<Map<String, dynamic>> history;

  const PatientCalibrationCard({
    super.key,
    required this.patientId,
    required this.history,
  });

  Future<void> _edit(
    BuildContext context,
    String exercise,
    Map<String?, CalibrationSettings> docs,
  ) async {
    final rule = ExerciseRule.forExercise(exercise);
    final sideOnly = PatientCalibration.sideOnly(exercise);
    final manualOnly = PatientCalibration.manualOnly(exercise);
    String? side = sideOnly ? ExerciseSide.left : null;
    CalibrationSettings current() => docs[side] ?? CalibrationSettings.standard;
    double defaultTarget() => sideOnly ? _elbowReference(side) : rule.target;
    // Elbow per-arm settings are manual-only; a stray adaptive doc opens as
    // standard so saving corrects it.
    CalibrationMode allowed(CalibrationMode m) =>
        manualOnly && m == CalibrationMode.adaptive
        ? CalibrationMode.standard
        : m;
    var mode = allowed(current().mode);
    final target = TextEditingController(
      text: (current().manualTarget ?? defaultTarget()).toStringAsFixed(0),
    );
    String? error;
    var saving = false;
    final messenger = ScaffoldMessenger.of(context);
    await showDialog<void>(
      context: context,
      builder: (dialogContext) => StatefulBuilder(
        builder: (dialogContext, setDialogState) => AlertDialog(
          title: Text(tr(getExerciseDisplayName(exercise))),
          content: SizedBox(
            width: 440,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                CalibrationSideSelector(
                  exercise: exercise,
                  side: side,
                  onChanged: saving
                      ? null
                      : (value) => setDialogState(() {
                          side = value;
                          final next = current();
                          mode = allowed(next.mode);
                          target.text = (next.manualTarget ?? defaultTarget())
                              .toStringAsFixed(0);
                          error = null;
                        }),
                ),
                if (manualOnly)
                  Padding(
                    padding: const EdgeInsets.only(bottom: 8),
                    child: Text(
                      tr(
                        'Per-arm manual target only. It overrides a person-specific reference, not a clinical target.',
                      ),
                      style: TextStyle(
                        color: Theme.of(dialogContext).colorScheme.tertiary,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ),
                Wrap(
                  spacing: 8,
                  runSpacing: 8,
                  children: [
                    for (final option in CalibrationMode.values)
                      if (!manualOnly || option != CalibrationMode.adaptive)
                        ChoiceChip(
                          label: Text(tr(_modeLabel(option))),
                          selected: mode == option,
                          onSelected: saving
                              ? null
                              : (_) => setDialogState(() => mode = option),
                        ),
                  ],
                ),
                const SizedBox(height: 12),
                if (mode == CalibrationMode.manual)
                  TextField(
                    controller: target,
                    enabled: !saving,
                    keyboardType: const TextInputType.numberWithOptions(
                      decimal: true,
                    ),
                    decoration: InputDecoration(
                      labelText: tr('Target angle (degrees)'),
                      helperText: sideOnly
                          ? '${tr('Person-specific reference')}: '
                                '${_elbowReference(side).toStringAsFixed(0)}° · '
                                '${tr('Allowed range')}: '
                                '${elbowManualBounds(side ?? ExerciseSide.left).low.ceil()}–'
                                '${elbowManualBounds(side ?? ExerciseSide.left).high.floor()}°'
                          : '${tr('Standard target')}: ${rule.target.toStringAsFixed(0)}°',
                    ),
                  ),
                const SizedBox(height: 8),
                if (!manualOnly)
                  Text(
                    tr(
                      'Adaptive targets start from the patient\'s recent best range and move toward the standard target in small steps. They never exceed the standard target.',
                    ),
                    style: Theme.of(dialogContext).textTheme.bodySmall,
                  ),
                if (error != null)
                  Padding(
                    padding: const EdgeInsets.only(top: 8),
                    child: Text(
                      error!,
                      style: TextStyle(
                        color: Theme.of(dialogContext).colorScheme.error,
                      ),
                    ),
                  ),
              ],
            ),
          ),
          actions: [
            TextButton(
              onPressed: saving ? null : () => Navigator.pop(dialogContext),
              child: Text(tr('Cancel')),
            ),
            FilledButton(
              onPressed: saving
                  ? null
                  : () async {
                      double? manual;
                      if (mode == CalibrationMode.manual) {
                        manual = double.tryParse(target.text.trim());
                        final bounds = sideOnly
                            ? elbowManualBounds(side ?? ExerciseSide.left)
                            : null;
                        final valid =
                            manual != null &&
                            (bounds != null
                                ? manual >= bounds.low && manual <= bounds.high
                                : rule.increasing
                                ? manual > rule.enter && manual <= rule.target
                                : manual >= rule.target && manual < rule.enter);
                        if (!valid) {
                          setDialogState(
                            () => error = sideOnly
                                ? tr('Enter a target within the allowed range.')
                                : tr(
                                    'Enter a target between the start angle and the standard target.',
                                  ),
                          );
                          return;
                        }
                      }
                      setDialogState(() {
                        saving = true;
                        error = null;
                      });
                      try {
                        await PatientCalibration.saveSettings(
                          patientId: patientId,
                          exercise: exercise,
                          mode: mode,
                          manualTarget: manual,
                          side: side,
                        );
                        if (dialogContext.mounted) Navigator.pop(dialogContext);
                        messenger.showSnackBar(
                          SnackBar(content: Text(tr('Calibration saved.'))),
                        );
                      } catch (e) {
                        setDialogState(() {
                          saving = false;
                          error = firebaseErrorMessage(e);
                        });
                      }
                    },
              child: Text(tr('Save')),
            ),
          ],
        ),
      ),
    );
    target.dispose();
  }

  @override
  Widget build(BuildContext context) {
    AppLocaleScope.of(context);
    final exercises = kAllExercises
        .map((e) => normalizeExerciseId(e.id))
        .where(
          (id) =>
              PatientCalibration.supports(id) || id == kElbowFlexionExtension,
        )
        .toSet()
        .toList();
    return StreamBuilder<QuerySnapshot<Map<String, dynamic>>>(
      stream: LocalTestConfig.database
          .collection('users')
          .doc(patientId)
          .collection('calibrations')
          .snapshots(),
      builder: (context, snapshot) {
        final grouped = groupCalibrationDocs({
          for (final doc in snapshot.data?.docs ?? const [])
            doc.id: CalibrationSettings.fromMap(doc.data()),
        });
        return Card(
          child: Padding(
            padding: const EdgeInsets.all(16),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  tr('Movement calibration'),
                  style: const TextStyle(
                    fontSize: 18,
                    fontWeight: FontWeight.w800,
                  ),
                ),
                if (snapshot.hasError)
                  Padding(
                    padding: const EdgeInsets.only(top: 8),
                    child: Text(firebaseErrorMessage(snapshot.error)),
                  ),
                for (final exercise in exercises)
                  Builder(
                    builder: (context) {
                      final docs = grouped[exercise] ?? const {};
                      final setting =
                          docs[null] ?? CalibrationSettings.standard;
                      final sideOnly = PatientCalibration.sideOnly(exercise);
                      final result = sideOnly
                          ? null
                          : PatientCalibration.compute(
                              exercise: exercise,
                              settings: setting,
                              history: history,
                              now: DateTime.now(),
                            );
                      final detail = result == null
                          ? ''
                          : result.status == 'insufficient_history'
                          ? tr(
                              'Not enough recent sessions yet; standard target in use.',
                            )
                          : '${tr(result.personalised ? 'Personalised target' : 'Standard target')}: ${result.target.toStringAsFixed(0)}° (${tr('Standard target')}: ${result.standardTarget.toStringAsFixed(0)}°)';
                      return ListTile(
                        contentPadding: EdgeInsets.zero,
                        title: Text(tr(getExerciseDisplayName(exercise))),
                        subtitle: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              sideOnly
                                  ? tr('Person-specific reference for each arm')
                                  : '${tr(_modeLabel(setting.mode))}\n$detail',
                            ),
                            for (final sideKey in const [
                              ExerciseSide.left,
                              ExerciseSide.right,
                            ])
                              if (docs[sideKey] != null)
                                CalibrationSideLine(
                                  exercise: exercise,
                                  side: sideKey,
                                  settings: docs[sideKey]!,
                                ),
                          ],
                        ),
                        isThreeLine: true,
                        trailing: TextButton.icon(
                          icon: const Icon(Icons.tune),
                          label: Text(tr('Edit')),
                          onPressed: () => _edit(context, exercise, docs),
                        ),
                      );
                    },
                  ),
              ],
            ),
          ),
        );
      },
    );
  }
}
