import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:haemophilia_app/utils/app_localizations.dart';
import 'package:haemophilia_app/widgets/skipped_exercises_section.dart';

Map<String, dynamic> _skip(
  String reason, {
  String? note,
  int done = 0,
  int target = 10,
  String exercise = 'knee_flexion',
}) => {
  'exercise': exercise,
  'status': 'skipped',
  'skipReason': reason,
  'skipNote': ?note,
  'targetCorrectReps': target,
  'completedCorrectReps': done,
};

Future<void> _pump(
  WidgetTester tester,
  Object? entries, {
  double scale = 1.0,
  Size size = const Size(320, 640),
}) async {
  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = 1.0;
  addTearDown(tester.view.reset);
  await tester.pumpWidget(
    MaterialApp(
      home: MediaQuery(
        data: MediaQueryData(size: size, textScaler: TextScaler.linear(scale)),
        child: Scaffold(
          body: SingleChildScrollView(
            child: SkippedExercisesSection(entries: entries),
          ),
        ),
      ),
    ),
  );
}

void main() {
  setUp(() => AppLocaleService.currentLocale.value = 'en');
  tearDown(() => AppLocaleService.currentLocale.value = 'en');

  testWidgets('renders nothing for null or when nothing was skipped', (
    tester,
  ) async {
    await _pump(tester, null);
    expect(find.byType(Card), findsNothing);
    await _pump(tester, [
      {'exercise': 'knee_flexion', 'status': 'completed'},
    ]);
    expect(find.byType(Card), findsNothing);
    await _pump(tester, 'garbage');
    expect(find.byType(Card), findsNothing);
  });

  for (final lang in ['en', 'hi']) {
    testWidgets('shows name, reason and note in $lang', (tester) async {
      AppLocaleService.currentLocale.value = lang;
      await _pump(tester, [_skip('other', note: 'Shoulder hurts today')]);
      expect(find.text(tr('Skipped exercises')), findsOneWidget);
      expect(find.text(tr('Other reason')), findsOneWidget);
      expect(find.text('${tr('Note')}: Shoulder hurts today'), findsOneWidget);
      if (lang == 'hi') {
        expect(tr('Skipped exercises'), isNot('Skipped exercises'));
      }
    });
  }

  testWidgets('warning icon only for pain and swelling', (tester) async {
    await _pump(tester, [_skip('fatigue'), _skip('no_space')]);
    expect(find.byIcon(Icons.warning_amber_rounded), findsNothing);
    await _pump(tester, [_skip('pain'), _skip('fatigue')]);
    expect(find.byIcon(Icons.warning_amber_rounded), findsOneWidget);
    await _pump(tester, [_skip('swelling_or_bleed')]);
    expect(find.byIcon(Icons.warning_amber_rounded), findsOneWidget);
  });

  testWidgets('correct reps line only when above zero', (tester) async {
    await _pump(tester, [_skip('pain', done: 0)]);
    expect(find.textContaining('Correct reps before skipping'), findsNothing);
    await _pump(tester, [_skip('pain', done: 2)]);
    expect(find.text('Correct reps before skipping: 2/10'), findsOneWidget);
  });

  testWidgets('skippedCountLabel', (tester) async {
    expect(skippedCountLabel(null), '');
    expect(
      skippedCountLabel(
        [_skip('pain')].map((e) => {...e, 'status': 'completed'}).toList(),
      ),
      '',
    );
    expect(skippedCountLabel([_skip('pain'), _skip('other')]), '2 skipped');
    AppLocaleService.currentLocale.value = 'hi';
    expect(skippedCountLabel([_skip('pain')]), '1 ${tr('skipped')}');
  });

  for (final lang in ['en', 'hi']) {
    testWidgets('no overflow at 320x640, 1.4x text in $lang', (tester) async {
      AppLocaleService.currentLocale.value = lang;
      final note = List.filled(200, 'x').join();
      await _pump(tester, [
        _skip('swelling_or_bleed', done: 3),
        _skip('other', note: note, exercise: 'shoulder_rotation'),
        _skip('camera_tracking', done: 1, exercise: 'elbow_flexion'),
      ], scale: 1.4);
      expect(tester.takeException(), isNull);
    });
  }
}
