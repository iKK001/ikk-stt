// User profiles: named bundles of the voice-specific settings (provider,
// language, correction, impaired-voice means, sound, trained words). The settings file keeps them under `profiles`; the top-level
// `providers`, `sound` and `text` sections are always the active profile's
// live copy, so the engine, the CLI and the other shells read them as
// before. AGPL-3.0-or-later.

import 'dart:convert';

import 'package:flutter/material.dart';

import 'sound_extras.dart';
import 'theme.dart';

const kDefaultProfileId = 'default';

/// What a profile file says it is (its `format` value).
const kProfileFileFormat = 'ikk-stt-profile';

/// The sections a profile owns; everything else is general.
const kProfileSections = ['providers', 'sound', 'text'];

/// Icons a profile can carry, by the name stored in the settings file.
const kProfileIcons = <String, IconData>{
  'person': Icons.person,
  'voice': Icons.record_voice_over,
  'mic': Icons.mic,
  'accessibility': Icons.accessibility_new,
  'work': Icons.work_outline,
  'home': Icons.home_outlined,
  'school': Icons.school_outlined,
  'medical': Icons.medical_services_outlined,
  'star': Icons.star_outline,
  'favorite': Icons.favorite_border,
};

/// Chip colours; the stored value is the index.
const kProfileColors = <Color>[
  brandBlue,
  Color(0xFF2E7D32),
  Color(0xFF6A1B9A),
  Color(0xFFEF6C00),
  Color(0xFFC62828),
  Color(0xFF00838F),
  Color(0xFF455A64),
];

IconData profileIcon(Map<String, dynamic> p) => kProfileIcons[p['icon']] ?? Icons.person;

Color profileColor(Map<String, dynamic> p) {
  final i = (p['color'] as num?)?.toInt() ?? 0;
  return kProfileColors[i.clamp(0, kProfileColors.length - 1)];
}

Map<String, dynamic> deepCopy(Map<String, dynamic> m) => jsonDecode(jsonEncode(m)) as Map<String, dynamic>;

/// The profile list inside a settings map.
class Profiles {
  Profiles(this.settings);

  final Map<String, dynamic> settings;

  Map<String, dynamic> get _section =>
      (settings['profiles'] ??= <String, dynamic>{'active': kDefaultProfileId, 'list': <dynamic>[]}) as Map<String, dynamic>;

  List<Map<String, dynamic>> get list {
    final l = (_section['list'] ??= <dynamic>[]) as List;
    return l.cast<Map<String, dynamic>>();
  }

  String get activeId => _section['active'] as String? ?? kDefaultProfileId;

  Map<String, dynamic>? byId(String id) => list.where((p) => p['id'] == id).firstOrNull;

  Map<String, dynamic> get active => byId(activeId) ?? list.first;

  bool get activeIsDefault => activeId == kDefaultProfileId;

  /// First run after the update: the built-in Default profile does not
  /// exist yet. Default is the clear-speech setup; when the file was in
  /// impaired mode, the current setup becomes a second profile and stays
  /// active, so nobody loses their tuning.
  void ensure({required String defaultTitle, required String defaultSubtitle, required String impairedTitle}) {
    if (byId(kDefaultProfileId) != null) return;
    final current = _sectionsOf(settings);
    final impaired = (current['sound'] as Map<String, dynamic>)['impaired_voice'] != false;
    final def = <String, dynamic>{
      'id': kDefaultProfileId,
      'title': defaultTitle,
      'subtitle': defaultSubtitle,
      'icon': 'person',
      'color': 0,
      ...deepCopy(current),
    };
    applyOriginal(def);
    list.insert(0, def);
    if (impaired) {
      final own = <String, dynamic>{
        'id': _newId(),
        'title': impairedTitle,
        'subtitle': '',
        'icon': 'voice',
        'color': 1,
        ...deepCopy(current),
      };
      list.add(own);
      _section['active'] = own['id'];
    } else {
      _section['active'] = kDefaultProfileId;
    }
  }

  /// A profile the program brings along that an earlier version had under
  /// another id ([spec] names that id and the title of then under `was`):
  /// the profile takes the new id where it stands, and the new title when
  /// it still has the one of then. Everything in it stays, and it stays
  /// the active one when it was. The former id when this was done (the
  /// caller moves what it keeps under the id), else null.
  String? renameAdded(Map<String, dynamic>? spec) {
    final was = spec?['was'];
    if (spec == null || was is! Map || byId(spec['id'] as String) != null) return null;
    final former = was['id'];
    final p = former is String ? byId(former) : null;
    if (p == null) return null;
    if (p['title'] == was['title']) p['title'] = spec['title'];
    p['id'] = spec['id'];
    if (activeId == former) _section['active'] = spec['id'];
    return former as String;
  }

  /// A profile the program brings along ([spec], see `addedProfile`): made
  /// once from Default's sections with the impaired-voice preset and the
  /// values of [spec] laid over it; not activated. It is made again when
  /// it was deleted; profiles named under `replaces` are removed for it.
  /// True when the list changed.
  bool ensureAdded(Map<String, dynamic>? spec) {
    final def = byId(kDefaultProfileId);
    if (spec == null || def == null || byId(spec['id'] as String) != null) return false;
    // Earlier shapes of the same profile go; one that was active stays so.
    var wasActive = false;
    for (final old in (spec['replaces'] as List?) ?? const []) {
      if (byId(old as String) == null) continue;
      wasActive = wasActive || activeId == old;
      delete(old);
    }
    final p = <String, dynamic>{
      'id': spec['id'],
      'title': spec['title'],
      'subtitle': spec['subtitle'] ?? '',
      'icon': spec['icon'] ?? 'star',
      'color': spec['color'] ?? 0,
      for (final s in kProfileSections)
        if (def[s] != null) s: deepCopy(def[s] as Map<String, dynamic>),
    };
    if (p['providers'] == null || p['sound'] == null) return false;
    final providers = p['providers'] as Map<String, dynamic>;
    if (spec['provider'] != null) providers['active'] = spec['provider'];
    if (spec['language'] != null) providers['language'] = spec['language'];
    final sound = p['sound'] as Map<String, dynamic>;
    sound['vad'] ??= <String, dynamic>{};
    applyVoicePreset(p, true);
    // A value that is a group of values is laid over the group that is there.
    deepCopy((spec['sound'] as Map<String, dynamic>?) ?? {}).forEach((k, v) {
      final has = sound[k];
      if (v is Map<String, dynamic> && has is Map<String, dynamic>) {
        has.addAll(v);
      } else {
        sound[k] = v;
      }
    });
    (sound['vad'] as Map<String, dynamic>).addAll((spec['vad'] as Map<String, dynamic>?) ?? {});
    final text = p['text'] as Map<String, dynamic>?;
    text?.addAll((spec['text'] as Map<String, dynamic>?) ?? {});
    list.add(p);
    if (wasActive) activate(p['id'] as String);
    return true;
  }

  /// The top-level sections (the live copy) into the active profile. The
  /// Default profile is always the plain setup: whatever a page wrote,
  /// the plain values are put back before storing.
  void storeActive() {
    final p = byId(activeId);
    if (p == null) return;
    if (activeId == kDefaultProfileId) applyOriginal(settings);
    for (final s in kProfileSections) {
      if (settings[s] != null) p[s] = deepCopy(settings[s] as Map<String, dynamic>);
    }
    // The stored Default entry too, so a file from before this rule is
    // plain after the first save, whichever profile is active.
    final def = byId(kDefaultProfileId);
    if (def != null && def['sound'] != null && def['providers'] != null) applyOriginal(def);
  }

  /// Make [id] the active profile: the current one is stored first, then
  /// the chosen one's sections become the top-level ones.
  void activate(String id) {
    final p = byId(id);
    if (p == null) return;
    storeActive();
    for (final s in kProfileSections) {
      if (p[s] != null) settings[s] = deepCopy(p[s] as Map<String, dynamic>);
    }
    _section['active'] = id;
  }

  /// A new profile, started from the active one's sections with the
  /// voice preset applied; not activated.
  Map<String, dynamic> create({
    required String title,
    String subtitle = '',
    String icon = 'voice',
    int color = 1,
    required bool impaired,
  }) {
    storeActive();
    final p = <String, dynamic>{
      'id': _newId(),
      'title': title,
      'subtitle': subtitle,
      'icon': icon,
      'color': color,
      ...deepCopy(_sectionsOf(settings)),
    };
    applyVoicePreset(p, impaired);
    list.add(p);
    return p;
  }

  /// Remove [id]; Default stays. Removing the active one activates Default.
  void delete(String id) {
    if (id == kDefaultProfileId) return;
    if (activeId == id) activate(kDefaultProfileId);
    list.removeWhere((p) => p['id'] == id);
  }

  /// The profile [id] as the content of a profile file: its name, icon,
  /// colour and the three sections in full (trained words included).
  /// No key is part of it (the keys are in the system's key store), nor
  /// the recorded start and stop commands (they stay on the device).
  Map<String, dynamic> exported(String id, {required String app, required int build}) {
    if (id == activeId) storeActive();
    final p = byId(id) ?? active;
    return {
      'format': kProfileFileFormat,
      'version': 1,
      'app': app,
      'build': build,
      'profile': deepCopy({
        for (final k in ['title', 'subtitle', 'icon', 'color', ...kProfileSections])
          if (p[k] != null) k: p[k],
      }),
    };
  }

  /// A new profile from the content of a profile file ([file], decoded
  /// JSON); null when it is not one. The file's values are laid over the
  /// plain setup, so a file that lacks a value (an older or a newer
  /// build wrote it) still gives a whole profile. It always becomes a
  /// personal profile with an id of its own, also when the file was made
  /// from a Default profile. A speech service this build does not have
  /// ([providers] lists the ones it has) gives way to the one in use.
  /// Added to the list, not activated; the caller saves, and takes the
  /// profile out again when the saving refuses it.
  Map<String, dynamic>? imported(Object? file, {required String fallbackTitle, required List<String> providers}) {
    if (file is! Map<String, dynamic>) return null;
    final inner = file['profile'];
    final src = inner is Map<String, dynamic> ? inner : file;
    if (src['sound'] is! Map<String, dynamic> || src['providers'] is! Map<String, dynamic>) return null;
    storeActive();
    final base = deepCopy(_sectionsOf(byId(kDefaultProfileId) ?? settings));
    for (final s in kProfileSections) {
      final from = src[s];
      if (from is! Map<String, dynamic>) continue;
      final to = base[s];
      base[s] = to is Map<String, dynamic> ? _laidOver(to, deepCopy(from)) : deepCopy(from);
    }
    final service = base['providers'] as Map<String, dynamic>;
    if (providers.isNotEmpty && !providers.contains(service['active'])) {
      service['active'] = (settings['providers'] as Map<String, dynamic>?)?['active'] ?? providers.first;
    }
    var title = src['title'] is String ? (src['title'] as String).trim() : '';
    if (title.isEmpty) title = fallbackTitle;
    final taken = {for (final p in list) p['title']};
    final wanted = title;
    for (var n = 2; taken.contains(title); n++) {
      title = '$wanted $n';
    }
    final color = src['color'];
    final p = <String, dynamic>{
      'id': _newId(),
      'title': title,
      'subtitle': src['subtitle'] is String ? src['subtitle'] : '',
      'icon': kProfileIcons.containsKey(src['icon']) ? src['icon'] : 'voice',
      'color': color is int ? color.clamp(0, kProfileColors.length - 1) : 1,
      ...base,
    };
    list.add(p);
    return p;
  }

  /// [over] laid over [base]: sections inside sections are merged, every
  /// other value of [over] takes the place of the one in [base].
  static Map<String, dynamic> _laidOver(Map<String, dynamic> base, Map<String, dynamic> over) {
    over.forEach((k, v) {
      final b = base[k];
      base[k] = (b is Map<String, dynamic> && v is Map<String, dynamic>) ? _laidOver(b, v) : v;
    });
    return base;
  }

  static String _newId() => 'p${DateTime.now().millisecondsSinceEpoch.toRadixString(36)}';

  static Map<String, dynamic> _sectionsOf(Map<String, dynamic> m) => {
        for (final s in kProfileSections)
          if (m[s] != null) s: m[s],
      };

  /// The Default profile's plain setup — the pipeline as it was before any
  /// tuning for particular voices: automatic gain and nothing else on the
  /// sound, live stream where the service offers one, otherwise 1.5 s
  /// pieces, a 0.9 s pause, no re-check, no agreed-words voting, no
  /// trained words. Everything else is personal and lives in the other
  /// profiles. [m] holds `providers`, `sound` and `text`.
  static void applyOriginal(Map<String, dynamic> m) {
    final sound = m['sound'] as Map<String, dynamic>;
    final vad = (sound['vad'] ??= <String, dynamic>{}) as Map<String, dynamic>;
    final providers = m['providers'] as Map<String, dynamic>;
    final options = (providers['options'] ??= <String, dynamic>{}) as Map<String, dynamic>;
    final provider = providers['active'] as String? ?? 'elevenlabs';
    final o = Map<String, dynamic>.from(options[provider] as Map<String, dynamic>? ?? {});
    sound['impaired_voice'] = false;
    sound['preamp_gain_db'] = 0.0;
    sound['agc'] = true;
    soundPlain(sound);
    vad['silence_duration_ms'] = 900;
    vad['chunk_interval_ms'] = 1500;
    vad['refine'] = false;
    vad['type_quick_text'] = false;
    vad['agreement'] = false;
    o['transfer'] = 'Streaming';
    options[provider] = o;
    final text = m['text'] as Map<String, dynamic>?;
    final training = text?['training'] as Map<String, dynamic>?;
    if (training != null) training['enabled'] = false;
  }

  /// The two presets for personal profiles. Each side writes its whole
  /// setup, so later experiments change only the impaired side. [m] holds
  /// `providers`, `sound` and `text` (a profile or the top-level settings).
  static void applyVoicePreset(Map<String, dynamic> m, bool impaired) {
    final sound = m['sound'] as Map<String, dynamic>;
    final vad = sound['vad'] as Map<String, dynamic>;
    final providers = m['providers'] as Map<String, dynamic>;
    final options = (providers['options'] ??= <String, dynamic>{}) as Map<String, dynamic>;
    final provider = providers['active'] as String? ?? 'elevenlabs';
    final o = Map<String, dynamic>.from(options[provider] as Map<String, dynamic>? ?? {});
    sound['impaired_voice'] = impaired;
    // Common to both: automatic gain.
    sound['agc'] = true;
    soundPreset(sound, impaired: impaired);
    if (impaired) {
      vad['chunk_interval_ms'] = 3000;
      vad['silence_duration_ms'] = 4000;
      vad['refine'] = true;
      vad['type_quick_text'] = true;
      vad['agreement'] = true;
      vad['agreement_step_ms'] = 1000;
      vad['agreement_windows'] = 4;
      vad['agreement_span_ms'] = 8000;
      o['transfer'] = 'Batch';
    } else {
      // v0.0.1(51), the release for clear speech.
      vad['chunk_interval_ms'] = 2000;
      vad['silence_duration_ms'] = 900;
      vad['refine'] = false;
      vad['agreement'] = false;
      o['transfer'] = 'Streaming';
    }
    options[provider] = o;
  }
}

/// A profile as a rounded chip: icon in its colour, title, subtitle.
class ProfileChip extends StatelessWidget {
  const ProfileChip({
    super.key,
    required this.profile,
    required this.selected,
    required this.onTap,
    this.compact = false,
  });

  final Map<String, dynamic> profile;
  final bool selected;
  final VoidCallback onTap;
  /// Phone row: narrower, subtitle under the title in one line.
  final bool compact;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final color = profileColor(profile);
    final title = profile['title'] as String? ?? '';
    final subtitle = profile['subtitle'] as String? ?? '';
    return Semantics(
      button: true,
      selected: selected,
      label: subtitle.isEmpty ? title : '$title, $subtitle',
      child: Material(
        color: selected ? color.withValues(alpha: 0.14) : scheme.surface,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(16),
          side: BorderSide(color: selected ? color : scheme.outlineVariant, width: selected ? 2 : 1),
        ),
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          onTap: onTap,
          child: Padding(
            padding: EdgeInsets.symmetric(horizontal: compact ? 12 : 14, vertical: compact ? 8 : 10),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Container(
                  width: compact ? 36 : 40,
                  height: compact ? 36 : 40,
                  decoration: BoxDecoration(color: color, borderRadius: BorderRadius.circular(12)),
                  child: Icon(profileIcon(profile), color: Colors.white, size: compact ? 20 : 22),
                ),
                const SizedBox(width: 10),
                ConstrainedBox(
                  constraints: BoxConstraints(maxWidth: compact ? 140 : 170),
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(title,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: Theme.of(context).textTheme.titleSmall?.copyWith(fontWeight: FontWeight.w600)),
                      if (subtitle.isNotEmpty)
                        Text(subtitle,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: Theme.of(context).textTheme.bodySmall?.copyWith(color: scheme.onSurfaceVariant)),
                    ],
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

/// The "+" chip that starts the profile wizard.
class AddProfileChip extends StatelessWidget {
  const AddProfileChip({super.key, required this.label, required this.onTap, this.compact = false});

  final String label;
  final VoidCallback onTap;
  final bool compact;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Semantics(
      button: true,
      label: label,
      child: Material(
        color: scheme.surface,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(16),
          side: BorderSide(color: scheme.outlineVariant),
        ),
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          onTap: onTap,
          child: Padding(
            padding: EdgeInsets.symmetric(horizontal: compact ? 12 : 14, vertical: compact ? 8 : 10),
            child: Row(mainAxisSize: MainAxisSize.min, children: [
              Container(
                width: compact ? 36 : 40,
                height: compact ? 36 : 40,
                decoration: BoxDecoration(
                  borderRadius: BorderRadius.circular(12),
                  border: Border.all(color: scheme.primary, width: 2),
                ),
                child: Icon(Icons.add, color: scheme.primary, size: compact ? 20 : 22),
              ),
              if (!compact) ...[
                const SizedBox(width: 10),
                Text(label, style: Theme.of(context).textTheme.titleSmall?.copyWith(color: scheme.primary)),
              ],
            ]),
          ),
        ),
      ),
    );
  }
}
