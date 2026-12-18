import 'package:flutter/material.dart';

import '../utils/app_localizations.dart';
import '../utils/exercise_skip.dart';
import '../utils/exercise_utils.dart';

/// Asks the patient why they cannot perform [exerciseName]. Returns null when
/// the dialog is cancelled or dismissed.
Future<SkipDecision?> showSkipExerciseDialog(
  BuildContext context, {
  required String exerciseName,
}) {
  return showDialog<SkipDecision>(
    context: context,
    builder: (_) => _SkipExerciseDialog(exerciseName: exerciseName),
  );
}

class _SkipExerciseDialog extends StatefulWidget {
  final String exerciseName;
  const _SkipExerciseDialog({required this.exerciseName});

  @override
  State<_SkipExerciseDialog> createState() => _SkipExerciseDialogState();
}

class _SkipExerciseDialogState extends State<_SkipExerciseDialog> {
  String? _reason;
  final _noteController = TextEditingController();

  @override
  void dispose() {
    _noteController.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    AppLocaleScope.of(context);
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final reason = _reason;

    return AlertDialog(
      title: Text(tr('Skip exercise')),
      scrollable: true,
      content: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            tr(getExerciseDisplayName(widget.exerciseName)),
            style: theme.textTheme.titleSmall,
          ),
          const SizedBox(height: 12),
          Text(tr('Why are you skipping this exercise?')),
          const SizedBox(height: 12),
          DropdownButtonFormField<String>(
            key: const ValueKey('skip-reason'),
            initialValue: reason,
            isExpanded: true,
            hint: Text(tr('Choose a reason')),
            items: [
              for (final code in SkipReason.all)
                DropdownMenuItem<String>(
                  value: code,
                  child: Text(
                    tr(SkipReason.label(code)),
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
            ],
            onChanged: (value) => setState(() => _reason = value),
          ),
          if (reason == SkipReason.other) ...[
            const SizedBox(height: 12),
            TextField(
              key: const ValueKey('skip-note'),
              controller: _noteController,
              maxLength: SkipReason.maxNoteLength,
              maxLines: 3,
              decoration: InputDecoration(
                labelText: tr('Add a short note (optional)'),
                border: const OutlineInputBorder(),
              ),
            ),
          ],
          if (SkipReason.needsSafetyMessage(reason)) ...[
            const SizedBox(height: 12),
            Container(
              key: const ValueKey('skip-safety'),
              padding: const EdgeInsets.all(12),
              decoration: BoxDecoration(
                color: scheme.errorContainer,
                borderRadius: BorderRadius.circular(8),
              ),
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Icon(
                    Icons.warning_amber_rounded,
                    color: scheme.onErrorContainer,
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      tr(
                        'Stop this exercise and rest. If the pain or swelling continues, or you think you may have a bleed, contact your doctor or haemophilia centre.',
                      ),
                      style: TextStyle(color: scheme.onErrorContainer),
                    ),
                  ),
                ],
              ),
            ),
          ],
        ],
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: Text(tr('Cancel')),
        ),
        FilledButton(
          key: const ValueKey('skip-confirm'),
          onPressed: reason == null
              ? null
              : () =>
                    Navigator.of(context)
                        .pop(SkipDecision(reason, _noteController.text)),
          child: Text(tr('Skip exercise')),
        ),
      ],
    );
  }
}
