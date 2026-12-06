// What a program adds to a profile's sound section beyond the gain: its
// controls, its values in the presets, its part of the summary line and
// its texts. This program adds nothing. AGPL-3.0-or-later.

import 'package:flutter/material.dart';

import 'ui_strings.dart';

/// The stepper row of the settings page (label, minus, value, plus).
typedef SoundStepper = Widget Function({
  required String label,
  required num value,
  required num min,
  required num max,
  required num step,
  required String unit,
  required void Function(num) onChanged,
});

/// The line under the title of a profile's sound section, or null.
String? soundNote(UiStrings t, {required bool isDefault}) => null;

/// Further values of the Default profile's sound.
void soundPlain(Map<String, dynamic> sound) {}

/// Further values of the two presets of a personal profile.
void soundPreset(Map<String, dynamic> sound, {required bool impaired}) {}

/// A profile the program adds beside Default at start, or null: `id`,
/// `title`, `subtitle`, `icon`, `color`, the speech service `provider`
/// and values laid over the impaired-voice preset (`sound`, `vad`, `text`);
/// `replaces` names earlier ids of the same profile, which are removed.
Map<String, dynamic>? addedProfile() => null;

/// A further part of the summary line, or null.
String? soundSummary(UiStrings t, Map<String, dynamic> sound) => null;

/// Further controls of a personal profile's sound section, below the gain.
List<Widget> soundControls(
  BuildContext context, {
  required UiStrings t,
  required Map<String, dynamic> sound,
  required VoidCallback save,
  required SoundStepper stepper,
}) =>
    const [];

/// Further texts by language code; they come before the app's own texts
/// of the same key.
const soundStrings = <String, Map<String, String>>{};
