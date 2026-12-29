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

  test('a profile the program brings along is made once beside Default', () {
    final p = fresh();
    final spec = <String, dynamic>{
      'id': 'own_1',
      'title': 'Own 1',
      'subtitle': 'Service',
      'provider': 'elevenlabs',
      'sound': {'extra': true},
      'vad': {'silence_duration_ms': 4000},
      'text': {'live_correction': false},
    };
    expect(p.ensureAdded(null), isFalse);
    expect(p.ensureAdded(spec), isTrue);
    expect(p.ensureAdded(spec), isFalse);
    final own = p.byId('own_1')!;
    expect(own['title'], 'Own 1');
    expect((own['providers'] as Map)['active'], 'elevenlabs');
    expect(((own['providers'] as Map)['options'] as Map)['elevenlabs'], {'transfer': 'Batch'});
    final sound = own['sound'] as Map;
    expect(sound['impaired_voice'], isTrue);
    expect(sound['extra'], isTrue);
    expect((sound['vad'] as Map)['silence_duration_ms'], 4000);
    expect((own['text'] as Map)['live_correction'], isFalse);
    // Default and the active profile stay as they were.
    expect(p.activeId, isNot('own_1'));
    expect((p.byId(kDefaultProfileId)!['providers'] as Map)['active'], 'deepgram');
    // A later shape replaces the earlier one and stays active when that was.
    p.activate('own_1');
    expect(p.ensureAdded({...spec, 'id': 'own_1b', 'replaces': ['own_1'], 'sound': {'vad': {'refine': false}}}), isTrue);
    expect(p.byId('own_1'), isNull);
    expect(p.activeId, 'own_1b');
    final vad = (p.byId('own_1b')!['sound'] as Map)['vad'] as Map;
    expect(vad['refine'], isFalse);
    expect(vad['silence_duration_ms'], 4000);
  });

  test('a profile the program brings along takes a new id and title where it stands', () {
    final p = fresh();
    final old = <String, dynamic>{'id': 'own_1', 'title': 'Own 1', 'provider': 'elevenlabs'};
    final spec = <String, dynamic>{
      ...old,
      'id': 'other_1',
      'title': 'Other 1',
      'was': {'id': 'own_1', 'title': 'Own 1'},
    };
    // Nothing to rename on a first start: the profile is made under the new id.
    expect(fresh().renameAdded(spec), isNull);
    expect(p.renameAdded(old), isNull);
    expect(p.ensureAdded(old), isTrue);
    // What the person changed in it stays, and it stays the active one.
    (p.byId('own_1')!['sound'] as Map)['marked'] = true;
    p.activate('own_1');
    final places = p.list.map((q) => q['id']).toList();
    expect(p.renameAdded(spec), 'own_1');
    expect(p.byId('own_1'), isNull);
    expect(p.activeId, 'other_1');
    expect(p.byId('other_1')!['title'], 'Other 1');
    expect((p.byId('other_1')!['sound'] as Map)['marked'], isTrue);
    expect(p.list.map((q) => q['id']).toList(), [for (final id in places) id == 'own_1' ? 'other_1' : id]);
    // Done once: afterwards neither renamed nor made a second time.
    expect(p.renameAdded(spec), isNull);
    expect(p.ensureAdded(spec), isFalse);
    expect(p.list.where((q) => q['id'] == 'other_1').length, 1);
    // A title the person gave it is kept.
    final q = fresh();
    q.ensureAdded(old);
    q.byId('own_1')!['title'] = 'Mine';
    expect(q.renameAdded(spec), 'own_1');
    expect(q.byId('other_1')!['title'], 'Mine');
  });
}
