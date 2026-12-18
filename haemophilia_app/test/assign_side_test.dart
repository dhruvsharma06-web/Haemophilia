import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:haemophilia_app/screens/doctor/assign_exercises_screen.dart';
import 'package:haemophilia_app/utils/app_localizations.dart';
import 'package:haemophilia_app/utils/exercise_utils.dart';
import 'package:haemophilia_app/widgets/exercise_side_selector.dart';

void main() {
  setUp(() => AppLocaleService.currentLocale.value = 'en');
  tearDown(() => AppLocaleService.currentLocale.value = 'en');

  Map<String, bool> selectedOnly(List<String> ids) => {
    for (final e in kAllExercises) e.id: ids.contains(e.id),
  };

  group('buildAssignedExerciseEntries', () {
    test('no sides keeps exactly the previous keys', () {
      final entries = buildAssignedExerciseEntries(
        selected: selectedOnly([kElbowFlexionExtension, kSquat]),
        targets: {kElbowFlexionExtension: 10, kSquat: 8},
        sides: {},
      );
      expect(entries, hasLength(2));
      for (final e in entries) {
        expect(
          e.keys.toSet(),
          {'exercise', 'name', 'targetCorrectReps', 'order'},
        );
      }
      expect(entries.map((e) => e['order']), [1, 2]);
    });

    test('left side is written for a supported exercise', () {
      final entries = buildAssignedExerciseEntries(
        selected: selectedOnly([kElbowFlexionExtension]),
        targets: {kElbowFlexionExtension: 10},
        sides: {kElbowFlexionExtension: 'left'},
      );
      expect(entries.single['side'], 'left');
    });

    test('default null side is not written', () {
      final entries = buildAssignedExerciseEntries(
        selected: selectedOnly([kHeelSlide]),
        targets: {kHeelSlide: 10},
        sides: {kHeelSlide: null},
      );
      expect(entries.single.containsKey('side'), isFalse);
    });

    test('side on an unsupported exercise is not written', () {
      final entries = buildAssignedExerciseEntries(
        selected: selectedOnly([kSquat]),
        targets: {kSquat: 10},
        sides: {kSquat: 'left'},
      );
      expect(entries.single.containsKey('side'), isFalse);
    });

    test('invalid side values are not written', () {
      for (final bad in ['Left', 'both']) {
        final entries = buildAssignedExerciseEntries(
          selected: selectedOnly([kElbowFlexionExtension]),
          targets: {kElbowFlexionExtension: 10},
          sides: {kElbowFlexionExtension: bad},
        );
        expect(entries.single.containsKey('side'), isFalse, reason: bad);
      }
    });

    test('deselected exercise keeps no entry even with a stored side', () {
      final entries = buildAssignedExerciseEntries(
        selected: selectedOnly([]),
        targets: {kHeelSlide: 10},
        sides: {kHeelSlide: 'right'},
      );
      expect(entries, isEmpty);
    });
  });

  group('sidesFromExercises', () {
    test('restores right for heel slide and ignores unknown values', () {
      final sides = sidesFromExercises([
        {'exercise': kHeelSlide, 'side': 'right'},
        {'exercise': kElbowFlexionExtension, 'side': 'upside'},
        {'exercise': kSquat, 'side': 'left'},
        {'exercise': kAssistedElbowFlexionV5},
      ]);
      expect(sides[kHeelSlide], 'right');
      expect(sides[kElbowFlexionExtension], isNull);
      expect(sides[kSquat], isNull);
      expect(sides[kAssistedElbowFlexionV5], isNull);
    });
  });

  group('ExerciseSideSelector', () {
    for (final language in ['en', 'hi']) {
      for (final exercise in [
        kElbowFlexionExtension,
        kAssistedElbowFlexionV5,
        kHeelSlide,
      ]) {
        testWidgets('fits 320px at 1.4x in $language for $exercise', (
          tester,
        ) async {
          tester.view.physicalSize = const Size(320, 780);
          tester.view.devicePixelRatio = 1;
          addTearDown(tester.view.resetPhysicalSize);
          addTearDown(tester.view.resetDevicePixelRatio);
          AppLocaleService.currentLocale.value = language;
          String? changed;
          await tester.pumpWidget(
            MaterialApp(
              builder: (context, child) => MediaQuery(
                data: MediaQuery.of(
                  context,
                ).copyWith(textScaler: const TextScaler.linear(1.4)),
                child: child!,
              ),
              home: Scaffold(
                body: SingleChildScrollView(
                  child: Padding(
                    padding: const EdgeInsets.all(16),
                    child: ExerciseSideSelector(
                      exercise: exercise,
                      value: null,
                      onChanged: (v) => changed = v,
                    ),
                  ),
                ),
              ),
            ),
          );
          expect(tester.takeException(), isNull);
          expect(find.byType(ChoiceChip), findsNWidgets(3));
          await tester.tap(find.byKey(const ValueKey('side-left')));
          await tester.pump();
          expect(changed, 'left');
        });
      }
    }

    testWidgets('renders no chips for squat', (tester) async {
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: ExerciseSideSelector(
              exercise: kSquat,
              value: null,
              onChanged: (_) {},
            ),
          ),
        ),
      );
      expect(find.byType(ChoiceChip), findsNothing);
    });
  });
}
