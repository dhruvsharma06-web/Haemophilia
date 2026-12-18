import 'package:flutter_test/flutter_test.dart';
import 'package:haemophilia_app/utils/app_localizations.dart';
import 'package:haemophilia_app/utils/exercise_skip.dart';

void main() {
  tearDown(() => AppLocaleService.currentLocale.value = 'en');

  test('eight reasons, each with an English label and Hindi translation', () {
    expect(SkipReason.all, hasLength(8));
    AppLocaleService.currentLocale.value = 'hi';
    for (final code in SkipReason.all) {
      final label = SkipReason.label(code);
      expect(tr(label), isNot(label), reason: code);
    }
    expect(SkipReason.label('nonsense'), 'Other reason');
  });

  test('safety message only for pain and possible bleed', () {
    expect(
      SkipReason.all.where(SkipReason.needsSafetyMessage),
      [SkipReason.pain, SkipReason.swellingOrBleed],
    );
  });

  test('note kept only for Other, trimmed and capped', () {
    expect(SkipDecision(SkipReason.pain, 'hurts').note, isNull);
    expect(SkipDecision(SkipReason.other, '  ').note, isNull);
    expect(SkipDecision(SkipReason.other, ' no chair ').note, 'no chair');
    expect(SkipDecision(SkipReason.other, 'x' * 500).note!.length, 200);
    final unknown = SkipDecision('made_up', 'text');
    expect(unknown.reason, SkipReason.other);
    expect(unknown.note, 'text');
  });

  test('markExerciseSkipped keeps reps and replaces an old note', () {
    final entry = {
      'exercise': 'heel_slide',
      'status': 'in_progress',
      'completedCorrectReps': 3,
      'completedTotalReps': 5,
      'skipNote': 'old',
    };
    final pain = markExerciseSkipped(entry, SkipDecision(SkipReason.pain));
    expect(pain['status'], 'skipped');
    expect(pain['skipReason'], 'pain');
    expect(pain.containsKey('skipNote'), isFalse);
    expect(pain['completedCorrectReps'], 3);
    expect(entry['status'], 'in_progress', reason: 'input not mutated');
    final other = markExerciseSkipped(
      entry,
      SkipDecision(SkipReason.other, 'no chair'),
    );
    expect(other['skipNote'], 'no chair');
  });

  test('finished statuses and next unfinished index', () {
    expect(isExerciseFinished('completed'), isTrue);
    expect(isExerciseFinished('skipped'), isTrue);
    expect(isExerciseFinished('in_progress'), isFalse);
    expect(isExerciseFinished(null), isFalse);
    final progress = [
      {'status': 'completed'},
      {'status': 'skipped'},
      {'status': 'pending'},
      {'status': 'skipped'},
    ];
    expect(nextUnfinishedIndex(progress, 0), 2);
    expect(nextUnfinishedIndex(progress, 3), isNull);
    expect(nextUnfinishedIndex(const [], 0), isNull);
  });

  test('skippedExercises reads session and assignment lists', () {
    final list = skippedExercises([
      {'exercise': 'squat', 'status': 'completed'},
      {
        'exercise': 'heel_slide',
        'status': 'skipped',
        'skipReason': 'swelling_or_bleed',
        'targetCorrectReps': 10,
        'completedCorrectReps': '2',
      },
      {'exercise': 'slr', 'status': 'skipped', 'skipReason': 'bogus'},
      'not a map',
    ]);
    expect(list, hasLength(2));
    expect(list.first.exercise, 'heel_slide');
    expect(list.first.reason, SkipReason.swellingOrBleed);
    expect(list.first.targetCorrectReps, 10);
    expect(list.first.completedCorrectReps, 2);
    expect(list.last.reason, SkipReason.other);
    expect(skippedExercises(null), isEmpty);
    expect(skippedExercises({'a': 1}), isEmpty);
  });
}
