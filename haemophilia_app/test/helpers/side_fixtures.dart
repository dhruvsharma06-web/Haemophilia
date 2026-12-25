// Synthetic pose fixtures shared by the single-side tests. They reproduce the
// generators used in elbow_world_assessment_test.dart,
// assisted_elbow_world_test.dart and lower_body_assessment_test.dart, with an
// option to hide one side. No real patient data.
import 'dart:math' as math;

import 'package:haemophilia_app/services/elbow_world_assessment.dart';
import 'package:haemophilia_app/services/exercise_rules.dart';
import 'package:haemophilia_app/services/lower_body_assessment.dart';
import 'package:haemophilia_app/utils/exercise_utils.dart';

// ---------------------------------------------------------------------------
// Elbow flexion & extension (MediaPipe world landmarks).
// ---------------------------------------------------------------------------

/// World landmarks with the left elbow at [left] and the right at [right]
/// degrees. A null angle leaves that arm's shoulder, elbow and wrist absent.
List<Map<String, dynamic>> elbowWorld(double? left, double? right) {
  final points = List.generate(33, (index) => <String, dynamic>{});
  for (final shoulder in [11, 12]) {
    final value = shoulder == 11 ? left : right;
    if (value == null) continue;
    final offset = shoulder == 11 ? -.3 : .3;
    final radians = value * math.pi / 180;
    points[shoulder] = {'x': offset + .3, 'y': .2, 'z': 0.0, 'visibility': .99};
    points[shoulder + 2] = {'x': offset, 'y': .2, 'z': 0.0, 'visibility': .99};
    points[shoulder + 4] = {
      'x': offset + .3 * math.cos(radians),
      'y': .2,
      'z': .3 * math.sin(radians),
      'visibility': .99,
    };
  }
  return points;
}

/// Drives an elbow engine frame by frame. [engine] is either an
/// [ElbowWorldAssessment] or an [ExerciseRulesAssessment] for elbow F/E.
class ElbowDriver {
  final dynamic engine;
  final double cadence;
  double time = 0;
  double? left = 170;
  double? right = 170;
  Map<String, dynamic> state = {};
  final List<Map<String, dynamic>> completed = [];
  final List<String> feedback = [];

  ElbowDriver(this.engine, {this.cadence = .04});

  void sample(double? nextLeft, double? nextRight) {
    time += cadence;
    left = nextLeft;
    right = nextRight;
    state = (engine.update(
      <Map<String, dynamic>>[],
      640.0,
      480.0,
      time,
      worldLandmarks: elbowWorld(left, right),
      angleSource: ElbowWorldAssessment.source,
    ) as Map<String, dynamic>);
    final text = '${state['state']}|${state['form']}|${state['feedback']}';
    if (feedback.isEmpty || feedback.last != text) feedback.add(text);
    if (state['completed_rep'] case final Map<String, dynamic> rep) {
      completed.add(rep);
    }
  }

  void hold(double seconds, double? nextLeft, double? nextRight) {
    final frames = (seconds / cadence).ceil();
    for (var frame = 0; frame < frames; frame++) {
      sample(nextLeft, nextRight);
    }
  }

  void move(double seconds, double? nextLeft, double? nextRight) {
    final initialLeft = left;
    final initialRight = right;
    final frames = (seconds / cadence).ceil();
    for (var frame = 1; frame <= frames; frame++) {
      double? step(double? from, double? to) => from == null || to == null
          ? to
          : from + (to - from) * frame / frames;
      sample(step(initialLeft, nextLeft), step(initialRight, nextRight));
    }
  }

  /// One flexion/extension cycle. A null arm angle keeps that arm out of
  /// frame for the whole cycle.
  void cycle({
    double? initialLeft = 170,
    double? initialRight = 170,
    double? targetLeft = 65,
    double? targetRight = 85,
  }) {
    hold(.6, initialLeft, initialRight);
    move(1.2, targetLeft, targetRight);
    hold(.7, targetLeft, targetRight);
    move(1.2, initialLeft, initialRight);
    hold(2.6, initialLeft, initialRight);
  }
}

// ---------------------------------------------------------------------------
// Assisted elbow flexion (world + image landmarks with a supporting hand).
// ---------------------------------------------------------------------------

({List<Map<String, dynamic>> image, List<Map<String, dynamic>> world})
assistedFrame(double angle, {bool right = false, bool support = true}) {
  final w = List.generate(
    33,
    (_) => <String, dynamic>{'x': 0.0, 'y': 0.0, 'z': 0.0, 'visibility': .99},
  );
  void put(int i, double x, double y, double z) {
    w[i] = {'x': x, 'y': y, 'z': z, 'visibility': .99};
  }

  for (final r in [false, true]) {
    final x = r ? .2 : -.2;
    put(r ? 12 : 11, x, -.5, 0);
    put(r ? 14 : 13, x, -.2, 0);
    put(r ? 24 : 23, x, 0, 0);
    final a = (r == right ? angle : 170) * math.pi / 180;
    put(r ? 16 : 15, x, -.2 - .25 * math.cos(a), -.25 * math.sin(a));
  }
  final image = w
      .map(
        (p) => <String, dynamic>{
          'x': .5 + (p['x'] as double) * .8,
          'y': .8 + (p['y'] as double),
          'z': 0.0,
          'visibility': .99,
        },
      )
      .toList();
  if (support) {
    final e = image[right ? 14 : 13], wr = image[right ? 16 : 15];
    final ew = w[right ? 14 : 13], ww = w[right ? 16 : 15];
    w[right ? 15 : 16] = {
      for (final key in ['x', 'y', 'z'])
        key: ((ew[key] as num) + (ww[key] as num)) / 2,
      'visibility': .99,
    };
    image[right ? 15 : 16] = {
      'x': ((e['x'] as double) + (wr['x'] as double)) / 2,
      'y': ((e['y'] as double) + (wr['y'] as double)) / 2,
      'z': 0.0,
      'visibility': .99,
    };
  }
  return (image: image, world: w);
}

/// Runs [values] (working-arm angles) through [engine]; returns completed
/// reps. [feedback] collects distinct `state|form|feedback` frames.
List<Map<String, dynamic>> runAssisted(
  ExerciseRulesAssessment engine,
  List<double> values, {
  bool right = false,
  bool Function(int)? supported,
  double start = 0,
  List<String>? feedback,
}) {
  final completed = <Map<String, dynamic>>[];
  for (var i = 0; i < values.length; i++) {
    final p = assistedFrame(
      values[i],
      right: right,
      support: supported?.call(i) ?? true,
    );
    final state = engine.update(
      p.image,
      1000,
      1000,
      start + i * .08,
      worldLandmarks: p.world,
      angleSource: 'pose_world_landmarks',
    );
    if (feedback != null) {
      final text = '${state['state']}|${state['form']}|${state['feedback']}';
      if (feedback.isEmpty || feedback.last != text) feedback.add(text);
    }
    if (state['completed_rep'] case final Map<String, dynamic> rep) {
      completed.add(rep);
    }
  }
  return completed;
}

List<double> assistedMovement({double peak = 50, double rest = 170}) => [
  ...List.filled(12, rest),
  for (var i = 1; i <= 25; i++) rest - (rest - peak) * i / 25,
  ...List.filled(8, peak),
  for (var i = 1; i <= 25; i++) peak + (rest - peak) * i / 25,
  ...List.filled(12, rest),
];

// ---------------------------------------------------------------------------
// Lower body (ML Kit image landmarks on a 1000 x 1000 frame).
// ---------------------------------------------------------------------------

/// Same geometry as lower_body_assessment_test.dart: the left leg moves.
List<Map<String, dynamic>> lowerPose(String exercise, double degrees) {
  final points = List.generate(
    33,
    (_) => <String, dynamic>{'x': .5, 'y': .5, 'z': 0.0, 'visibility': .1},
  );
  void put(int index, double x, double y, {double z = 0}) {
    points[index] = <String, dynamic>{
      'x': x / 1000,
      'y': y / 1000,
      'z': z / 1000,
      'visibility': .99,
    };
  }

  final radians = degrees * math.pi / 180;
  put(0, 350, 200);
  put(7, 350, 250);
  put(11, 350, 350);
  put(12, 650, 350, z: 200);
  put(23, 350, 500);
  put(24, 650, 500);
  put(25, 500, 500);
  put(26, 650, 650);
  put(27, 500 - 200 * math.cos(radians), 500 + 200 * math.sin(radians));
  put(28, 650, 850);
  put(29, 500 - 200 * math.cos(radians), 510 + 200 * math.sin(radians));
  put(30, 650, 860);

  if (exercise == kSeatedKneeExtension) {
    put(0, 500, 200);
  }

  if (exercise == kHeelSlide) {
    const thigh = 200.0;
    final hipToHeel = 2 * thigh * math.sin(radians / 2);
    final half = hipToHeel / 2;
    final kneeDrop = math.sqrt(thigh * thigh - half * half);
    put(11, 100, 500);
    put(23, 250, 500);
    put(25, 250 + half, 500 + kneeDrop);
    put(27, 250 + hipToHeel, 500);
    put(29, 250 + hipToHeel, 510);
  } else if (exercise == kStraightLegRaise) {
    final raise = (180 - degrees) * math.pi / 180;
    final dx = 200 * math.cos(raise);
    final dy = -200 * math.sin(raise);
    put(0, 100, 500);
    put(11, 150, 500);
    put(23, 350, 500);
    put(25, 350 + dx, 500 + dy);
    put(27, 350 + 2 * dx, 500 + 2 * dy);
  } else if (exercise == kTerminalKneeExtension) {
    put(11, 200, 500);
  } else if (exercise == kMiniSquat || exercise == kSquat) {
    final kneeX = 650 - 200 * math.sin(radians);
    final kneeY = 700 + 200 * math.cos(radians);
    final hipY = kneeY - 200;
    put(0, kneeX, hipY - 220);
    put(7, kneeX, hipY - 220);
    put(11, kneeX, hipY - 150);
    put(12, kneeX + 100, hipY - 150, z: 200);
    put(23, kneeX, hipY);
    put(24, kneeX + 100, hipY);
    put(25, kneeX, kneeY);
    put(26, kneeX + 100, kneeY);
    put(27, 650, 700);
    put(28, 750, 700);
    put(29, 650, 710);
    put(30, 750, 710);
  }
  return points;
}

/// Mirrors the moving left leg onto the right side and hides the left side,
/// as in lower_body_assessment_test.dart.
List<Map<String, dynamic>> rightNearSide(List<Map<String, dynamic>> points) {
  for (final i in [7, 11, 23, 25, 27, 29]) {
    final near = points[i];
    points[i] = points[i + 1];
    points[i + 1] = near;
  }
  for (final i in [11, 23, 25, 27, 29]) {
    points[i]['visibility'] = .1;
  }
  return points;
}

List<double> lowerAngles(double rest, double peak) => [
  ...List.filled(8, rest),
  for (var i = 1; i <= 16; i++) rest + (peak - rest) * i / 16,
  ...List.filled(6, peak),
  for (var i = 1; i <= 16; i++) peak + (rest - peak) * i / 16,
  ...List.filled(8, rest),
];

/// Runs one lower-body cycle. [adjustPose] may change each frame's landmarks.
List<Map<String, dynamic>> runLower(
  LowerBodyAssessment assessment,
  String exercise,
  List<double> angles, {
  double startTime = 0,
  List<Map<String, dynamic>> Function(List<Map<String, dynamic>>)? adjustPose,
  List<String>? feedback,
}) {
  final completed = <Map<String, dynamic>>[];
  for (var i = 0; i < angles.length; i++) {
    final points = lowerPose(exercise, angles[i]);
    final state = assessment.update(
      adjustPose?.call(points) ?? points,
      1000,
      1000,
      startTime + i * .08,
    );
    if (feedback != null) {
      final text = '${state['state']}|${state['form']}|${state['feedback']}';
      if (feedback.isEmpty || feedback.last != text) feedback.add(text);
    }
    final rep = state['completed_rep'];
    if (rep is Map<String, dynamic>) completed.add(rep);
  }
  return completed;
}

/// Lower-body profile angles from lower_body_assessment_test.dart.
const lowerProfiles = <String, ({double rest, double peak, double shallow})>{
  kHeelSlide: (rest: 178, peak: 88, shallow: 120),
  kMiniSquat: (rest: 178, peak: 130, shallow: 140),
  kSeatedKneeExtension: (rest: 85, peak: 165, shallow: 125),
  kStraightLegRaise: (rest: 178, peak: 140, shallow: 155),
  kTerminalKneeExtension: (rest: 140, peak: 175, shallow: 160),
  kSquat: (rest: 175, peak: 120, shallow: 135),
};
