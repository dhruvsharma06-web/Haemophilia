// Camera setup instructions in the How to perform dialog.
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:haemophilia_app/utils/app_localizations.dart';
import 'package:haemophilia_app/utils/exercise_utils.dart';
import 'package:haemophilia_app/widgets/exercise_demo/camera_setup.dart';
import 'package:haemophilia_app/widgets/exercise_demo/exercise_demo_dialog.dart';

List<String> _strings(CameraSetup s) => [
  s.position,
  s.view,
  s.distance,
  s.phoneHeight,
  s.visible,
];

void main() {
  tearDown(() => AppLocaleService.currentLocale.value = 'en');

  test('every catalogue exercise has a camera setup', () {
    for (final exercise in kAllExercises) {
      expect(
        CameraSetup.forExercise(exercise.id),
        isNotNull,
        reason: exercise.id,
      );
    }
    expect(CameraSetup.forExercise(kAssistedElbowFlexion), isNotNull);
    expect(CameraSetup.forExercise('unknown_exercise'), isNull);
  });

  test('views follow what each engine tracks', () {
    String view(String id) => CameraSetup.forExercise(id)!.view;
    for (final id in [
      kAssistedShoulderFlexion,
      kShoulderRotation,
      kAssistedElbowFlexionV5,
    ]) {
      expect(view(id), startsWith('Front view'), reason: id);
    }
    expect(view(kElbowFlexionExtension), startsWith('Front oblique view'));
    for (final id in [
      kHeelSlide,
      kMiniSquat,
      kSeatedKneeExtension,
      kStraightLegRaise,
      kTerminalKneeExtension,
      kSquat,
    ]) {
      expect(view(id), startsWith('Side view'), reason: id);
    }
    // Squats check head and shoulders as well as legs.
    expect(
      CameraSetup.forExercise(kSquat)!.visible,
      'Your whole body, head to feet',
    );
  });

  test('assigned side adds which limb faces the camera', () {
    expect(
      CameraSetup.sideLine(kHeelSlide, 'left'),
      'Turn so your left leg is nearer the camera.',
    );
    expect(
      CameraSetup.sideLine(kElbowFlexionExtension, 'right'),
      'Turn so your right arm is nearer the camera.',
    );
    expect(CameraSetup.sideLine(kHeelSlide, null), isNull);
    expect(CameraSetup.sideLine(kSquat, 'left'), isNull);
  });

  test('every camera setup string has Hindi', () {
    AppLocaleService.currentLocale.value = 'hi';
    final keys = <String>{
      'Camera setup',
      'Position',
      'Camera view',
      'Distance from camera',
      'Phone height',
      'Keep visible',
      'Side',
      ...CameraSetup.generalTips,
      for (final e in [...kAllExercises.map((e) => e.id)])
        ..._strings(CameraSetup.forExercise(e)!),
      for (final side in ['left', 'right']) ...[
        CameraSetup.sideLine(kHeelSlide, side)!,
        CameraSetup.sideLine(kElbowFlexionExtension, side)!,
      ],
    };
    for (final key in keys) {
      expect(tr(key), isNot(key), reason: key);
    }
  });

  for (final language in ['en', 'hi']) {
    testWidgets('dialog shows camera setup and fits 320 px ($language)', (
      tester,
    ) async {
      AppLocaleService.currentLocale.value = language;
      tester.view.physicalSize = const Size(320, 640);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      await tester.pumpWidget(
        MaterialApp(
          builder: (context, child) => MediaQuery(
            data: MediaQuery.of(context)
                .copyWith(textScaler: const TextScaler.linear(1.4)),
            child: child!,
          ),
          home: Scaffold(
            body: Builder(
              builder: (context) => TextButton(
                onPressed: () => showExerciseDemoDialog(
                  context,
                  exerciseName: kHeelSlide,
                  side: 'left',
                ),
                child: const Text('Open'),
              ),
            ),
          ),
        ),
      );
      await tester.tap(find.text('Open'));
      await tester.pump(const Duration(milliseconds: 400));
      expect(find.byKey(const ValueKey('camera-setup')), findsOneWidget);
      final card = find.byKey(const ValueKey('camera-setup'));
      for (final text in [
        tr('Camera setup'),
        tr('About 2–2.5 m (7–8 ft)'),
        tr('Turn so your left leg is nearer the camera.'),
      ]) {
        expect(
          find.descendant(
            of: card,
            matching: find.textContaining(text, findRichText: true),
          ),
          findsOneWidget,
          reason: text,
        );
      }
      expect(tester.takeException(), isNull);
    });
  }

  testWidgets('every exercise renders the card without overflow', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(320, 640);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    for (final exercise in kAllExercises) {
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: SingleChildScrollView(
              child: CameraSetupCard(exercise: exercise.id, side: 'right'),
            ),
          ),
        ),
      );
      expect(tester.takeException(), isNull, reason: exercise.id);
    }
  });
}
