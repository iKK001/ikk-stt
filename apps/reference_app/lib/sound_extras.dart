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

/// Values the program sets from other values, before the settings are
/// stored or a dictation starts.
void settingsRule(Map<String, dynamic> settings) {}

/// A speech service the program gives the Default profile, or null to
/// leave it as it is.
const String? defaultProfileProvider = null;

/// Further controls of the speech service card, for the chosen service.
List<Widget> providerControls(
  BuildContext context, {
  required UiStrings t,
  required String provider,
  required Map<String, dynamic> sound,
  required VoidCallback save,
}) =>
    const [];

/// Further controls of the speech service card, below the key.
List<Widget> providerControlsBelowKey(
  BuildContext context, {
  required UiStrings t,
  required String provider,
  required Map<String, dynamic> sound,
  required VoidCallback save,
}) =>
    const [];

/// Whether the speech service of these settings tells what else it heard
/// for a word (word suggestions then need no text model).
bool serviceSuggests(Map<String, dynamic> settings) => false;

/// Names of speech services the program adds, by id.
const addedProviderNames = <String, String>{};

/// A further sentence for the licence section of the privacy page, by
/// language code.
const licenceNote = <String, String>{};

/// Whether the program has its own choice of how text is typed; the page
/// then shows no choice of the kind of speech.
const soundHasTyping = false;

/// Whether the program's own typing is on and the transfer, the piece
/// length and the agreed-words settings are not used.
bool soundOwnsTiming(Map<String, dynamic> sound) => false;

/// Controls of how text is typed, at the top of the card.
List<Widget> typingControls(
  BuildContext context, {
  required UiStrings t,
  required Map<String, dynamic> sound,
  required VoidCallback save,
}) =>
    const [];

/// Further controls of the rhythm, below the pause.
List<Widget> piecesControls(
  BuildContext context, {
  required UiStrings t,
  required Map<String, dynamic> sound,
  required VoidCallback save,
  required SoundStepper stepper,
}) =>
    const [];

/// Further controls of the ventilator card.
List<Widget> ventilatorControls(
  BuildContext context, {
  required UiStrings t,
  required Map<String, dynamic> sound,
  required VoidCallback save,
}) =>
    const [];

/// Further controls of a personal profile's sound, below the gain.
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
