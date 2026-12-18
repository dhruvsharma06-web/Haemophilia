# Proposal: single-side grading for the bar and wand exercises

Status: **proposal only, nothing implemented.** Needs a physiotherapist's approval
before any code is written. Applies to:

- assisted shoulder flexion with bar (`assisted_shoulder_flexion`)
- shoulder rotation with wand (`shoulder_rotation`)

Single-side mode already exists for elbow flexion and extension, assisted elbow
flexion and the four single-leg exercises (see "Single-side mode" in
`docs/on-device-assessment.md`). For these two exercises, `ExerciseSide.optionsFor`
returns `none`, so a `side` on their assignment entry is ignored, and the doctor
UI offers no choice.

Line references are to `main` at `1e85c3d` and are approximate.

## 1. How each engine combines the two sides today

### Assisted shoulder flexion (`ExerciseRulesAssessment`, `lib/services/exercise_rules.dart`)

- Catalog rule: start 40°, onset 50°, target 150°, minimum ROM 75°, return band 10°,
  increasing, front view. `usesBothArms` is true, so the generic engine runs its
  bilateral branch.
- Angles: left `joint(23, 11, 13)` and right `joint(24, 12, 14)`: 2D image
  hip–shoulder–elbow angles. Wrists are required to be visible but are not measured.
  Elbow straightness is not checked.
- Required landmarks: both shoulders, elbows, wrists and hips (11–16, 23, 24).
- Driver (onset, trace, ROM, smoothness, pace): the **mean** of both arms.
- At rest: `max(left, right) <= start + 2°`, so both arms must be down.
- Target reached: `math.min(leftAngle, rightAngle) >= target - 2°` (~line 857), so
  **each** arm must reach 150°.
- Return: each arm within 10° of its own ready baseline, plus the at-rest check.
- Alerts: "Raise both arms evenly." when the arms differ by more than 18°;
  "Keep your torso steady." when the torso tilts more than 8°.
- Score: 0.45 form + 0.35 range + 0.20 pace, where range comes from the mean driver.
- Saved: `hand: 'Both'`, `left_peak_angle`, `right_peak_angle`, and mean-driver
  `range_of_motion`, `minimum_angle`, `maximum_angle` and `angle_trace`.
- Calibration: `PatientCalibration` supports it (manual and adaptive). It overrides
  only the target and minimum ROM. Adaptive history uses the mean-driver
  `maximumAngle`.
- Provenance: the 150° target is a retained software preset, not a sourced clinical
  value (`docs/exercise-rule-references.md`).

### Shoulder rotation (`ShoulderRotationAssessment`, `lib/services/shoulder_rotation_assessment.dart`)

- Built with `bilateralExternal: true, autoProtocol: true`.
- `autoProtocol` locks the movement pattern from **paired** movement. Both forearms
  must move at least 8° (held 0.15 s). The same sign means a wand sweep; the
  opposite sign means mirrored outward rotation. One arm moving alone cannot select
  a pattern ("Move both forearms together from the neutral position.").
- Required landmarks: 11–16, 23 and 24 in world landmarks (visibility ≥ 0.5), with no
  image-only fallback.
- Per-arm thresholds, with no averaging:
  - start when either arm reaches 12°
  - target when **both** reach 20°, held 0.15 s
  - return when each is within 10°, held 0.2 s
  - each arm needs at least 15° of excursion
- Coordination (app mode): a phase mismatch, or an onset or return lag of more than
  0.6 s, adds `BILATERAL_COORDINATION`. The 15° bilateral difference limit applies
  only in the legacy non-auto mode.
- Posture: both elbows 60–120°, upper-arm drift ≤ 20°, and torso lean or twist
  limits.
- Saved: `left_excursion`, `right_excursion`, `range_of_motion = min(left, right)`,
  `required_left_target`, `required_right_target`, `maximum_bilateral_difference`,
  `coordination`, `hand: 'Both'` and `movement_protocol`.
- Provenance: `proposed_engineering_settings` (report dated 2026-10-15), pinned to
  `docs/calibration/shoulder-rotation.json` by a test. `PatientCalibration`
  deliberately excludes it.

## 2. Proposed rule

**Recommendation: keep both exercises bilateral.** If a physiotherapist still wants
single-side grading, do assisted shoulder flexion only, as described below. Shoulder
rotation should stay bilateral.

Assisted shoulder flexion, single side (only if approved):

1. A doctor may lock `side: left|right`.
2. Both hands still hold the bar. Both arms' landmarks are still required, because
   the other arm is part of the setup, and losing it from view should still reset
   tracking.
3. The driver, at rest, target reached, return and ROM use the locked arm only. The
   generic engine already has this single-arm branch for non-bilateral rules; it
   would be enabled for this id when a side is locked.
4. The other arm is observed, not graded. Keep the 18° evenness check as feedback
   only ("Let the bar move with your [left] arm; keep both hands on the bar"), or
   drop it. This is a clinical choice (see open questions).
5. Thresholds stay the same (start 40°, target 150°, minimum ROM 75°, return band
   10°), with the existing per-patient manual or adaptive override, kept per side as
   `{exercise}__left` and `{exercise}__right`, as for the other exercises.

Shoulder rotation: no single-side mode. The app protocol selects the pattern from
paired movement. In the sweep pattern, the wand makes both forearms move together
by construction, so a one-arm grade could not tell which arm did the work. A single-side
mode would be a new protocol, not a flag, and its constants would need a new
measurement report.

## 3. What would change in scoring and saved data (shoulder flexion, if approved)

- `hand`: `Left` or `Right` instead of `Both`. The rep record also gets `side`, as
  for the other exercises.
- `reached` uses one arm, not `min(left, right)`. A rep where only the locked arm
  reaches 150° becomes correct. Today it is incorrect.
- ROM, trace, smoothness, pace and range score come from the locked arm, not the
  mean. For the same movement, scores are not comparable with bilateral sessions.
- `left_peak_angle` and `right_peak_angle` are still saved; the other arm's value
  becomes descriptive.
- Adaptive calibration with a side uses only rows saved with the same side. Legacy
  bilateral rows (mean-driver peaks) are excluded.
- The default (no side) path stays byte-identical, guarded by
  `test/side_default_regression_test.dart`, which would gain shoulder-flexion
  scenarios.

## 4. Risks

- **Compensation through the bar.** The unaffected arm can lift the affected arm
  through the bar. The engine sees only 2D shoulder angles. It cannot see grip, force,
  bar level or which arm generates the lift. A locked-arm angle of 150° may be
  achieved passively. Today's bilateral grading at least requires both arms to reach
  the target and catches large asymmetry (> 18°).
- **Clinical meaning.** Single-side grading changes what a "correct" rep means. That
  is a clinical scoring change, and so the decision is the physiotherapist's.
- **Measurement.** The angle is a front-view 2D image measure. Forward flexion
  toward the camera is foreshortened. This is true today, and one-arm grading
  removes the second arm as a cross-check.
- **Data comparability.** One-arm and bilateral sessions would sit in the same
  history, separated only by `side`. Reports that average scores across sessions
  would mix them.
- **Shoulder rotation.** The constants are proposed engineering settings, not
  clinical targets. A one-arm variant would have no measured basis.

## 5. Tests needed before shipping (shoulder flexion, if approved)

- Regression: add bilateral shoulder-flexion scenarios (clean, shallow, uneven >18°,
  partial return) to the default golden. Re-run the existing shoulder-flexion tests
  in `test/on_device_rules_test.dart` (one complete movement, shallow movement,
  noise, tracking loss, target spike, posture and partial return) and the
  calibration tests in `test/review_feedback_test.dart`. All must pass unedited.
- Locked left:
  - The left arm reaching 150° with the right arm on the bar counts.
  - The right arm alone raised does not count.
  - The left arm short of 150° is incorrect with the existing error.
  - Left landmarks missing gives no count.
  - The saved record has `hand: 'Left'` and `side: 'left'`.
- Feedback: the other-arm hint, if kept, appears in English and Hindi and does not
  change the rep verdict.
- Calibration: the per-side manual target is applied, and sided adaptive history
  uses matching rows only.
- Shoulder rotation: a test that a `side` on its entry is ignored. This already
  exists in `test/exercise_side_test.dart` and `test/calibration_side_test.dart`.

## Open questions for the physiotherapist

1. Is single-side grading of the bar exercise acceptable, given that the app cannot
   detect the unaffected arm lifting the affected arm through the bar?
2. If yes, should the other arm's position be ignored, shown as a hint, or required
   to stay roughly level with the locked arm?
3. Is the 150° preset appropriate for an affected shoulder, or should one-side
   sessions always start from a doctor-set manual target?
