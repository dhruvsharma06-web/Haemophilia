import 'package:flutter/material.dart';

import '../utils/app_localizations.dart';
import '../utils/exercise_skip.dart';
import '../utils/exercise_utils.dart';

/// "2 skipped", or '' when nothing was skipped.
String skippedCountLabel(Object? entries) {
  final count = skippedExercises(entries).length;
  return count == 0 ? '' : '$count ${tr('skipped')}';
}

/// Lists the exercises a patient skipped and why, for the doctor's report.
/// Renders nothing when no exercise was skipped.
class SkippedExercisesSection extends StatelessWidget {
  final Object? entries;

  const SkippedExercisesSection({super.key, required this.entries});

  @override
  Widget build(BuildContext context) {
    AppLocaleScope.of(context);
    final skips = skippedExercises(entries);
    if (skips.isEmpty) return const SizedBox.shrink();
    final theme = Theme.of(context);
    return Card(
      margin: EdgeInsets.zero,
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              tr('Skipped exercises'),
              style: theme.textTheme.titleMedium?.copyWith(
                fontWeight: FontWeight.w700,
              ),
            ),
            for (final skip in skips) ...[
              const SizedBox(height: 12),
              _SkipRow(skip: skip),
            ],
          ],
        ),
      ),
    );
  }
}

class _SkipRow extends StatelessWidget {
  final SkippedExercise skip;

  const _SkipRow({required this.skip});

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final warn = SkipReason.needsSafetyMessage(skip.reason);
    final note = skip.note?.trim() ?? '';
    return Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Icon(
          warn ? Icons.warning_amber_rounded : Icons.skip_next_rounded,
          size: 20,
          color: warn ? theme.colorScheme.error : null,
        ),
        const SizedBox(width: 10),
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                tr(getExerciseDisplayName(skip.exercise)),
                style: const TextStyle(fontWeight: FontWeight.w700),
              ),
              Text(tr(SkipReason.label(skip.reason))),
              if (note.isNotEmpty) Text('${tr('Note')}: $note'),
              if (skip.completedCorrectReps > 0)
                Text(
                  '${tr('Correct reps before skipping')}: '
                  '${skip.completedCorrectReps}/${skip.targetCorrectReps}',
                  style: theme.textTheme.bodySmall,
                ),
            ],
          ),
        ),
      ],
    );
  }
}
