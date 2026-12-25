// Skipping an assigned exercise the patient cannot perform.
//
// A skip is stored on the exercise's progress entry, which is copied into
// `exerciseAssignments/{patient}.exerciseProgress` and
// `assessmentSessions/{session}.exercises`:
//   status: 'skipped', skipReason: <code>, skipNote: <text, Other only>,
//   skippedAt: <Timestamp, added by the live screen>.
// The session still ends as `completed`; the report lists skipped exercises.

/// Reason codes are stored; labels are English keys translated with tr().
class SkipReason {
  static const pain = 'pain';
  static const swellingOrBleed = 'swelling_or_bleed';
  static const fatigue = 'fatigue';
  static const stiffness = 'stiffness';
  static const equipment = 'equipment_unavailable';
  static const camera = 'camera_tracking';
  static const space = 'no_space';
  static const other = 'other';

  static const all = [
    pain,
    swellingOrBleed,
    fatigue,
    stiffness,
    equipment,
    camera,
    space,
    other,
  ];

  /// Longest note kept for the Other reason.
  static const maxNoteLength = 200;

  /// English label (translate with tr()). Unknown codes read as Other.
  static String label(String? code) => switch (code) {
    pain => 'Pain',
    swellingOrBleed => 'Swelling or possible bleed',
    fatigue => 'Too tired',
    stiffness => 'Stiff or limited movement',
    equipment => 'Equipment not available',
    camera => 'Camera cannot track me',
    space => 'Not enough space',
    _ => 'Other reason',
  };

  /// Reasons that show the safety message before the skip is saved.
  static bool needsSafetyMessage(String? code) =>
      code == pain || code == swellingOrBleed;

  /// The note is kept only for Other, trimmed and capped.
  static String? cleanNote(String? reason, String? note) {
    if (reason != other) return null;
    final text = (note ?? '').trim();
    if (text.isEmpty) return null;
    return text.length > maxNoteLength
        ? text.substring(0, maxNoteLength)
        : text;
  }
}

const kSkippedStatus = 'skipped';

/// The patient's choice from the skip dialog.
class SkipDecision {
  final String reason;
  final String? note;
  SkipDecision(String reason, [String? note])
    : reason = SkipReason.all.contains(reason) ? reason : SkipReason.other,
      note = SkipReason.cleanNote(
        SkipReason.all.contains(reason) ? reason : SkipReason.other,
        note,
      );
}

/// Copy of a progress entry marked skipped. Reps already recorded for the
/// exercise are kept. The caller adds `skippedAt`.
Map<String, dynamic> markExerciseSkipped(
  Map<String, dynamic> progress,
  SkipDecision decision,
) => {
  ...progress,
  'status': kSkippedStatus,
  'skipReason': decision.reason,
  if (decision.note != null) 'skipNote': decision.note,
}..removeWhere((key, _) => key == 'skipNote' && decision.note == null);

/// True once an exercise needs no more work in this session.
bool isExerciseFinished(Object? status) =>
    status == 'completed' || status == kSkippedStatus;

/// One skipped exercise as shown on a report.
class SkippedExercise {
  final String exercise;
  final String reason;
  final String? note;
  final int targetCorrectReps;
  final int completedCorrectReps;
  const SkippedExercise({
    required this.exercise,
    required this.reason,
    this.note,
    this.targetCorrectReps = 0,
    this.completedCorrectReps = 0,
  });
}

/// Skipped entries from a session's `exercises` or an assignment's
/// `exerciseProgress` list. Anything else yields an empty list.
List<SkippedExercise> skippedExercises(Object? entries) {
  if (entries is! List) return const [];
  int count(Object? value) => value is num
      ? value.toInt()
      : int.tryParse(value?.toString() ?? '') ?? 0;
  return [
    for (final entry in entries)
      if (entry is Map && entry['status'] == kSkippedStatus)
        SkippedExercise(
          exercise: entry['exercise']?.toString() ?? '',
          reason: SkipReason.all.contains(entry['skipReason'])
              ? entry['skipReason'] as String
              : SkipReason.other,
          note: entry['skipNote']?.toString(),
          targetCorrectReps: count(entry['targetCorrectReps']),
          completedCorrectReps: count(entry['completedCorrectReps']),
        ),
  ];
}

/// Index of the first exercise at or after [from] that is neither completed
/// nor skipped, or null when every remaining exercise is finished.
int? nextUnfinishedIndex(List<Map<String, dynamic>> progress, int from) {
  for (var i = from < 0 ? 0 : from; i < progress.length; i++) {
    if (!isExerciseFinished(progress[i]['status'])) return i;
  }
  return null;
}
