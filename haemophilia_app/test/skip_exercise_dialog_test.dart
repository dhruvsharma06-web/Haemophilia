import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:haemophilia_app/utils/app_localizations.dart';
import 'package:haemophilia_app/utils/exercise_skip.dart';
import 'package:haemophilia_app/widgets/skip_exercise_dialog.dart';

const _safety =
    'Stop this exercise and rest. If the pain or swelling continues, or you think you may have a bleed, contact your doctor or haemophilia centre.';

Future<void> _open(
  WidgetTester tester,
  void Function(Future<SkipDecision?>) onFuture, {
  double scale = 1.0,
}) async {
  await tester.pumpWidget(
    MaterialApp(
      home: MediaQuery(
        data: MediaQueryData(
          size: const Size(320, 640),
          textScaler: TextScaler.linear(scale),
        ),
        child: Builder(
          builder: (context) => Scaffold(
            body: TextButton(
              onPressed: () => onFuture(
                showSkipExerciseDialog(context, exerciseName: 'Elbow Flexion'),
              ),
              child: const Text('open'),
            ),
          ),
        ),
      ),
    ),
  );
  await tester.tap(find.text('open'));
  await tester.pumpAndSettle();
}

Future<void> _pick(WidgetTester tester, String code) async {
  await tester.tap(find.byKey(const ValueKey('skip-reason')));
  await tester.pumpAndSettle();
  await tester.tap(find.text(tr(SkipReason.label(code))).last);
  await tester.pumpAndSettle();
}

bool _confirmEnabled(WidgetTester tester) =>
    tester
        .widget<FilledButton>(find.byKey(const ValueKey('skip-confirm')))
        .onPressed !=
    null;

void main() {
  setUp(() => AppLocaleService.currentLocale.value = 'en');
  tearDown(() => AppLocaleService.currentLocale.value = 'en');

  testWidgets('confirm disabled until a reason is picked', (tester) async {
    await _open(tester, (_) {});
    expect(_confirmEnabled(tester), isFalse);
    await _pick(tester, SkipReason.fatigue);
    expect(_confirmEnabled(tester), isTrue);
  });

  testWidgets('safety message for Pain, not for Too tired', (tester) async {
    await _open(tester, (_) {});
    await _pick(tester, SkipReason.pain);
    expect(find.text(_safety), findsOneWidget);
    await _pick(tester, SkipReason.fatigue);
    expect(find.text(_safety), findsNothing);
  });

  testWidgets('Other shows note field and returns trimmed note', (
    tester,
  ) async {
    late Future<SkipDecision?> result;
    await _open(tester, (f) => result = f);
    expect(find.byKey(const ValueKey('skip-note')), findsNothing);
    await _pick(tester, SkipReason.other);
    await tester.enterText(
      find.byKey(const ValueKey('skip-note')),
      '  knee brace on  ',
    );
    await tester.tap(find.byKey(const ValueKey('skip-confirm')));
    await tester.pumpAndSettle();
    final decision = await result;
    expect(decision!.reason, SkipReason.other);
    expect(decision.note, 'knee brace on');
  });

  testWidgets('confirm returns chosen code', (tester) async {
    late Future<SkipDecision?> result;
    await _open(tester, (f) => result = f);
    await _pick(tester, SkipReason.camera);
    await tester.tap(find.byKey(const ValueKey('skip-confirm')));
    await tester.pumpAndSettle();
    final decision = await result;
    expect(decision!.reason, SkipReason.camera);
    expect(decision.note, isNull);
  });

  testWidgets('cancel returns null', (tester) async {
    late Future<SkipDecision?> result;
    await _open(tester, (f) => result = f);
    await _pick(tester, SkipReason.pain);
    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();
    expect(await result, isNull);
  });

  for (final lang in ['en', 'hi']) {
    testWidgets('no overflow at 320x640, 1.4x scale ($lang)', (tester) async {
      AppLocaleService.currentLocale.value = lang;
      await _open(tester, (_) {}, scale: 1.4);
      await _pick(tester, SkipReason.swellingOrBleed);
      expect(find.text(tr(_safety)), findsOneWidget);
      expect(tester.takeException(), isNull);
    });
  }
}
