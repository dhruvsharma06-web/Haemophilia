import 'package:flutter/material.dart';

import '../utils/app_localizations.dart';
import '../utils/exercise_utils.dart';

/// Compact doctor-facing choice of which side an exercise is assigned for.
///
/// Options are the default (null), `left` and `right`. Renders nothing for
/// exercises that have no side option.
class ExerciseSideSelector extends StatelessWidget {
  const ExerciseSideSelector({
    super.key,
    required this.exercise,
    required this.value,
    required this.onChanged,
    this.dark = false,
  });

  final String exercise;
  final String? value;
  final ValueChanged<String?> onChanged;
  final bool dark;

  @override
  Widget build(BuildContext context) {
    if (!ExerciseSide.supports(exercise)) return const SizedBox.shrink();

    final scheme = Theme.of(context).colorScheme;
    final captionColor = dark ? Colors.white70 : Colors.grey.shade700;
    final labelColor = dark ? Colors.white : null;
    final current = ExerciseSide.parse(value, exercise);

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          tr('Side'),
          style: TextStyle(
            fontSize: 12,
            fontWeight: FontWeight.w700,
            color: captionColor,
          ),
        ),
        const SizedBox(height: 6),
        Wrap(
          spacing: 8,
          runSpacing: 4,
          children: [
            for (final option in const <String?>[
              null,
              ExerciseSide.left,
              ExerciseSide.right,
            ])
              ChoiceChip(
                key: ValueKey('side-${option ?? 'default'}'),
                label: Text(
                  tr(ExerciseSide.optionLabel(exercise, option)),
                  style: TextStyle(fontSize: 12, color: labelColor),
                ),
                selected: current == option,
                selectedColor: dark
                    ? scheme.primary.withValues(alpha: 0.5)
                    : scheme.primary.withValues(alpha: 0.18),
                onSelected: (_) => onChanged(option),
              ),
          ],
        ),
      ],
    );
  }
}
