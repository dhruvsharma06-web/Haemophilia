import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:haemophilia_app/screens/assessment/live_assessment_screen.dart';
import 'package:haemophilia_app/utils/wireframe_style.dart'
    show WireframeTracker, wireframeColor;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  List<LiveLandmark> frame(double wristX, {double confidence = .95}) =>
      List.generate(33, (index) {
        if (index == 13) {
          return const LiveLandmark(x: .3, y: .4, z: 0, visibility: .95);
        }
        if (index == 15) {
          return LiveLandmark(x: wristX, y: .5, z: 0, visibility: confidence);
        }
        return LiveLandmark.hidden;
      });

  test('wireframe filters jitter and rejects a single-frame runaway joint', () {
    final tracker = WireframeTracker();
    expect(tracker.update(frame(.4))[15].drawable, isFalse);
    expect(tracker.update(frame(.4))[15].x, .4);
    final smoothed = tracker.update(frame(.41))[15];
    expect(smoothed.x, inExclusiveRange(.4, .41));
    expect(tracker.update(frame(.95))[15].x, smoothed.x);
    expect(tracker.update(frame(.42))[15].x, inExclusiveRange(smoothed.x, .42));
    expect(tracker.update(frame(.63))[15].x, lessThan(.42));
    expect(tracker.update(frame(.64))[15].x, .64);
  });

  test('lost landmarks vanish immediately and reacquire without sweeping', () {
    final tracker = WireframeTracker();
    tracker.update(frame(.4));
    final original = tracker.update(frame(.4))[15];
    final hidden = tracker.update(frame(.9, confidence: .3))[15];
    expect(hidden.drawable, isFalse);
    expect(LiveLandmark.blend(original, hidden, 0).drawable, isFalse);
    expect(tracker.update(frame(.7))[15].drawable, isFalse);
    final reacquired = tracker.update(frame(.71))[15];
    expect(LiveLandmark.blend(hidden, reacquired, 0).x, .71);

    expect(tracker.update([]), isEmpty);
    expect(tracker.update(frame(.4))[15].drawable, isFalse);
    expect(tracker.update(frame(double.nan))[15].drawable, isFalse);
    expect(
      LiveLandmark.fromMap({
        'x': .6,
        'y': .5,
        'z': 0,
        'visibility': .99,
        'presence': .1,
      }).drawable,
      isFalse,
    );
  });

  test(
    'completed rep color holds through ready and clears on tracking loss',
    () {
      final tracker = WireframeTracker();
      String form(
        int ms, {
        String stage = 'READY',
        bool tracking = true,
        String? completed,
      }) => tracker.formForFrame(
        liveForm: 'Adjusting',
        stage: stage,
        tracking: tracking,
        elapsed: Duration(milliseconds: ms),
        completedRepForm: completed,
      );

      expect(wireframeColor(form(0, completed: 'incorrect')), Colors.redAccent);
      expect(wireframeColor(form(500)), Colors.redAccent);
      expect(wireframeColor(form(900)), Colors.amberAccent);
      expect(
        wireframeColor(form(1000, completed: 'correct')),
        Colors.greenAccent,
      );
      expect(wireframeColor(form(1100, stage: 'FLEXING')), Colors.amberAccent);
      expect(
        wireframeColor(form(1200, completed: 'incorrect')),
        Colors.redAccent,
      );
      expect(
        wireframeColor(form(1250, tracking: false)),
        Colors.blueGrey.shade300,
      );
      expect(wireframeColor(form(1300)), Colors.amberAccent);
    },
  );

  test(
    'shared wireframe colors reflect form and invalid joints are hidden',
    () async {
      for (final entry in {
        'correct': Colors.greenAccent,
        'incorrect': Colors.redAccent,
        'adjusting': Colors.amberAccent,
        'waiting': Colors.blueGrey.shade300,
      }.entries) {
        final points = List.generate(
          33,
          (_) => const LiveLandmark(x: 0, y: 0, z: 0, visibility: 0),
        );
        points[11] = const LiveLandmark(x: .2, y: .3, z: 0, visibility: .99);
        points[13] = const LiveLandmark(x: .4, y: .5, z: 0, visibility: .99);
        points[12] = const LiveLandmark(x: .8, y: .3, z: 0, visibility: .1);
        points[14] = const LiveLandmark(
          x: double.nan,
          y: .5,
          z: 0,
          visibility: .99,
        );
        points[16] = const LiveLandmark(x: 1.2, y: .7, z: 0, visibility: .99);
        final landmarks = ValueNotifier(points);
        final form = ValueNotifier(entry.key);
        final recorder = ui.PictureRecorder();
        PosePainter(
          landmarksNotifier: landmarks,
          formNotifier: form,
          isFrontCamera: false,
        ).paint(Canvas(recorder), const Size(100, 200));
        final picture = recorder.endRecording();
        final image = await picture.toImage(100, 200);
        final data = (await image.toByteData(
          format: ui.ImageByteFormat.rawRgba,
        ))!;
        final offset = (60 * 100 + 20) * 4;
        expect(data.getUint8(offset), (entry.value.r * 255).round());
        expect(data.getUint8(offset + 1), (entry.value.g * 255).round());
        expect(data.getUint8(offset + 2), (entry.value.b * 255).round());
        expect(data.getUint8((60 * 100 + 80) * 4 + 3), 0);
        expect(data.getUint8((140 * 100 + 99) * 4 + 3), 0);
        image.dispose();
        picture.dispose();
        landmarks.dispose();
        form.dispose();
      }
    },
  );
  for (final front in [false, true]) {
    test(
      'wireframe maps normalized joints to portrait viewport front=$front',
      () async {
        final points = List.generate(
          33,
          (_) => const LiveLandmark(x: 0, y: 0, z: 0, visibility: 0),
        );
        points[11] = const LiveLandmark(x: .2, y: .3, z: 0, visibility: .99);
        points[13] = const LiveLandmark(x: .4, y: .5, z: 0, visibility: .99);
        final landmarks = ValueNotifier(points);
        final form = ValueNotifier('correct');
        final painter = PosePainter(
          landmarksNotifier: landmarks,
          formNotifier: form,
          isFrontCamera: front,
        );
        final recorder = ui.PictureRecorder();
        painter.paint(Canvas(recorder), const Size(100, 200));
        final picture = recorder.endRecording();
        final image = await picture.toImage(100, 200);
        final data = (await image.toByteData(
          format: ui.ImageByteFormat.rawRgba,
        ))!;
        int alpha(int x, int y) => data.getUint8((y * 100 + x) * 4 + 3);
        expect(alpha(front ? 80 : 20, 60), greaterThan(0));
        expect(alpha(front ? 20 : 80, 60), 0);
        image.dispose();
        picture.dispose();
        landmarks.dispose();
        form.dispose();
      },
    );
  }
}
