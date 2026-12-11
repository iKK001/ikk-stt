// Writes the profiles a first start brings along as profile files, the way
// "Export profile" writes them: for keeping them beside the source.
// Runs only when asked to:
//
//   IKK_PROFILES_OUT=/folder IKK_DEFAULT_SETTINGS=/file.json IKK_BUILD=1 \
//     flutter test test/builtin_profiles_test.dart
//
// IKK_DEFAULT_SETTINGS: the settings of a first start as JSON
// (cargo run -p ikk-settings --example default_settings).
// AGPL-3.0-or-later.

import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:reference_app/app_name.dart';
import 'package:reference_app/profiles.dart';
import 'package:reference_app/sound_extras.dart';

void main() {
  final out = Platform.environment['IKK_PROFILES_OUT'] ?? '';
  final source = Platform.environment['IKK_DEFAULT_SETTINGS'] ?? '';
  test('the profiles of a first start are written as files', () {
    final settings = jsonDecode(File(source).readAsStringSync()) as Map<String, dynamic>;
    final profiles = Profiles(settings);
    // As at the first start of the program (main.dart, _init).
    profiles.ensure(defaultTitle: 'Default', defaultSubtitle: '', impairedTitle: 'Impaired voice');
    profiles.ensureAdded(addedProfile());
    final def = profiles.byId(kDefaultProfileId)!;
    if (defaultProfileProvider != null) {
      (def['providers'] as Map<String, dynamic>)['active'] = defaultProfileProvider;
      if (profiles.activeIsDefault) (settings['providers'] as Map<String, dynamic>)['active'] = defaultProfileProvider;
    }
    final build = int.tryParse(Platform.environment['IKK_BUILD'] ?? '') ?? 0;
    Directory(out).createSync(recursive: true);
    for (final p in profiles.list) {
      final name = (p['title'] as String).trim().replaceAll(RegExp(r'\s+'), '_');
      final data = profiles.exported(p['id'] as String, app: appName, build: build);
      File('$out${Platform.pathSeparator}${name}_profile.json').writeAsStringSync('${const JsonEncoder.withIndent('  ').convert(data)}\n');
    }
    expect(profiles.list, isNotEmpty);
  }, skip: out.isEmpty || source.isEmpty ? 'IKK_PROFILES_OUT and IKK_DEFAULT_SETTINGS are not set' : false);
}
