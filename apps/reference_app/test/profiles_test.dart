// A profile goes out as a file and comes back as a new profile.
// AGPL-3.0-or-later.

import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:reference_app/profiles.dart';

Map<String, dynamic> _settings() => jsonDecode(jsonEncode({
      'providers': {
        'active': 'deepgram',
        'language': 'deu',
        'options': {
          'deepgram': {'transfer': 'Streaming'},
        },
      },
      'sound': {
        'impaired_voice': false,
        'preamp_gain_db': 0.0,
        'agc': true,
        'vad': {'silence_duration_ms': 900, 'chunk_interval_ms': 1500, 'refine': false},
      },
      'text': {
        'corrector': 'ondevice',
        'training': {'enabled': false, 'words': <dynamic>[]},
      },
    })) as Map<String, dynamic>;

void main() {
  Profiles fresh() {
    final p = Profiles(_settings());
    p.ensure(defaultTitle: 'Default', defaultSubtitle: '', impairedTitle: 'Mine');
    return p;
  }

  test('an exported profile comes back whole, as a new profile', () {
    final a = fresh();
    final own = a.create(title: 'Anna', subtitle: 'home', icon: 'home', color: 3, impaired: true);
    a.activate(own['id'] as String);
    (a.settings['sound'] as Map<String, dynamic>)['some_stage'] = 4.5;
    ((a.settings['text'] as Map<String, dynamic>)['training'] as Map<String, dynamic>)['words'] =
        jsonDecode('[{"word": "Zürich", "heard": [], "always": true}]');
    final file = jsonDecode(jsonEncode(a.exported(own['id'] as String, app: 'App', build: 1)));
    expect(file['format'], kProfileFileFormat);

    final b = fresh();
    final got = b.imported(file, fallbackTitle: 'New', providers: ['deepgram'])!;
    expect(got['id'], isNot(own['id']));
    expect(got['id'], isNot(kDefaultProfileId));
    expect(got['title'], 'Anna');
    expect(got['icon'], 'home');
    expect(got['color'], 3);
    for (final s in kProfileSections) {
      expect(got[s], a.byId(own['id'] as String)![s], reason: s);
    }
    // Not activated, and the Default profile is as it was.
    expect(b.activeId, kDefaultProfileId);
    expect((b.byId(kDefaultProfileId)!['sound'] as Map)['some_stage'], isNull);
  });

  test('the Default profile comes back as a personal one; names stay apart', () {
    final a = fresh();
    final file = a.exported(kDefaultProfileId, app: 'App', build: 1);
    final one = a.imported(file, fallbackTitle: 'New', providers: ['deepgram'])!;
    final two = a.imported(file, fallbackTitle: 'New', providers: ['deepgram'])!;
    expect(one['title'], 'Default 2');
    expect(two['title'], 'Default 3');
    expect(a.list.length, 3);
  });

  test('a file that lacks values gets the plain ones; a missing service gives way', () {
    final a = fresh();
    final got = a.imported(jsonDecode(jsonEncode({
      'profile': {
        'title': ' ',
        'icon': 'nothing',
        'color': 99,
        'providers': {'active': 'elsewhere'},
        'sound': {
          'vad': {'refine': true},
        },
      },
    })), fallbackTitle: 'New', providers: ['deepgram'])!;
    expect(got['title'], 'New');
    expect(got['icon'], 'voice');
    expect(got['color'], kProfileColors.length - 1);
    expect((got['providers'] as Map)['active'], 'deepgram');
    expect((got['providers'] as Map)['language'], 'deu');
    final vad = (got['sound'] as Map)['vad'] as Map;
    expect(vad['refine'], true);
    expect(vad['silence_duration_ms'], 900);
    expect(got['text'], isNotNull);
  });

  test('what is not a profile file is refused', () {
    final a = fresh();
    expect(a.imported([1, 2], fallbackTitle: 'New', providers: const []), isNull);
    expect(a.imported(jsonDecode('{"profile": {"title": "x"}}'), fallbackTitle: 'New', providers: const []), isNull);
    expect(a.imported(jsonDecode('{"sound": 1, "providers": {}}'), fallbackTitle: 'New', providers: const []), isNull);
    expect(a.list.length, 1);
  });
}
