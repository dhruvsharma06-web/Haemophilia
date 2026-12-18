import 'package:flutter_test/flutter_test.dart';
import 'package:haemophilia_app/utils/app_localizations.dart';
import 'package:haemophilia_app/utils/exercise_utils.dart';

void main() {
  setUp(() => AppLocaleService.currentLocale.value = 'en');
  tearDown(() => AppLocaleService.currentLocale.value = 'en');

  const legs = [
    kHeelSlide,
    kStraightLegRaise,
    kSeatedKneeExtension,
    kTerminalKneeExtension,
  ];
  const unsupported = [
    kSquat,
    kMiniSquat,
    kAssistedShoulderFlexion,
    kShoulderRotation,
  ];

  group('optionsFor', () {
    test('elbow flexion/extension -> bothArms', () {
      expect(
        ExerciseSide.optionsFor(kElbowFlexionExtension),
        SideOptions.bothArms,
      );
    });
    test('assisted elbow v5 -> alternateArms', () {
      expect(
        ExerciseSide.optionsFor(kAssistedElbowFlexionV5),
        SideOptions.alternateArms,
      );
    });
    test('single-leg exercises -> autoLeg', () {
      for (final id in legs) {
        expect(ExerciseSide.optionsFor(id), SideOptions.autoLeg, reason: id);
      }
    });
    test('other exercises -> none', () {
      for (final id in unsupported) {
        expect(ExerciseSide.optionsFor(id), SideOptions.none, reason: id);
      }
    });
    test('null, empty and blank -> none (no default fallthrough)', () {
      expect(ExerciseSide.optionsFor(null), SideOptions.none);
      expect(ExerciseSide.optionsFor(''), SideOptions.none);
      expect(ExerciseSide.optionsFor('  '), SideOptions.none);
    });
    test('display name input is normalized', () {
      expect(ExerciseSide.optionsFor('Heel Slide'), SideOptions.autoLeg);
    });
  });

  group('supports', () {
    test('mirrors optionsFor != none', () {
      final ids = <String?>[
        kElbowFlexionExtension,
        kAssistedElbowFlexionV5,
        ...legs,
        ...unsupported,
        null,
        '',
        '  ',
        'Heel Slide',
      ];
      for (final id in ids) {
        expect(
          ExerciseSide.supports(id),
          ExerciseSide.optionsFor(id) != SideOptions.none,
          reason: '$id',
        );
      }
    });
  });

  group('parse', () {
    test('left/right on supported exercises pass through', () {
      for (final id in [
        kElbowFlexionExtension,
        kAssistedElbowFlexionV5,
        ...legs,
      ]) {
        expect(ExerciseSide.parse('left', id), 'left', reason: id);
        expect(ExerciseSide.parse('right', id), 'right', reason: id);
      }
    });
    test('null -> null', () {
      expect(ExerciseSide.parse(null, kHeelSlide), isNull);
    });
    test('invalid values -> null without throwing', () {
      for (final raw in <Object?>[
        'Left',
        'RIGHT',
        'both',
        '',
        'middle',
        1,
        true,
      ]) {
        expect(
          ExerciseSide.parse(raw, kElbowFlexionExtension),
          isNull,
          reason: '$raw',
        );
      }
    });
    test('side on unsupported exercise -> null', () {
      expect(ExerciseSide.parse('left', kSquat), isNull);
      expect(ExerciseSide.parse('left', kShoulderRotation), isNull);
    });
    test('null/empty exercise -> null', () {
      expect(ExerciseSide.parse('left', null), isNull);
      expect(ExerciseSide.parse('left', ''), isNull);
    });
  });

  group('fromEntry', () {
    test('valid entry', () {
      expect(
        ExerciseSide.fromEntry({'exercise': 'heel_slide', 'side': 'right'}),
        'right',
      );
    });
    test('unsupported exercise ignores side', () {
      expect(
        ExerciseSide.fromEntry({'exercise': 'squat', 'side': 'right'}),
        isNull,
      );
    });
    test('empty and null entries', () {
      expect(ExerciseSide.fromEntry(<String, dynamic>{}), isNull);
      expect(ExerciseSide.fromEntry(null), isNull);
    });
  });

  group('recordValue', () {
    test('supported exercises default to both', () {
      expect(ExerciseSide.recordValue(kElbowFlexionExtension, null), 'both');
    });
    test('locked side is saved', () {
      expect(ExerciseSide.recordValue(kAssistedElbowFlexionV5, 'left'), 'left');
      expect(ExerciseSide.recordValue(kHeelSlide, 'right'), 'right');
    });
    test('unsupported exercises omit the field', () {
      expect(ExerciseSide.recordValue(kSquat, null), isNull);
      expect(ExerciseSide.recordValue(kSquat, 'left'), isNull);
    });
  });

  group('engineHand', () {
    test('maps sides to engine labels', () {
      expect(ExerciseSide.engineHand('left'), 'Left');
      expect(ExerciseSide.engineHand('right'), 'Right');
      expect(ExerciseSide.engineHand(null), isNull);
      expect(ExerciseSide.engineHand('both'), isNull);
    });
  });

  group('optionLabel', () {
    test('elbow', () {
      expect(
        ExerciseSide.optionLabel(kElbowFlexionExtension, null),
        'Both arms',
      );
      expect(
        ExerciseSide.optionLabel(kElbowFlexionExtension, 'left'),
        'Left arm',
      );
      expect(
        ExerciseSide.optionLabel(kElbowFlexionExtension, 'right'),
        'Right arm',
      );
    });
    test('assisted elbow', () {
      expect(
        ExerciseSide.optionLabel(kAssistedElbowFlexionV5, null),
        'Alternate arms',
      );
      expect(
        ExerciseSide.optionLabel(kAssistedElbowFlexionV5, 'left'),
        'Left arm only',
      );
      expect(
        ExerciseSide.optionLabel(kAssistedElbowFlexionV5, 'right'),
        'Right arm only',
      );
    });
    test('legs', () {
      for (final id in legs) {
        expect(ExerciseSide.optionLabel(id, null), 'Either leg (auto)');
        expect(ExerciseSide.optionLabel(id, 'left'), 'Left leg');
        expect(ExerciseSide.optionLabel(id, 'right'), 'Right leg');
      }
    });
    test('unsupported -> empty', () {
      for (final id in unsupported) {
        for (final s in <String?>[null, 'left', 'right']) {
          expect(ExerciseSide.optionLabel(id, s), '', reason: '$id $s');
        }
      }
    });
  });

  group('activeLabel', () {
    test('arms', () {
      expect(ExerciseSide.activeLabel(kElbowFlexionExtension, 'left'),
          'Left arm');
      expect(ExerciseSide.activeLabel(kAssistedElbowFlexionV5, 'right'),
          'Right arm');
    });
    test('legs', () {
      expect(ExerciseSide.activeLabel(kHeelSlide, 'left'), 'Left leg');
      expect(ExerciseSide.activeLabel(kHeelSlide, 'right'), 'Right leg');
    });
    test('nothing locked -> null', () {
      expect(ExerciseSide.activeLabel(kElbowFlexionExtension, null), isNull);
      expect(ExerciseSide.activeLabel(kElbowFlexionExtension, 'both'), isNull);
      expect(ExerciseSide.activeLabel(kSquat, 'left'), isNull);
    });
  });

  group('Hindi translations', () {
    test('every label and "Side" is translated to Devanagari', () {
      final devanagari = RegExp(r'[\u0900-\u097f]');
      final labels = <String>{'Side'};
      for (final id in [
        kElbowFlexionExtension,
        kAssistedElbowFlexionV5,
        kHeelSlide,
        kStraightLegRaise,
        kSeatedKneeExtension,
        kTerminalKneeExtension,
        kSquat,
      ]) {
        for (final s in <String?>[null, 'left', 'right']) {
          labels.add(ExerciseSide.optionLabel(id, s));
          final active = ExerciseSide.activeLabel(id, s);
          if (active != null) labels.add(active);
        }
      }
      labels.removeWhere((l) => l.isEmpty);
      expect(labels.length, greaterThanOrEqualTo(10));

      AppLocaleService.currentLocale.value = 'hi';
      for (final label in labels) {
        final translated = tr(label);
        expect(translated, isNot(label), reason: 'untranslated: $label');
        expect(
          devanagari.hasMatch(translated),
          isTrue,
          reason: 'no Devanagari: $label -> $translated',
        );
      }
    });
  });
}
