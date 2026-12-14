import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:haemophilia_app/services/exercise_rules.dart';
import 'package:haemophilia_app/services/pose/web_pose_source.dart';
import 'package:haemophilia_app/utils/exercise_utils.dart';

// VM tests: the conditional import resolves to web_pose_source_stub.dart.

Map<String, dynamic> _load(String name) =>
    jsonDecode(File('test/fixtures/$name').readAsStringSync())
        as Map<String, dynamic>;

List<Map<String, dynamic>> _points(Object? raw) => [
  for (final p in raw as List)
    {
      for (final e in (p as Map).entries)
        e.key as String: e.value is num ? (e.value as num).toDouble() : e.value,
    },
];

void main() {
  group('WebPoseSource stub (non-web)', () {
    test('initialize throws WebPoseUnavailable with code Unsupported', () async {
      final source = WebPoseSource();
      await expectLater(
        source.initialize(kShoulderRotation),
        throwsA(
          isA<WebPoseUnavailable>()
              .having((e) => e.code, 'code', 'Unsupported')
              .having((e) => e.message, 'message', isNotEmpty),
        ),
      );
    });

    test('Unsupported is thrown for every catalog exercise', () async {
      for (final rule in ExerciseRule.catalog) {
        await expectLater(
          WebPoseSource().initialize(rule.id),
          throwsA(
            isA<WebPoseUnavailable>().having(
              (e) => e.code,
              'code',
              'Unsupported',
            ),
          ),
          reason: rule.id,
        );
      }
    });

    test('WebPoseUnavailable is an Exception', () {
      expect(
        WebPoseUnavailable('Unsupported', 'msg'),
        isA<Exception>(),
      );
    });
  });

  group('C1 fixture shape', () {
    test('world fixture has 33 landmarks, 33 world landmarks and metadata', () {
      final p = _load('web_pose_payload_world.json');
      expect((p['landmarks'] as List).length, 33);
      expect((p['world_landmarks'] as List).length, 33);
      expect(p['angle_source'], 'pose_world_landmarks');
      expect(p['pose_model'], 'web_pose_landmarker_full_v1');
      expect(p['pose_mode'], 'VIDEO');
      expect(p['width'], isA<num>());
      expect(p['height'], isA<num>());
      expect(p['poseRotation'], 0);
      expect(p['trackingQuality'], inInclusiveRange(0, 1));
    });

    test('plain fixture omits world keys', () {
      final p = _load('web_pose_payload_plain.json');
      expect((p['landmarks'] as List).length, 33);
      expect(p.containsKey('world_landmarks'), isFalse);
      expect(p.containsKey('angle_source'), isFalse);
      expect(p['pose_mode'], isNotNull);
    });

    test('normalised landmarks are within 0..1 and visible', () {
      for (final name in [
        'web_pose_payload_world.json',
        'web_pose_payload_plain.json',
      ]) {
        for (final lm in _points(_load(name)['landmarks'])) {
          expect(lm['x'] as double, inInclusiveRange(0, 1));
          expect(lm['y'] as double, inInclusiveRange(0, 1));
          expect(lm['visibility'] as double, greaterThan(0.5));
        }
      }
    });
  });

  group('payloads feed ExerciseRulesAssessment.update', () {
    test('world payload, shoulder rotation (world exercise)', () {
      final p = _load('web_pose_payload_world.json');
      final engine = ExerciseRulesAssessment(kShoulderRotation);
      late Map<String, dynamic> state;
      expect(() {
        state = engine.update(
          _points(p['landmarks']),
          (p['width'] as num).toDouble(),
          (p['height'] as num).toDouble(),
          0,
          worldLandmarks: _points(p['world_landmarks']),
          angleSource: p['angle_source'] as String?,
        );
      }, returnsNormally);
      expect(state, isA<Map<String, dynamic>>());
      expect(state['rep_count'], 0);
    });

    test('world payload, elbow flexion (world exercise)', () {
      final p = _load('web_pose_payload_world.json');
      final engine = ExerciseRulesAssessment(kElbowFlexionExtension);
      late Map<String, dynamic> state;
      expect(() {
        state = engine.update(
          _points(p['landmarks']),
          (p['width'] as num).toDouble(),
          (p['height'] as num).toDouble(),
          0,
          worldLandmarks: _points(p['world_landmarks']),
          angleSource: p['angle_source'] as String?,
        );
      }, returnsNormally);
      expect(state, isA<Map<String, dynamic>>());
      expect(state['rep_count'], 0);
    });

    test('plain payload, non-world exercise', () {
      final p = _load('web_pose_payload_plain.json');
      final engine = ExerciseRulesAssessment(kHeelSlide);
      late Map<String, dynamic> state;
      expect(() {
        state = engine.update(
          _points(p['landmarks']),
          (p['width'] as num).toDouble(),
          (p['height'] as num).toDouble(),
          0,
        );
      }, returnsNormally);
      expect(state, isA<Map<String, dynamic>>());
      expect(state['rep_count'], 0);
    });
  });
}
