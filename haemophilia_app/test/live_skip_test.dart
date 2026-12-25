import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:haemophilia_app/screens/assessment/live_assessment_screen.dart';
import 'package:haemophilia_app/screens/patient/assigned_assessment_screen.dart';
import 'package:haemophilia_app/utils/app_localizations.dart';
import 'package:haemophilia_app/utils/exercise_skip.dart';

List<Map<String, dynamic>> progress(List<String> statuses) => [
  for (final s in statuses) {'status': s},
];

void main() {
  tearDown(() => AppLocaleService.currentLocale.value = 'en');

  group('skipAdvanceTarget', () {
    test('skipping the middle exercise goes to the next one', () {
      final p = progress(['completed', 'skipped', 'pending']);
      expect(skipAdvanceTarget(p, 1), 2);
    });

    test('skipping the last exercise finishes the session', () {
      final p = progress(['completed', 'completed', 'skipped']);
      expect(skipAdvanceTarget(p, 2), isNull);
    });

    test('jumps over later exercises that are already skipped', () {
      final p = progress(['in_progress', 'skipped', 'skipped', 'pending']);
      expect(skipAdvanceTarget(p, 0), 3);
      expect(skipAdvanceTarget(progress(['completed', 'skipped']), 0), isNull);
    });

    test('with no skipped entries the result is current + 1', () {
      final p = progress(['completed', 'in_progress', 'pending', 'pending']);
      expect(skipAdvanceTarget(p, 0), 1);
      expect(skipAdvanceTarget(p, 1), 2);
      expect(skipAdvanceTarget(p, 2), 3);
      expect(skipAdvanceTarget(p, 3), isNull);
    });
  });

  group('resumeIndex', () {
    test('skips completed and skipped entries', () {
      final p = progress(['completed', 'skipped', 'completed', 'pending']);
      expect(resumeIndex(p, 0), 3);
      expect(resumeIndex(p, 1), 3);
    });

    test('without finished entries it stays where it is', () {
      final p = progress(['in_progress', 'pending', 'pending']);
      expect(resumeIndex(p, 0), 0);
      expect(resumeIndex(p, 2), 2);
    });

    test('never goes past the last entry', () {
      expect(resumeIndex(progress(['completed', 'skipped']), 0), 1);
    });

    test('matches the previous completed-only loop when nothing is skipped', () {
      final p = progress(['completed', 'completed', 'in_progress']);
      var legacy = 0;
      while (legacy < p.length - 1 && p[legacy]['status'] == 'completed') {
        legacy++;
      }
      expect(resumeIndex(p, 0), legacy);
    });
  });

  group('skippedReasonOf', () {
    test('only skipped entries have a reason; unknown codes read as other', () {
      expect(skippedReasonOf({'status': 'completed'}), isNull);
      expect(
        skippedReasonOf({'status': 'skipped', 'skipReason': 'pain'}),
        'pain',
      );
      expect(skippedReasonOf({'status': 'skipped'}), SkipReason.other);
    });
  });

  group('SkippedExerciseLine', () {
    Future<void> pump(WidgetTester tester, String reason) =>
        tester.pumpWidget(
          MaterialApp(
            home: Scaffold(body: SkippedExerciseLine(reason: reason)),
          ),
        );

    testWidgets('english', (tester) async {
      await pump(tester, SkipReason.pain);
      expect(find.text('Skipped · Pain'), findsOneWidget);
      expect(find.byIcon(Icons.skip_next_rounded), findsOneWidget);
    });

    testWidgets('hindi', (tester) async {
      AppLocaleService.currentLocale.value = 'hi';
      await pump(tester, SkipReason.fatigue);
      final expected =
          '${tr('Skipped')} · ${tr(SkipReason.label(SkipReason.fatigue))}';
      expect(expected, isNot('Skipped · Too tired'));
      expect(find.text(expected), findsOneWidget);
    });
  });
}
