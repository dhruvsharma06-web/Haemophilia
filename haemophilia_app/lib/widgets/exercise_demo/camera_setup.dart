import 'package:flutter/material.dart';

import '../../utils/app_localizations.dart';
import '../../utils/exercise_utils.dart';

/// Where to put the phone and what the camera must see for one exercise.
///
/// The view and visible body parts follow what each assessment engine checks
/// (see the exercise rules and lower-body setup checks). The distances and
/// phone heights are practical starting points for a typical phone camera,
/// not measured requirements; the patient adjusts until everything listed is
/// inside the preview.
class CameraSetup {
  final String position;
  final String view;
  final String distance;
  final String phoneHeight;
  final String visible;

  const CameraSetup({
    required this.position,
    required this.view,
    required this.distance,
    required this.phoneHeight,
    required this.visible,
  });

  static const _standing = 'Standing';
  static const _seated = 'Sitting on a firm chair';
  static const _lying = 'Lying on your back';

  static const _front = 'Front view: face the camera.';
  static const _side = 'Side view: turn side-on to the camera.';
  static const _oblique =
      'Front oblique view: face the camera, then turn about 30–45° to one side.';

  static const _far = 'About 2.5–3 m (8–10 ft)';
  static const _mid = 'About 2–2.5 m (7–8 ft)';
  static const _near = 'About 1.5–2 m (5–7 ft)';

  static const _waist = 'Waist height';
  static const _chest = 'Chest height';
  static const _knee = 'Knee height (about seat height)';
  static const _low = 'Low, level with the surface you lie on';

  static const _wholeBody = 'Your whole body, head to feet';
  static const _raisedArms =
      'Head to knees, with room above your hands when your arms are raised';
  static const _upperBody = 'Head to hips, with both arms and hands';
  static const _seatedLeg = 'Your working leg from hip to foot';
  static const _lyingLeg = 'Your whole leg from hip to heel';

  static const _upperStanding = CameraSetup(
    position: _standing,
    view: _front,
    distance: _near,
    phoneHeight: _chest,
    visible: _upperBody,
  );

  static const _lyingSide = CameraSetup(
    position: _lying,
    view: _side,
    distance: _mid,
    phoneHeight: _low,
    visible: _lyingLeg,
  );

  static const _standingSide = CameraSetup(
    position: _standing,
    view: _side,
    distance: _far,
    phoneHeight: _waist,
    visible: _wholeBody,
  );

  /// Setup for [exercise] (aliases accepted), or null for an unknown one.
  static CameraSetup? forExercise(String exercise) =>
      switch (normalizeExerciseId(exercise)) {
        kAssistedShoulderFlexion => const CameraSetup(
          position: _standing,
          view: _front,
          distance: _mid,
          phoneHeight: _chest,
          visible: _raisedArms,
        ),
        kShoulderRotation ||
        kAssistedElbowFlexion ||
        kAssistedElbowFlexionV5 => _upperStanding,
        kElbowFlexionExtension => const CameraSetup(
          position: _standing,
          view: _oblique,
          distance: _near,
          phoneHeight: _chest,
          visible: _upperBody,
        ),
        kSquat || kMiniSquat => _standingSide,
        kSeatedKneeExtension => const CameraSetup(
          position: _seated,
          view: _side,
          distance: _near,
          phoneHeight: _knee,
          visible: _seatedLeg,
        ),
        kHeelSlide || kStraightLegRaise || kTerminalKneeExtension => _lyingSide,
        _ => null,
      };

  /// Extra line when the doctor assigned one side: that limb faces the camera.
  static String? sideLine(String exercise, String? side) {
    final label = ExerciseSide.activeLabel(exercise, side);
    return switch (label) {
      'Left arm' => 'Turn so your left arm is nearer the camera.',
      'Right arm' => 'Turn so your right arm is nearer the camera.',
      'Left leg' => 'Turn so your left leg is nearer the camera.',
      'Right leg' => 'Turn so your right leg is nearer the camera.',
      _ => null,
    };
  }

  /// Tips for every exercise.
  static const generalTips = [
    'Put the phone on a stable stand or lean it against something firm so it does not move.',
    'Use good light from the front. Avoid a bright window or lamp behind you.',
    'Clear the space around you and make sure only you are in the picture.',
    'Wear fitted clothes so your joints are easy to see.',
    'Check the preview before you start. If any part listed above is cut off, move back or adjust the phone.',
    'Distances are a starting point. Move closer or further until everything listed fits inside the preview.',
  ];
}

/// "Camera setup" card for the How to perform dialog.
class CameraSetupCard extends StatelessWidget {
  final String exercise;
  final String? side;
  final bool dark;

  const CameraSetupCard({
    super.key,
    required this.exercise,
    this.side,
    this.dark = false,
  });

  @override
  Widget build(BuildContext context) {
    AppLocaleScope.of(context);
    final setup = CameraSetup.forExercise(exercise);
    final sideLine = CameraSetup.sideLine(exercise, side);
    const accent = Color(0xFF0284C7);
    final text = TextStyle(
      fontSize: 12,
      height: 1.35,
      color: dark ? Colors.grey.shade300 : Colors.grey.shade800,
    );

    Widget row(IconData icon, String label, String value) => Padding(
      padding: const EdgeInsets.only(bottom: 8),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Icon(icon, size: 16, color: accent),
          const SizedBox(width: 8),
          Expanded(
            child: Text.rich(
              TextSpan(
                children: [
                  TextSpan(
                    text: '${tr(label)}: ',
                    style: const TextStyle(fontWeight: FontWeight.w700),
                  ),
                  TextSpan(text: tr(value)),
                ],
              ),
              style: text,
            ),
          ),
        ],
      ),
    );

    return Container(
      key: const ValueKey('camera-setup'),
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: accent.withValues(alpha: dark ? 0.12 : 0.06),
        borderRadius: BorderRadius.circular(16),
        border: Border.all(color: accent.withValues(alpha: 0.25)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              const Icon(Icons.videocam_rounded, size: 16, color: accent),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  tr('Camera setup'),
                  style: const TextStyle(
                    fontSize: 13,
                    fontWeight: FontWeight.w800,
                    color: accent,
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: 10),
          if (setup != null) ...[
            row(Icons.accessibility_new_rounded, 'Position', setup.position),
            row(Icons.switch_video_rounded, 'Camera view', setup.view),
            row(
              Icons.straighten_rounded,
              'Distance from camera',
              setup.distance,
            ),
            row(Icons.height_rounded, 'Phone height', setup.phoneHeight),
            row(Icons.visibility_rounded, 'Keep visible', setup.visible),
            if (sideLine != null)
              row(Icons.swap_horiz_rounded, 'Side', sideLine),
            const SizedBox(height: 2),
          ],
          for (final tip in CameraSetup.generalTips)
            Padding(
              padding: const EdgeInsets.only(bottom: 6),
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Padding(
                    padding: const EdgeInsets.only(top: 5, right: 8),
                    child: Container(
                      width: 5,
                      height: 5,
                      decoration: BoxDecoration(
                        color: dark ? Colors.white70 : Colors.black87,
                        shape: BoxShape.circle,
                      ),
                    ),
                  ),
                  Expanded(child: Text(tr(tip), style: text)),
                ],
              ),
            ),
        ],
      ),
    );
  }
}
