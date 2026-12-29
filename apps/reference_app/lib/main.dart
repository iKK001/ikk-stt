// ikk-stt reference app. Thin shell over the Rust engine: user profiles
// (provider, language, correction, voice rhythm, sound, trained words),
// general settings (app language, microphone, floating button), the text of
// earlier sessions, API keys in the keychain, consent dialog before audio
// leaves the device, dictation into the focused app with the automatic
// fallback window. AGPL-3.0-or-later.

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:desktop_drop/desktop_drop.dart';
import 'package:file_picker/file_picker.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart' show kPrimaryButton;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:ikk_core_flutter/ikk_core_flutter.dart';
import 'package:path_provider/path_provider.dart';
import 'package:url_launcher/url_launcher.dart';

import 'sound_extras.dart';
import 'theme.dart';
import 'ui_strings.dart';
import 'app_name.dart';
import 'earlier_keys.dart';
import 'platform_extras.dart';
import 'profiles.dart';
import 'keyboard_bridge.dart';
import 'background.dart';
import 'position_info.dart';
import 'privacy_policy.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  await RustLib.init();
  runApp(const IkkApp());
}

class IkkApp extends StatelessWidget {
  const IkkApp({super.key});

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: appName,
      theme: ikkTheme(),
      home: const HomeScreen(),
      debugShowCheckedModeBanner: false,
    );
  }
}

const kLanguages = {
  'deu': 'Deutsch',
  'gsw': 'Schweizerdeutsch',
  'eng': 'English',
  'fra': 'Français',
  'ita': 'Italiano',
  '': 'Auto',
};

class HomeScreen extends StatefulWidget {
  const HomeScreen({super.key});

  @override
  State<HomeScreen> createState() => _HomeScreenState();
}

class _HomeScreenState extends State<HomeScreen> {
  final _engine = IkkEngine.create();
  final _secure = createSecureStorage();
  StreamSubscription<String>? _events;

  late String _settingsPath;
  late String _consentPath;
  // Plain file of earlier versions; moved into _voiceFile once.
  late String _voicePath;
  // The recorded voice commands, encrypted; the key is in the secure store.
  // One file per profile ("trained with the profile's voice"); the Default
  // profile keeps the file name of earlier versions.
  late String _voiceDir;
  String get _voiceFile => _voiceFileOf(_profiles.activeId);
  String _voiceFileOf(String id) => id == kDefaultProfileId
      ? '$_voiceDir${Platform.pathSeparator}voice_commands.bin'
      : '$_voiceDir${Platform.pathSeparator}voice_commands_$id.bin';
  late String _uiPath;
  Map<String, dynamic> _settings = {};
  List<String> _providers = [];
  List<InputDevice> _mics = [];
  final _keyCtl = TextEditingController();
  // Azure keys belong to a region (where the Speech resource was created).
  final _regionCtl = TextEditingController(text: 'switzerlandnorth');
  final _replayCtl = TextEditingController();
  static const _replayPrefix = 'file:';
  bool _keyStored = false;
  // Last four characters of the stored key, so the user can tell which key
  // it is; null when none is stored. Set when the secure store failed.
  String? _keyTail;
  String? _keyReadError;

  /// Where flutter_secure_storage keeps keys on this platform.
  String get _keyStoreName {
    if (Platform.isMacOS || Platform.isIOS) return _t['storeKeychain'];
    if (Platform.isWindows) return _t['storeWindows'];
    return _t['storeGeneric'];
  }

  void _rememberKeyTail(String credential) {
    final key = _provider == 'azure' ? credential.substring(credential.indexOf(':') + 1) : credential;
    _keyTail = key.isEmpty ? null : key.substring(key.length > 4 ? key.length - 4 : 0);
  }

  String _state = 'Idle';
  double _level = -90;
  bool _speech = false;
  String _interim = '';
  final List<String> _finals = [];
  final _trainCtl = TextEditingController();
  // Tap-to-teach: selected stretch of the last recognised text.
  int? _teachFrom;
  int? _teachTo;
  int _teachFinals = -1;
  String? _fallbackReason;
  String _fallbackText = '';
  /// What did not go as asked in this run of the app, newest first: the
  /// engine's and the speech service's own messages. Kept in memory only
  /// (no log, no dictated text); shown as a list that opens, and copied
  /// together with the settings for the makers.
  final List<_Note> _notes = [];
  static const _notesMax = 50;

  /// Every message that used to be shown in red goes to the notes.
  // ignore: avoid_setters_without_getters
  set _error(String? message) {
    if (message == null || message.isEmpty) return;
    if (_notes.isNotEmpty && _notes.first.text == message) {
      _notes.first
        ..times += 1
        ..at = DateTime.now();
      return;
    }
    _notes.insert(0, _Note(DateTime.now(), message));
    if (_notes.length > _notesMax) _notes.removeLast();
  }

  /// The notes and, below them, the settings report: what the makers
  /// need when something did not work well.
  String _notesReport() => [
        'Notes of this run (newest first):',
        for (final n in _notes) '${n.clock}  ${n.text}${n.times > 1 ? '  (×${n.times})' : ''}',
        if (_recordedMs > 0) 'Audio: recorded ${_clock(_recordedMs)}, sent ${_clock(_uploadedMs)}',
        'State: $_state',
        '',
        _settingsReport(),
      ].join('\n');
  // Audio sent to the provider against audio recorded (this session).
  int _uploadedMs = 0;
  int _recordedMs = 0;
  String _suggestion = '';

  // ------------------------------------------------ shell
  Profiles get _profiles => Profiles(_settings);
  /// 0 profiles, 1 general.
  int _tab = 0;
  static const _wizardSteps = 6;
  /// Open wizard: step index, the profile it edits, whether it was just
  /// created (cancel deletes it) and which profile was active before.
  int? _wizardStep;
  String? _wizardId;
  bool _wizardNew = false;
  String? _wizardPrevActive;
  final _nameCtl = TextEditingController();
  final _subCtl = TextEditingController();
  /// A file is held over the window (desktop): the profile list shows
  /// where it goes.
  bool _dropping = false;
  bool get _mobile => Platform.isIOS || Platform.isAndroid;

  @override
  void initState() {
    super.initState();
    _init();
  }

  /// The next correction range; the engine answers with `CorrectionRange`,
  /// which is saved and shown.
  void _nextRange() {
    if (_settings.isEmpty) return;
    try {
      _engine.nextCorrectionRange();
    } catch (e) {
      _snack('$e');
    }
  }

  /// The string key of a correction range's name.
  static String _rangeKey(String range) => switch (range) {
        'click_to_click' => 'rangeClickToClick',
        'single_word' => 'rangeWord',
        'word_suggestions' => 'rangeSuggest',
        'whole_text' => 'rangeWholeText',
        _ => 'rangeCursorToEnd',
      };

  Future<void> _init() async {
    // Before the first key is read.
    await adoptEarlierKeys();
    final dir = configDir() ?? (await getApplicationSupportDirectory()).path;
    _settingsPath = '$dir${Platform.pathSeparator}settings.json';
    _consentPath = '$dir${Platform.pathSeparator}consent.json';
    _voicePath = '$dir${Platform.pathSeparator}voice_commands.json';
    // Windows: %LOCALAPPDATA%, so the recordings never roam to other PCs.
    _voiceDir = localDataDir() ?? dir;
    _uiPath = '$dir${Platform.pathSeparator}ui.json';
    // The general settings first: nothing may read or save them before.
    await _loadUi();
    // An earlier version kept the text of the last sessions in a folder
    // "history"; nothing is kept any more, and what was kept is removed.
    try {
      final old = Directory('$dir${Platform.pathSeparator}history');
      if (await old.exists()) await old.delete(recursive: true);
    } catch (_) {}
    // The very first start: no settings yet.
    final fresh = !await File(_settingsPath).exists();
    _settings = jsonDecode(await settingsLoad(path: _settingsPath)) as Map<String, dynamic>;
    // Out of the box the dictation language is the device's language,
    // where the list has it; every other language is detected by the
    // speech service ("Auto").
    if (fresh) {
      (_settings['providers'] as Map<String, dynamic>)['language'] = switch (Platform.localeName.toLowerCase().split(RegExp('[_.-]')).first) {
        'de' || 'gsw' => 'deu',
        'en' => 'eng',
        'fr' => 'fra',
        'it' => 'ita',
        _ => '',
      };
    }
    // First start after the update: the profile list is built from the
    // settings as they are (see Profiles.ensure).
    final hadProfiles = _profiles.byId(kDefaultProfileId) != null;
    _profiles.ensure(
      defaultTitle: _t['defaultProfile'],
      defaultSubtitle: _t['defaultProfileSub'],
      impairedTitle: _t['impairedProfileTitle'],
    );
    // A profile the program brings along may have a new id since an
    // earlier version: it keeps its place, and the start and stop commands
    // recorded for it go on under the new id.
    final addedSpec = addedProfile();
    final formerId = _profiles.renameAdded(addedSpec);
    if (formerId != null) {
      try {
        final recorded = File(_voiceFileOf(formerId));
        if (await recorded.exists()) await recorded.rename(_voiceFileOf(addedSpec!['id'] as String));
      } catch (_) {}
    }
    final added = _profiles.ensureAdded(addedSpec) || formerId != null;
    // The speech service the program gives the Default profile: set once
    // (the mark is kept with the profile), so a later choice of the
    // person stays. The other profiles keep their service.
    var serviceSet = false;
    final def = _profiles.byId(kDefaultProfileId);
    final defSound = def?['sound'] as Map<String, dynamic>?;
    if (defaultProfileProvider != null && def != null && defSound != null && defSound['default_provider_set'] != defaultProfileProvider) {
      (def['providers'] as Map<String, dynamic>)['active'] = defaultProfileProvider;
      defSound['default_provider_set'] = defaultProfileProvider;
      if (_profiles.activeIsDefault) {
        (_settings['providers'] as Map<String, dynamic>)['active'] = defaultProfileProvider;
        (_settings['sound'] as Map<String, dynamic>)['default_provider_set'] = defaultProfileProvider;
      }
      serviceSet = true;
    }
    if (!hadProfiles || added || serviceSet) {
      try {
        await settingsSave(path: _settingsPath, json: jsonEncode(_settings));
      } catch (_) {}
    }
    _providers = about().providers;
    try {
      _engine.loadConsent(consentJson: await consentLoad(path: _consentPath));
    } catch (_) {}
    try {
      _mics = await listMics();
    } catch (_) {}
    await _loadKey();
    await _loadLtKey();
    await _loadCorrectorKey('openai');
    await _loadCorrectorKey('anthropic');
    _events = _engine.events().listen(_onEvent);
    settingsRule(_settings);
    _engine.rememberSettings(settingsJson: jsonEncode(_settings));
    await _loadVoice();
    await _loadFloating();
    await _loadBackground();
    await _applyButtonPosition();
    _listenKeyboard();
    if (mounted) setState(() {});
  }

  /// iOS: the iKK keyboard asks for dictation, replacement and correction;
  /// text and answers go back to it.
  void _listenKeyboard() {
    if (!KeyboardBridge.supported) return;
    KeyboardBridge.setCorrectionRange(_text['correction_range'] as String? ?? 'cursor_to_end');
    KeyboardBridge.listen((cmd, original, all) {
      switch (cmd) {
        case 'start':
          if (!_listening) _start();
        case 'stop':
          if (_listening) _stop();
        case 'replace':
          try {
            _engine.replaceByVoiceHost(settingsJson: jsonEncode(_settings), original: original);
          } catch (e) {
            KeyboardBridge.done(false);
            _snack('$e');
          }
        case 'correct':
          try {
            _engine.correctHost(settingsJson: jsonEncode(_settings), original: original);
          } catch (e) {
            KeyboardBridge.done(false);
            _snack('$e');
          }
        case 'suggest':
          // Word suggestions for the text marked in the keyboard's field.
          try {
            _engine.suggestHost(
              settingsJson: jsonEncode(_settings),
              original: original,
              before: all['before'] as String? ?? '',
              after: all['after'] as String? ?? '',
            );
          } catch (e) {
            KeyboardBridge.status('$e');
          }
        case 'choose':
          // The suggestion tapped on the keyboard: the engine shapes it
          // for its place and answers with the text to put in.
          try {
            _engine.applyChoice(text: original);
          } catch (e) {
            KeyboardBridge.done(false);
            _snack('$e');
          }
        case 'next_range':
          // A range button outside the floating panel.
          _nextRange();
        default:
          break;
      }
    });
  }

  String get _provider => (_settings['providers']?['active'] as String?) ?? 'deepgram';

  /// The app's own language (settings `app.language`, ISO 639-3; '' = English).
  String get _appLanguage => ((_settings['app'] as Map<String, dynamic>?)?['language'] as String?) ?? '';
  UiStrings get _t => UiStrings.of(_appLanguage);

  Future<void> _loadKey() async {
    String k = '';
    _keyReadError = null;
    try {
      k = await _secure.read(key: 'api_key:$_provider') ?? '';
    } catch (e) {
      _keyReadError = '$e';
    }
    if (_provider == 'azure' && k.isNotEmpty) {
      final i = k.indexOf(':');
      if (i > 0) {
        _regionCtl.text = k.substring(0, i);
      } else {
        // Saved before the region field existed: add the region shown.
        k = '${_regionCtl.text.trim()}:$k';
      }
    }
    _keyStored = k.isNotEmpty;
    _keyTail = null;
    if (k.isNotEmpty) {
      _engine.setCredential(provider: _provider, secret: k);
      _rememberKeyTail(k);
    }
    _keyCtl.text = '';
  }

  Future<void> _removeKey() async {
    _engine.setCredential(provider: _provider, secret: '');
    try {
      await _secure.delete(key: 'api_key:$_provider');
      _snack(_t.keyRemoved(_provider));
    } catch (e) {
      _snack(_t.fmt('keyRemoveFailed', {'e': e}));
    }
    setState(() {
      _keyStored = false;
      _keyTail = null;
    });
  }

  /// Azure: "REGION:KEY" from the two fields. A pasted "REGION:KEY" is
  /// kept; an empty key field with a stored key changes only the region.
  Future<String?> _azureCredential(String key) async {
    final region = _regionCtl.text.trim().toLowerCase();
    if (key.contains(':')) return key;
    if (!RegExp(r'^[a-z0-9]+$').hasMatch(region)) {
      _snack(_t['azureRegionMissing']);
      return null;
    }
    if (key.isEmpty) {
      String stored = '';
      try {
        stored = await _secure.read(key: 'api_key:azure') ?? '';
      } catch (_) {}
      final i = stored.indexOf(':');
      key = i >= 0 ? stored.substring(i + 1) : stored;
      if (key.isEmpty) return null;
    }
    return '$region:$key';
  }

  Future<void> _saveKey() async {
    var k = _keyCtl.text.trim();
    if (_provider == 'azure') {
      final c = await _azureCredential(k);
      if (c == null) return;
      k = c;
    }
    if (k.isEmpty) return;
    // The engine gets the key first; keychain storage is best effort.
    _engine.setCredential(provider: _provider, secret: k);
    try {
      await _secure.write(key: 'api_key:$_provider', value: k);
      _keyReadError = null;
      _snack(_t.keySaved(_keyStoreName));
    } catch (e) {
      _snack(_t.fmt('keyRunOnly', {'e': e}));
    }
    setState(() {
      _keyStored = true;
      _rememberKeyTail(k);
      _keyCtl.text = '';
    });
    if (_correctorKeyCtls.containsKey(_provider)) await _loadCorrectorKey(_provider);
  }

  Future<void> _saveSettings() async {
    settingsRule(_settings);
    _profiles.storeActive();
    final json = jsonEncode(_settings);
    try {
      await settingsSave(path: _settingsPath, json: json);
      _engine.rememberSettings(settingsJson: json);
    } catch (e) {
      _snack(_t.settingsNotSaved('$e'));
      return;
    }
    _syncSuggestions();
    _applyVoice();
    setState(() {});
  }

  void _onEvent(String raw) {
    final ev = jsonDecode(raw);
    if (ev is String) {
      if (ev == 'PermissionRequired') _snack(_t.permissionNeeded);
      return;
    }
    final m = ev as Map<String, dynamic>;
    final key = m.keys.first;
    final v = m[key];
    setState(() {
      switch (key) {
        case 'Level':
          _level = (v as num).toDouble();
        case 'State':
          if (_state == 'Idle' && v != 'Idle') {
            // A new session: its usage starts at zero.
            _uploadedMs = 0;
            _recordedMs = 0;
          }
          KeyboardBridge.setListening(v == 'Listening' || v == 'Finishing');
          _state = v as String;
          if (_state == 'Idle') {
            _interim = '';
            _speech = false;
          }
        case 'Speech':
          _speech = v as bool;
        case 'Transcript':
          final t = v as Map<String, dynamic>;
          if (t.containsKey('Interim')) _interim = t['Interim'] as String;
          if (t.containsKey('Final')) {
            _interim = '';
            _finals.add(t['Final'] as String);
            // Test builds: the typed text in the device log (adb logcat, tag flutter).
            if (kDebugMode) debugPrint('ikk final [${DateTime.now().toIso8601String()}]: ${t['Final']}');
            if (_fallbackReason != null) _fallbackText = '${_fallbackText.trimRight()} ${t['Final']}'.trim();
          }
          if (t.containsKey('Replace')) {
            // Live correction or batch pass: the text so far, corrected.
            _finals
              ..clear()
              ..add(t['Replace'] as String);
          }
          if (t.containsKey('Error')) _error = 'Provider: ${t['Error']}';
          if (t.containsKey('Usage')) {
            final u = t['Usage'] as Map<String, dynamic>;
            _uploadedMs = (u['uploaded_ms'] as num).toInt();
            _recordedMs = (u['recorded_ms'] as num).toInt();
          }
        case 'ConsentRequired':
          _askConsent(v as Map<String, dynamic>);
        case 'VoiceStandby':
          _voiceStandby = v as bool;
        case 'VoiceHeard':
          _voiceHeard = _describeHeard(v as Map<String, dynamic>);
        case 'VoiceStandbyLevel':
          _standbyLevel = (v as num).toDouble();
        case 'VoiceCommand':
          _snack(v == 'Start' ? _t.voiceStart : _t.voiceStop);
        case 'SetupRequired':
          _askSetup(v as Map<String, dynamic>);
        case 'ConsentChanged':
          consentSave(path: _consentPath, json: jsonEncode(v));
        case 'FallbackRequired':
          final f = v as Map<String, dynamic>;
          _fallbackReason = f['reason'].toString();
          _fallbackText = f['carried_text'] as String;
          _error = 'typing into the program stopped: $_fallbackReason';
        case 'Transferred':
          _fallbackReason = null;
          _fallbackText = '';
          _snack(_t.insertedIntoTarget);
        case 'Error':
          // Word suggestions say why in the app's language, as a short note.
          final message = v as String;
          if (message == 'suggestions: need-ai-corrector') {
            _snack(_t['buttonHint10']);
            KeyboardBridge.status(_t['buttonHint10']);
          } else if (message == 'suggestions: nothing-marked') {
            _snack(_t['buttonHint7']);
            KeyboardBridge.status(_t['buttonHint7']);
          } else if (message.startsWith('suggestions:')) {
            _error = message;
            KeyboardBridge.status(message);
          } else {
            _error = message;
          }
        case 'Suggestion':
          _suggestion = v as String;
        case 'Corrected':
          final c = v as Map<String, dynamic>;
          _snack(_t[c['changed'] == true ? 'corrected' : 'nothingToCorrect']);
          KeyboardBridge.done(c['changed'] == true);
        case 'CorrectionMode':
          // The switch on the floating panel: remembered for the next start.
          _ui['correction_mode'] = (v as Map<String, dynamic>)['audio'] == true ? 'audio' : 'ai';
          _saveUi();
        case 'CorrectionRange':
          // The range button: the range moved on; saved like a choice on
          // the profile page.
          final range = (v as Map<String, dynamic>)['range'] as String? ?? 'cursor_to_end';
          _text['correction_range'] = range;
          KeyboardBridge.setCorrectionRange(range);
          _saveSettings();
          _snack(_t.fmt('rangeNow', {'r': _t[_rangeKey(range)]}));
        case 'ReplaceListening':
          _snack(_t.fmt('replaceListening', {'s': (v as Map<String, dynamic>)['original']}));
        case 'Replaced':
          final r = v as Map<String, dynamic>;
          _snack(r['changed'] == true ? _t.fmt('replaced', {'f': r['from'], 't': r['to']}) : _t['replacedNone']);
          KeyboardBridge.done(r['changed'] == true);
        case 'WordChoices':
          // The keyboard offers them (the floating buttons show their own list).
          final found = [for (final c in ((v as Map<String, dynamic>)['choices'] as List? ?? const [])) '$c'];
          KeyboardBridge.choices(found);
        case 'HostReplace':
          KeyboardBridge.replace((v as Map<String, dynamic>)['text'] as String? ?? '');
        case 'HostText':
          KeyboardBridge.text((v as Map<String, dynamic>)['text'] as String? ?? '');
        case 'CommandRefused':
          _snack(_t.commandRefused(v as String));
        case 'CommandHeard':
          _snack(_t.commandDone(v as String));
        case 'FloatingMoved':
          // Dragged by hand: that is where they open next time, and no
          // saved position is "the chosen one" any more.
          // With the anchor (nearest screen edges) when the panel names it.
          final m = v as Map<String, dynamic>;
          _ui['button_position'] = {
            'x': (m['x'] as num).toDouble(),
            'y': (m['y'] as num).toDouble(),
            if (m['dx'] is num && m['dy'] is num) ...{
              'right': m['right'] == true,
              'dx': (m['dx'] as num).toDouble(),
              'bottom': m['bottom'] == true,
              'dy': (m['dy'] as num).toDouble(),
              if (m['rx'] is num) 'rx': (m['rx'] as num).toDouble(),
              if (m['ry'] is num) 'ry': (m['ry'] as num).toDouble(),
            },
          };
          _ui.remove('position_selected');
          _saveUi();
        case 'Command':
          break;
        default:
          break;
      }
    });
  }

  /// Services whose consent question was asked because they were chosen
  /// in the settings (not because a dictation started).
  final _consentAtChoice = <String>{};

  /// A service was chosen in a dropdown: its consent question comes now,
  /// while the app is in front, not at the first dictation.
  void _askConsentAtChoice(String id) {
    _consentAtChoice.add(id);
    try {
      _engine.askConsent(provider: id);
    } catch (_) {
      _consentAtChoice.remove(id);
    }
    // No question came (allowed already, or nothing is sent to it): a
    // later question for it is then one a dictation asked.
    Future<void>.delayed(const Duration(seconds: 5), () => _consentAtChoice.remove(id));
  }

  Future<void> _askConsent(Map<String, dynamic> r) async {
    // Asked at the choice: allowing it starts no dictation.
    final atChoice = _consentAtChoice.remove(r['id']);
    final usesList = (r['uses'] as List).cast<String>();
    final uses = usesList.join(', ');
    // A text checker gets the dictated text, not the recordings.
    final textOnly = usesList.every((u) => u == 'Correction');
    // Asked by the core, often while another program is in front (the
    // floating button, a spoken start): the app's window comes to the
    // front and stays above the others until the question is answered.
    setAppOnTop(top: true);
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(_t.fmt(textOnly ? 'consentTitleText' : 'consentTitleAudio', {'p': r['name']})),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(_t.fmt(textOnly ? 'consentBodyText' : 'consentBodyAudio', {'p': r['name'], 'u': uses})),
            const SizedBox(height: 12),
            TextButton(
              // The page opens in the browser: that must not be covered.
              onPressed: () {
                setAppOnTop(top: false);
                launchUrl(Uri.parse(r['privacy_url'] as String));
              },
              child: Text(_t['privacyPolicy']),
            ),
          ],
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx, false), child: Text(_t['deny'])),
          FilledButton(onPressed: () => Navigator.pop(ctx, true), child: Text(_t['allow'])),
        ],
      ),
    );
    setAppOnTop(top: false);
    if (ok == true) {
      _engine.grantConsent(provider: r['id'] as String);
      // A text checker's consent (live correction, correction button):
      // the engine goes on by itself; only audio consent came from a start.
      if (!textOnly && !atChoice) _start();
    } else {
      _engine.denyConsent(provider: r['id'] as String);
    }
  }

  // ------------------------------------------------ floating button

  final bool _floatingSupported = floatingButtonSupported();
  // Shell preferences outside the engine's settings file (ui.json).
  Map<String, dynamic> _ui = {};

  bool _uiLoaded = false;

  /// Read ui.json once. What the file holds wins over anything put into
  /// `_ui` before it was read (an empty list a getter created), so an
  /// early touch can never make the stored settings look absent.
  Future<void> _loadUi() async {
    if (_uiLoaded) return;
    _uiLoaded = true;
    try {
      final f = File(_uiPath);
      if (await f.exists()) {
        _ui = {..._ui, ...jsonDecode(await f.readAsString()) as Map<String, dynamic>};
      }
    } catch (_) {}
  }

  /// Never before the file was read: a save would wipe what it holds.
  Future<void> _saveUi() async {
    await _loadUi();
    try {
      await File(_uiPath).writeAsString(jsonEncode(_ui));
    } catch (_) {}
  }

  /// The buttons are always there on the platforms that have them: the
  /// microphone and the correction button are the way to work without
  /// the window. (An earlier switch could hide them; its stored value is
  /// no longer read.)
  Future<void> _loadFloating() async {
    if (!_floatingSupported) return;
    await _loadUi();
    _engine.showFloatingButton(show_: true);
    if (_shrinkSupported) _engine.setFloatingSize(sizePercent: _buttonSize, growthPercent: _buttonGrowth);
    if (_shrinkSupported) _engine.setFloatingShrink(on_: _shrinkButtons);
    _sendButtonHints();
    if (_shrinkSupported) _engine.setCorrectionMode(audio: _ui['correction_mode'] == 'audio');
  }

  /// The lines of help the floating buttons show after the start button
  /// (what to click, when to speak), in the app's language.
  void _sendButtonHints() {
    if (!_shrinkSupported) return;
    _engine.setFloatingHints(hints: [for (var i = 0; i < 12; i++) _t['buttonHint$i']]);
  }

  /// Desktop buttons can shrink away from the mouse (ui.json
  /// `button_shrink`, on unless switched off).
  bool get _shrinkSupported => Platform.isMacOS || Platform.isWindows;
  bool get _shrinkButtons => _ui['button_shrink'] as bool? ?? true;

  /// The desktop buttons' plain size in percent (ui.json `button_size`)
  /// — the size with the mouse away — and how much larger than that they
  /// are under the mouse (`button_grow`, percent).
  static const _defaultButtonSize = 72, _defaultButtonGrowth = 60;
  int get _buttonSize => (_ui['button_size'] as num?)?.round() ?? _defaultButtonSize;
  int get _buttonGrowth => (_ui['button_grow'] as num?)?.round() ?? _defaultButtonGrowth;

  /// Shown at once; written to ui.json when `save` (the slider let go).
  Future<void> _setButtonSize({int? size, int? growth, bool save = true}) async {
    if (size != null) _ui['button_size'] = size;
    if (growth != null) _ui['button_grow'] = growth;
    _engine.setFloatingSize(sizePercent: _buttonSize, growthPercent: _buttonGrowth);
    if (save) {
      // The buttons grew around their centre, so their corner moved: that
      // is where they were left (the panel resizes a moment later).
      await Future<void>.delayed(const Duration(milliseconds: 150));
      final now = await _currentButtonPosition();
      if (now != null) _ui['button_position'] = now;
      await _saveUi();
    }
    if (mounted) setState(() {});
  }

  /// A percent slider with its value in the title and a button back to
  /// the default.
  Widget _percentSlider({
    required String title,
    String? body,
    required int value,
    required int min,
    required int max,
    required int standard,
    required bool enabled,
    required void Function(int v, bool save) onChanged,
  }) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        const SizedBox(height: 8),
        Text(title),
        if (body != null) Text(body, style: Theme.of(context).textTheme.bodySmall),
        Row(children: [
          Expanded(
            child: Slider(
              value: value.clamp(min, max).toDouble(),
              min: min.toDouble(),
              max: max.toDouble(),
              divisions: (max - min) ~/ 5,
              label: '$value %',
              onChanged: enabled ? (v) => onChanged(v.round(), false) : null,
              onChangeEnd: enabled ? (v) => onChanged(v.round(), true) : null,
            ),
          ),
          TextButton(
            onPressed: enabled && value != standard ? () => onChanged(standard, true) : null,
            child: Text('${_t['defaultValue']} ($standard %)'),
          ),
        ]),
      ],
    );
  }

  // ------------------------------------------------ button positions

  bool get _buttonsMovable => _floatingSupported || Platform.isAndroid;

  List<Map<String, dynamic>> get _savedPositions =>
      ((_ui['positions'] ??= <dynamic>[]) as List).cast<Map<String, dynamic>>();

  /// Where the buttons are right now: x, y (screen points; Android:
  /// layout x, y) and, on the desktop, the anchor — the distances to the
  /// two nearest screen edges (`right`, `dx`, `bottom`, `dy`).
  Future<Map<String, dynamic>?> _currentButtonPosition() async {
    if (Platform.isAndroid) {
      final p = await hostButtonPosition();
      return p == null ? null : {'x': p[0], 'y': p[1]};
    }
    if (!_floatingSupported) return null;
    final p = _engine.floatingPosition();
    if (p.length < 2) return null;
    return {
      'x': p[0],
      'y': p[1],
      if (p.length >= 6) ...{'right': p[2] > 0.5, 'dx': p[3], 'bottom': p[4] > 0.5, 'dy': p[5]},
      // Further in from the edge: the share of the screen instead.
      if (p.length >= 8 && p[6] >= 0) 'rx': p[6],
      if (p.length >= 8 && p[7] >= 0) 'ry': p[7],
    };
  }

  /// Move the buttons to a remembered position: by its anchor when it has
  /// one (so it holds on another resolution), else to the fixed point.
  /// False when the position is incomplete.
  Future<bool> _moveButtons(Map<String, dynamic> p) async {
    final x = (p['x'] as num?)?.toDouble();
    final y = (p['y'] as num?)?.toDouble();
    if (x == null || y == null) return false;
    if (Platform.isAndroid) {
      await setHostButtonPosition(x, y);
    } else if (_floatingSupported) {
      final dx = (p['dx'] as num?)?.toDouble();
      final dy = (p['dy'] as num?)?.toDouble();
      if (dx != null && dy != null) {
        _engine.setFloatingAnchor(
          x: x,
          y: y,
          right: p['right'] == true,
          dx: dx,
          bottom: p['bottom'] == true,
          dy: dy,
          rx: (p['rx'] as num?)?.toDouble() ?? -1,
          ry: (p['ry'] as num?)?.toDouble() ?? -1,
        );
      } else {
        _engine.setFloatingPosition(x: x, y: y);
      }
    }
    return true;
  }

  /// The position without its name: what `button_position` holds.
  Map<String, dynamic> _placeOf(Map<String, dynamic> p) => {
        for (final k in const ['x', 'y', 'right', 'dx', 'bottom', 'dy', 'rx', 'ry'])
          if (p[k] != null) k: p[k],
      };

  /// At start: the chosen saved position, else where they were left.
  Future<void> _applyButtonPosition() async {
    if (!_buttonsMovable) return;
    await _loadUi();
    final chosen = _ui['position_selected'] as String?;
    Map<String, dynamic>? target;
    if (chosen != null) {
      target = _savedPositions.where((p) => p['name'] == chosen).firstOrNull;
    }
    target ??= _ui['button_position'] as Map<String, dynamic>?;
    if (target == null) return;
    // The buttons are created a moment after the show call.
    await Future<void>.delayed(const Duration(milliseconds: 300));
    await _moveButtons(target);
  }

  Future<void> _saveCurrentPosition() async {
    final pos = await _currentButtonPosition();
    if (pos == null) {
      _snack(_t['positionUnknown']);
      return;
    }
    final ctl = TextEditingController();
    if (!mounted) return;
    final name = await showDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(_t['savePosition']),
        content: TextField(
          controller: ctl,
          autofocus: true,
          decoration: InputDecoration(labelText: _t['positionName'], suffixIcon: _clearX(ctl)),
          onSubmitted: (v) => Navigator.pop(ctx, v.trim()),
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx), child: Text(_t['cancel'])),
          FilledButton(onPressed: () => Navigator.pop(ctx, ctl.text.trim()), child: Text(_t['save'])),
        ],
      ),
    );
    if (name == null || name.isEmpty) return;
    final list = _savedPositions;
    list.removeWhere((p) => p['name'] == name);
    list.add({'name': name, ...pos});
    _ui['position_selected'] = name;
    _ui['button_position'] = pos;
    await _saveUi();
    if (mounted) setState(() {});
  }

  Future<void> _choosePosition(Map<String, dynamic> p) async {
    if (!await _moveButtons(p)) return;
    if (p['dx'] == null && _floatingSupported) {
      // Saved before the anchor existed: taken over from where the
      // buttons are now (they are moved a moment after the call).
      await Future<void>.delayed(const Duration(milliseconds: 250));
      final now = await _currentButtonPosition();
      if (now != null) p.addAll(now);
    }
    _ui['position_selected'] = p['name'];
    _ui['button_position'] = _placeOf(p);
    await _saveUi();
    _snack(_t.fmt('positionApplied', {'n': p['name']}));
    if (mounted) setState(() {});
  }

  Widget _positionsSection() {
    final chosen = _ui['position_selected'] as String?;
    final list = _savedPositions;
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(children: [
              // The (i) right beside the title, not at the far edge.
              Flexible(child: Text(_t['positionsTitle'], style: Theme.of(context).textTheme.titleMedium)),
              IconButton(
                tooltip: _t['positionInfoTip'],
                icon: const Icon(Icons.info_outline),
                onPressed: () => showPositionInfo(context, _t),
              ),
            ]),
            Text(_t['positionsBody']),
            const SizedBox(height: 8),
            if (list.isEmpty) Text(_t['noPositions'], style: Theme.of(context).textTheme.bodySmall),
            for (final p in list)
              ListTile(
                contentPadding: EdgeInsets.zero,
                leading: Icon(p['name'] == chosen ? Icons.radio_button_checked : Icons.radio_button_off),
                title: Text(p['name'] as String),
                // By the anchor: the edge it is measured from and how far.
                // Per direction: a share of the screen, or the edge and
                // the distance to it.
                subtitle: Text(p['dx'] is num && p['dy'] is num
                    ? '${p['rx'] is num ? '↔ ${((p['rx'] as num) * 100).round()} %' : '${p['right'] == true ? '→' : '←'} ${(p['dx'] as num).round()}'} · '
                        '${p['ry'] is num ? '↕ ${((p['ry'] as num) * 100).round()} %' : '${p['bottom'] == true ? '↓' : '↑'} ${(p['dy'] as num).round()}'}'
                    : '${(p['x'] as num).round()} · ${(p['y'] as num).round()}'),
                onTap: () => _choosePosition(p),
                trailing: IconButton(
                  tooltip: _t['remove'],
                  icon: const Icon(Icons.delete_outline),
                  onPressed: () async {
                    list.remove(p);
                    if (chosen == p['name']) _ui.remove('position_selected');
                    await _saveUi();
                    if (mounted) setState(() {});
                  },
                ),
              ),
            const SizedBox(height: 4),
            FilledButton.tonalIcon(
              onPressed: _saveCurrentPosition,
              icon: const Icon(Icons.add_location_alt_outlined),
              label: Text(_t['savePosition']),
            ),
          ],
        ),
      ),
    );
  }

  // ------------------------------------------------ background mode

  /// Off until the user switches it on; kept from then on.
  bool _keepRunning = false;
  /// Registered to start with the session; null while unknown.
  bool? _loginItem;

  Future<void> _loadBackground() async {
    if (!BackgroundControl.supported) return;
    await _loadUi();
    _keepRunning = _ui['keep_running'] as bool? ?? false;
    await BackgroundControl.setKeepRunning(_keepRunning);
    _loginItem = await BackgroundControl.isLoginItem();
  }

  Widget _backgroundSection() {
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(_t['backgroundTitle'], style: Theme.of(context).textTheme.titleMedium),
            SwitchListTile(
              contentPadding: EdgeInsets.zero,
              title: Text(_t['keepRunning']),
              subtitle: Text(_t['keepRunningBody']),
              value: _keepRunning,
              onChanged: (on) async {
                _keepRunning = on;
                _ui['keep_running'] = on;
                await BackgroundControl.setKeepRunning(on);
                await _saveUi();
                if (mounted) setState(() {});
              },
            ),
            SwitchListTile(
              contentPadding: EdgeInsets.zero,
              title: Text(_t['startAtLogin']),
              subtitle: Text(_t['startAtLoginBody']),
              value: _loginItem ?? false,
              onChanged: _loginItem == null
                  ? null
                  : (on) async {
                      final (state, error) = await BackgroundControl.setLoginItem(on);
                      if (error != null) _snack(_t.fmt('loginItemFailed', {'e': error}));
                      if (state != null) _loginItem = state;
                      if (mounted) setState(() {});
                    },
            ),
          ],
        ),
      ),
    );
  }

  Widget _floatingSection() {
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(_t['floatingTitle'], style: Theme.of(context).textTheme.titleMedium),
            const SizedBox(height: 4),
            Text(_t['floatingBody']),
            const SizedBox(height: 4),
            Text(_t['replaceButtonBody']),
            const SizedBox(height: 4),
            Text(_t['floatingNote'], style: Theme.of(context).textTheme.bodySmall),
            if (_shrinkSupported)
              SwitchListTile(
                contentPadding: EdgeInsets.zero,
                title: Text(_t['shrinkButtons']),
                subtitle: Text(_t['shrinkButtonsBody']),
                value: _shrinkButtons,
                onChanged: (on) async {
                  _ui['button_shrink'] = on;
                  _engine.setFloatingShrink(on_: on);
                  await _saveUi();
                  if (mounted) setState(() {});
                },
              ),
            if (_shrinkSupported)
              _percentSlider(
                title: _t.fmt('buttonSize', {'p': _buttonSize}),
                value: _buttonSize,
                min: 50,
                max: 250,
                standard: _defaultButtonSize,
                enabled: true,
                onChanged: (v, save) => _setButtonSize(size: v, save: save),
              ),
            if (_shrinkSupported)
              _percentSlider(
                title: _t.fmt('buttonGrowth', {'p': _buttonGrowth}),
                body: _t['buttonGrowthBody'],
                value: _buttonGrowth,
                min: 0,
                max: 200,
                standard: _defaultButtonGrowth,
                enabled: _shrinkButtons,
                onChanged: (v, save) => _setButtonSize(growth: v, save: save),
              ),
          ],
        ),
      ),
    );
  }

  // ------------------------------------------------ offline voice commands

  String? _voiceModel;
  bool _voiceOn = false;
  /// The words of the start and the stop command ('start', 'stop'): what
  /// the speech service heard in the recordings, changed by the user where
  /// it heard wrong. And the day the commands were recorded.
  Map<String, String> _voiceLabels = {};
  String? _voiceRecordedAt;
  bool _voiceStandby = false;
  // Diagnosis: the listener's last utterance and its loudest recent level.
  String? _voiceHeard;
  double? _standbyLevel;

  String _describeHeard(Map<String, dynamic> e) {
    final j = e['judgement'] as Map<String, dynamic>;
    String d(Object? v) => v == null ? 'length off' : (v as num).toStringAsFixed(1);
    final result = switch (j['command']) { 'Start' => 'START', 'Stop' => 'STOP', _ => 'nothing' };
    return '${e['standby'] == true ? 'While waiting' : 'While dictating'}: '
        '${(j['secs'] as num).toStringAsFixed(2)} s, ${(j['level_dbfs'] as num).toStringAsFixed(0)} dBFS, '
        'start ${d(j['start'])} (limit ${(j['start_threshold'] as num).toStringAsFixed(1)}), '
        'stop ${d(j['stop'])} (limit ${(j['stop_threshold'] as num).toStringAsFixed(1)}) -> $result';
  }

  /// Key of the encrypted voice commands file, created on first use.
  Future<String> _voiceKey() async {
    const name = 'file_key:voice_commands';
    final stored = await _secure.read(key: name);
    if (stored != null && stored.isNotEmpty) return stored;
    final k = sealedNewKey();
    await _secure.write(key: name, value: k);
    return k;
  }

  Future<void> _loadVoice() async {
    _voiceLabels = {};
    _voiceRecordedAt = null;
    try {
      String? json;
      final legacy = File(_voicePath);
      if (await File(_voiceFile).exists()) {
        json = await sealedLoad(path: _voiceFile, keyHex: await _voiceKey());
      } else if (await legacy.exists()) {
        json = await legacy.readAsString();
      }
      if (json == null) return;
      final j = jsonDecode(json) as Map<String, dynamic>;
      _voiceModel = j['model'] as String?;
      _voiceOn = (j['enabled'] as bool? ?? false) && _voiceModel != null;
      _voiceLabels = {
        for (final e in ((j['labels'] as Map?) ?? const {}).entries)
          if (e.value is String) '${e.key}': e.value as String,
      };
      _voiceRecordedAt = j['recorded_at'] as String?;
      _applyVoice();
    } catch (e) {
      _snack(_t.fmt('voiceReadError', {'e': e}));
      return;
    }
    // A plain file of an earlier version: encrypt it, then remove it. If
    // that fails, the plain file stays and is tried again next start.
    try {
      final legacy = File(_voicePath);
      if (await legacy.exists()) {
        await _saveVoice();
        await legacy.delete();
      }
    } catch (_) {}
  }

  Future<void> _saveVoice() async {
    final json = jsonEncode({
      'enabled': _voiceOn,
      'model': _voiceModel,
      'labels': _voiceLabels,
      if (_voiceRecordedAt != null) 'recorded_at': _voiceRecordedAt,
    });
    await sealedSave(path: _voiceFile, keyHex: await _voiceKey(), plain: json);
  }

  /// What the profile's speech service hears in the takes of each command:
  /// the reading most takes agree on. Nothing is sent without a key, or
  /// when the user has not allowed that service; the command then stays
  /// unnamed until the user writes it down.
  Future<Map<String, String>> _voiceWords(Map<String, List<Float32List>> takes) async {
    final words = <String, String>{};
    try {
      final key = await _secure.read(key: 'api_key:$_provider') ?? '';
      if (key.isEmpty) return words;
      final consent = await consentLoad(path: _consentPath);
      final settings = jsonEncode(_settings);
      for (final which in ['start', 'stop']) {
        final heard = <String, int>{};
        for (final take in takes[which] ?? const <Float32List>[]) {
          try {
            final text = (await voiceTranscribeTake(
              settingsJson: settings,
              consentJson: consent,
              credential: key,
              take: take,
            ))
                .trim()
                .replaceAll(RegExp(r'[.!?,;:]+$'), '');
            if (text.isNotEmpty) heard[text] = (heard[text] ?? 0) + 1;
          } catch (_) {
            // Not allowed, no network, nothing heard: this take says nothing.
          }
        }
        if (heard.isNotEmpty) {
          words[which] = (heard.entries.toList()..sort((a, b) => b.value.compareTo(a.value))).first.key;
        }
      }
    } catch (_) {}
    return words;
  }

  /// How many recordings a command has and how long they are on average
  /// (read from the stored sound patterns: 10 ms per frame).
  (int, double)? _voiceFacts(String which) {
    try {
      final m = (jsonDecode(_voiceModel ?? '') as Map<String, dynamic>)[which] as Map<String, dynamic>;
      return ((m['templates'] as List).length, ((m['mean_frames'] as num).toDouble()) / 100.0);
    } catch (_) {
      return null;
    }
  }

  /// One command: its name, what the user wrote down for it (or a note
  /// that nothing is written down yet), the facts of its recordings, and
  /// a pencil to write the words down.
  Widget _voiceCommandRow(String which) {
    final label = (_voiceLabels[which] ?? '').trim();
    final facts = _voiceFacts(which);
    return ListTile(
      contentPadding: EdgeInsets.zero,
      dense: true,
      leading: Icon(which == 'start' ? Icons.play_circle_outline : Icons.stop_circle_outlined),
      title: Text('${_t[which == 'start' ? 'voiceStartCmd' : 'voiceStopCmd']}: '
          '${label.isEmpty ? _t['voiceCmdUnnamed'] : '„$label“'}'),
      subtitle: facts == null
          ? null
          : Text(_t.fmt('voiceCmdFacts', {'n': facts.$1, 's': facts.$2.toStringAsFixed(1)})),
      trailing: Row(mainAxisSize: MainAxisSize.min, children: [
        TextButton(onPressed: () => _trainVoice(only: which), child: Text(_t['voiceRecordOne'])),
        IconButton(
        icon: const Icon(Icons.edit_outlined),
        tooltip: _t['voiceCmdName'],
        onPressed: () async {
          final ctl = TextEditingController(text: label);
          final text = await showDialog<String>(
            context: context,
            builder: (ctx) => AlertDialog(
              title: Text(_t[which == 'start' ? 'voiceStartCmd' : 'voiceStopCmd']),
              content: TextField(
                controller: ctl,
                autofocus: true,
                decoration: InputDecoration(labelText: _t['voiceCmdName'], suffixIcon: _clearX(ctl)),
                onSubmitted: (v) => Navigator.pop(ctx, v),
              ),
              actions: [
                TextButton(onPressed: () => Navigator.pop(ctx), child: Text(_t['cancel'])),
                FilledButton(onPressed: () => Navigator.pop(ctx, ctl.text), child: Text(_t['save'])),
              ],
            ),
          );
          if (text == null) return;
          _voiceLabels[which] = text.trim();
          await _saveVoice();
          if (mounted) setState(() {});
        },
      ),
      ]),
    );
  }

  /// Tell the engine; a voice start dictates with the current settings.
  void _applyVoice() {
    try {
      _engine.setVoiceCommands(
        commandsJson: _voiceOn ? _voiceModel : null,
        settingsJson: jsonEncode(_settings),
      );
    } catch (e) {
      _snack(_t.fmt('voiceError', {'e': e}));
    }
    if (!_voiceOn) _voiceStandby = false;
  }

  /// Guided recording: three takes of the start word, then three of the
  /// stop word. Every take is confirmed or repeated with a clear message;
  /// each word is checked right after its takes.
  /// Record the start and the stop command; `only` ('start' or 'stop'):
  /// just that one, the other stays as it is.
  Future<void> _trainVoice({String? only}) async {
    if (_voiceModel == null) only = null;
    final denied = await ensureMicPermission();
    if (denied != null) {
      _snack(denied);
      return;
    }
    // Nothing may listen or dictate while the words are recorded: a
    // running dictation would transcribe them (and type them somewhere).
    _engine.setVoiceTraining(active: true);
    try {
      final step = ValueNotifier<_VoiceStep>(_VoiceStep(_t['getReady'], _StepKind.info));
      var cancelled = false;
      var detail = '';
      final failed = ValueNotifier<bool>(false);
      // Three takes were refused: the user decides how to go on (the
      // label of the command to record again, and where the answer goes).
      final ask = ValueNotifier<(String, Completer<bool>)?>(null);
      if (!mounted) return;
      showDialog<void>(
        context: context,
        barrierDismissible: false,
        builder: (ctx) => AlertDialog(
          title: Text(_t['voiceDialogTitle']),
          content: ValueListenableBuilder<_VoiceStep>(
            valueListenable: step,
            builder: (_, st, _) => Column(mainAxisSize: MainAxisSize.min, children: [
              Icon(st.icon, size: 48, color: st.color(Theme.of(ctx).colorScheme)),
              const SizedBox(height: 12),
              Text(st.text, style: Theme.of(ctx).textTheme.titleMedium, textAlign: TextAlign.center),
              const SizedBox(height: 16),
              if (st.kind == _StepKind.listening) const LinearProgressIndicator(),
            ]),
          ),
          actions: [
            // Three takes refused: a button records this command again.
            ValueListenableBuilder<(String, Completer<bool>)?>(
              valueListenable: ask,
              builder: (_, a, _) => a == null
                  ? const SizedBox.shrink()
                  // Only the refused command: the other one is fine (or
                  // not recorded yet). Everything again is offered when
                  // both are in question, after the learning failed.
                  : FilledButton.icon(
                      onPressed: () => a.$2.complete(false),
                      icon: const Icon(Icons.mic),
                      label: Text(_t.fmt('voiceRedoOne', {'l': a.$1})),
                    ),
            ),
            // Only when the learning failed: start the recording over.
            ValueListenableBuilder<bool>(
              valueListenable: failed,
              builder: (_, f, _) => f
                  ? FilledButton.icon(
                      onPressed: () {
                        Navigator.of(ctx).pop();
                        _trainVoice(only: only);
                      },
                      icon: const Icon(Icons.replay),
                      label: Text(_t['voiceRestart']),
                    )
                  : const SizedBox.shrink(),
            ),
            TextButton(
              onPressed: () {
                cancelled = true;
                final a = ask.value;
                if (a != null && !a.$2.isCompleted) a.$2.complete(false);
                Navigator.of(ctx).pop();
              },
              child: Text(_t['close']),
            ),
          ],
        ),
      );
      Future<void> show(String text, _StepKind kind, [int ms = 0]) async {
        step.value = _VoiceStep(text, kind);
        if (ms > 0) await Future<void>.delayed(Duration(milliseconds: ms));
      }

      final takes = <String, List<Float32List>>{'start': [], 'stop': []};
      // How often a command had to be recorded again: each repeat gives
      // the three takes more room to differ, so the recording can always
      // be finished.
      var repeats = 0;
      everything:
      while (true) {
      for (final word in only == null ? const ['start', 'stop'] : [only]) {
        final label = _t[word == 'start' ? 'wordStart' : 'wordStop'];
        var retry = false;
        var again = 0;
        while (!cancelled && takes[word]!.length < 3) {
          final n = takes[word]!.length + 1;
          final prompt = _t.fmt(
            retry
                ? 'sayWordRetry'
                : n == 1
                    ? 'sayWordNow'
                    : 'sayWordMore',
            {'d': detail, 'l': label, 'n': n},
          );
          try {
            // The microphone opens and measures the room for a moment;
            // what is said in that moment is lost. Whatever is on the
            // screen (get ready, the green tick, a reason) stays until
            // that moment is over: the prompt to speak comes up, with its
            // running bar, only when the take really counts — a prompt
            // shown earlier made the user speak too early every time. (A
            // slow speaker's two-word command needs time, hence the long
            // wait for speech.)
            final recording = voiceRecordTake(settingsJson: jsonEncode(_settings), timeoutSecs: 12);
            recording.ignore();
            await Future<void>.delayed(const Duration(milliseconds: 1000));
            if (cancelled) break;
            await show(prompt, _StepKind.listening);
            final take = await recording;
            if (cancelled) break;
            takes[word]!.add(take);
            retry = false;
            // The tick stays through the next take's start; after the
            // last take of a command it gets a moment of its own.
            await show(_t.fmt('understood', {'n': n}), _StepKind.ok, takes[word]!.length == 3 ? 900 : 0);
          } catch (e) {
            if (cancelled) break;
            retry = true;
            detail = '$e'.replaceFirst(RegExp(r'^.*?(nothing heard|heard something)'), r'$1');
            await show(_t.fmt('notClear', {'d': detail}), _StepKind.retry, 1000);
          }
          if (!cancelled && takes[word]!.length == 3) {
            try {
              await voiceCheckWord(takes: takes[word]!, attempt: again);
            } catch (e) {
              takes[word]!.clear();
              retry = false;
              again++;
              if (again > repeats) repeats = again;
              // Say what was wrong: too short is not "too different".
              final short = '$e'.contains('too short');
              await show(short ? _t['voiceErrShort'] : _t.fmt('tooDifferent', {'l': label}), _StepKind.retry);
              // Nothing goes on by itself: the user starts the next try.
              final answer = Completer<bool>();
              ask.value = (label, answer);
              final all = await answer.future;
              ask.value = null;
              if (cancelled) break;
              await show(_t['getReady'], _StepKind.info);
              if (all) {
                takes['start']!.clear();
                takes['stop']!.clear();
                continue everything;
              }
            }
          }
        }
        if (cancelled) break;
      }
      break;
      }
      if (cancelled) {
        _applyVoice();
        return;
      }
      // One command recorded anew: the texts speak of that one only.
      final oneLabel = only == null ? null : _t[only == 'start' ? 'wordStart' : 'wordStop'];
      await show(oneLabel == null ? _t['learningWords'] : _t.fmt('learningOne', {'l': oneLabel}), _StepKind.listening);
      try {
        _voiceModel = only == null
            ? await voiceTrain(startTakes: takes['start']!, stopTakes: takes['stop']!, attempt: repeats)
            : await voiceRetrainOne(
                commandsJson: _voiceModel!,
                start: only == 'start',
                takes: takes[only]!,
                attempt: repeats,
              );
        _voiceOn = true;
        _voiceRecordedAt = DateTime.now().toIso8601String().substring(0, 10);
        // The words, as the speech service hears them (the user can
        // change them): a new recording gets new words.
        // The command that was not recorded keeps its words.
        _voiceLabels = {..._voiceLabels, ...await _voiceWords(takes)};
        await _saveVoice();
        await show(oneLabel == null ? _t['voiceDone'] : _t.fmt('voiceDoneOne', {'l': oneLabel}), _StepKind.ok, 3500);
        if (mounted && !cancelled) Navigator.of(context).pop();
      } catch (e) {
        // Stays visible until closed: the reason matters for the next try.
        final raw = '$e'.replaceFirst(RegExp(r'^.*?Error:\s*'), '');
        // The three reasons the learning gives, in the app's language.
        final msg = raw.contains('too alike')
            ? _t['voiceErrAlike']
            : raw.contains('differ too much')
                ? _t['voiceErrDiffer']
                : raw.contains('too short')
                    ? _t['voiceErrShort']
                    : raw;
        await show(_t.fmt('couldNotLearn', {'e': msg}), _StepKind.retry);
        failed.value = true;
      }
      _applyVoice();
      setState(() {});
    } finally {
      _engine.setVoiceTraining(active: false);
    }
  }

  Widget _voiceSection() {
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(_t['voiceTitle'], style: Theme.of(context).textTheme.titleMedium),
            const SizedBox(height: 4),
            Text(_t['voiceBody']),
            SwitchListTile(
              contentPadding: EdgeInsets.zero,
              title: Text(_t['voiceSwitch']),
              subtitle: Text(_t[_voiceModel == null
                  ? 'voiceRecordFirst'
                  : _voiceStandby
                      ? 'voiceListening'
                      : 'voiceReady']),
              value: _voiceOn,
              onChanged: _voiceModel == null
                  ? null
                  : (on) async {
                      _voiceOn = on;
                      await _saveVoice();
                      _applyVoice();
                      setState(() {});
                    },
            ),
            // Diagnosis for tuning, updated every few seconds: not for
            // screen readers.
            if (_voiceOn && (_voiceHeard != null || _standbyLevel != null))
              Padding(
                padding: const EdgeInsets.only(bottom: 8),
                child: ExcludeSemantics(
                  child: Text(
                  [
                    if (_standbyLevel != null) 'Waiting listener level: ${_standbyLevel!.toStringAsFixed(0)} dBFS',
                    if (_voiceHeard != null) 'Last heard. $_voiceHeard',
                  ].join('\n'),
                  style: Theme.of(context).textTheme.bodySmall,
                  ),
                ),
              ),
            // The two commands as they are defined right now.
            if (_voiceModel != null) ...[
              _voiceCommandRow('start'),
              _voiceCommandRow('stop'),
              if (_voiceRecordedAt != null)
                Padding(
                  padding: const EdgeInsets.only(bottom: 8),
                  child: Text(_t.fmt('voiceCmdRecorded', {'d': _voiceRecordedAt}),
                      style: Theme.of(context).textTheme.bodySmall),
                ),
            ],
            OutlinedButton(
              onPressed: _trainVoice,
              child: Text(_t[_voiceModel == null ? 'voiceRecord' : 'voiceRecordAgain']),
            ),
          ],
        ),
      ),
    );
  }

  /// The provider needs a setting outside the app (asked after consent).
  Future<void> _askSetup(Map<String, dynamic> s) async {
    final url = s['settings_url'] as String? ?? '';
    // As the consent question: seen whatever program is in front.
    setAppOnTop(top: true);
    final retry = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(_t['setupTitle']),
        content: Text(s['message'] as String? ?? ''),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx, false), child: Text(_t['cancel'])),
          if (url.isNotEmpty)
            TextButton(
              // The system's settings open: they must not be covered.
              onPressed: () {
                setAppOnTop(top: false);
                launchUrl(Uri.parse(url));
              },
              child: Text(_t['openSettings']),
            ),
          FilledButton(onPressed: () => Navigator.pop(ctx, true), child: Text(_t['doneStart'])),
        ],
      ),
    );
    setAppOnTop(top: false);
    if (retry == true) _start();
  }

  Future<void> _start() async {
    final denied = await ensureMicPermission();
    if (denied != null) {
      setState(() => _error = denied);
      return;
    }
    setState(() {
      _error = null;
      _finals.clear();
      _suggestion = '';
      _fallbackReason = null;
      _fallbackText = '';
    });
    try {
      settingsRule(_settings);
      _engine.start(settingsJson: jsonEncode(_settings));
    } catch (e) {
      setState(() => _error = '$e');
    }
  }

  void _stop() => _engine.stop();

  /// The x at the end of a text field: empties it (and tells the field's
  /// own change handler, when it has one). Shown only while there is text.
  Widget _clearX(TextEditingController? c, {ValueChanged<String>? onChanged}) {
    if (c == null) return const SizedBox.shrink();
    return ValueListenableBuilder<TextEditingValue>(
      valueListenable: c,
      builder: (_, v, _) => v.text.isEmpty
          ? const SizedBox.shrink()
          : IconButton(
              icon: const Icon(Icons.clear),
              tooltip: _t['clearText'],
              onPressed: () {
                c.clear();
                onChanged?.call('');
              },
            ),
    );
  }

  /// One message at a time: a new one takes the place of whatever is
  /// showing or waiting, instead of queueing behind it — queued messages
  /// came up one after the other long after their moment (a profile name
  /// that was no longer the active one).
  void _snack(String msg) {
    if (!mounted) return;
    ScaffoldMessenger.of(context)
      ..clearSnackBars()
      ..showSnackBar(SnackBar(content: Text(msg), duration: const Duration(seconds: 3)));
  }

  @override
  void dispose() {
    _events?.cancel();
    _keyCtl.dispose();
    _nameCtl.dispose();
    _subCtl.dispose();
    for (final c in _correctorKeyCtls.values) {
      c.dispose();
    }
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    // The widgets without settings at hand (licences page, platform cards)
    // read the language from here.
    UiStrings.current = _t;
    if (_settings.isEmpty) return const Scaffold(body: Center(child: CircularProgressIndicator()));
    if (_wizardStep != null) return _wizardScaffold();
    return _mobile ? _mobileShell() : _desktopShell();
  }

  bool get _listening => _state == 'Listening' || _state == 'Finishing';

  /// Phones and tablets: two tabs at the bottom, the profile chips as a
  /// row at the top of the Profiles tab. The in-app microphone button
  /// stays where no floating button exists (iOS).
  Widget _mobileShell() {
    final titles = [_t['profiles'], _t['general']];
    return Scaffold(
      appBar: AppBar(
        title: Text(titles[_tab]),
        actions: [IconButton(icon: const Icon(Icons.info_outline), tooltip: _t['about'], onPressed: () => _showAbout(context))],
      ),
      body: switch (_tab) {
        0 => _CopyArea(child: _profilePage(showChips: true)),
        _ => _CopyArea(child: _generalPage()),
      },
      floatingActionButton: _floatingSupported ? null : _micFab(),
      bottomNavigationBar: NavigationBar(
        selectedIndex: _tab,
        onDestinationSelected: (i) => setState(() => _tab = i),
        destinations: [
          NavigationDestination(icon: const Icon(Icons.people_outline), selectedIcon: const Icon(Icons.people), label: _t['profiles']),
          NavigationDestination(icon: const Icon(Icons.tune), label: _t['general']),
        ],
      ),
    );
  }

  /// Desktop: sidebar with the profiles and General on the left,
  /// the chosen page on the right.
  Widget _desktopShell() {
    final scheme = Theme.of(context).colorScheme;
    final profiles = _profiles.list;
    final activeId = _profiles.activeId;
    final title = switch (_tab) {
      0 => _profiles.active['title'] as String? ?? '',
      _ => _t['general'],
    };
    return Scaffold(
      // A profile file dropped anywhere on the window is taken in; the
      // profile list shows it while the file is held over the window.
      body: DropTarget(
        onDragEntered: (_) => setState(() => _dropping = true),
        onDragExited: (_) => setState(() => _dropping = false),
        onDragDone: (d) {
          setState(() => _dropping = false);
          if (d.files.isNotEmpty) _importDropped(d.files.first.path);
        },
        child: Row(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          SizedBox(
            width: 272,
            child: Material(
              color: _dropping ? scheme.primaryContainer : scheme.surfaceContainerLow,
              shape: _dropping ? Border.all(color: scheme.primary, width: 3) : null,
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Padding(
                    padding: const EdgeInsets.fromLTRB(20, 20, 20, 8),
                    child: Text(appName, style: Theme.of(context).textTheme.titleLarge),
                  ),
                  Padding(
                    padding: const EdgeInsets.fromLTRB(20, 8, 20, 4),
                    child: Text(_t['profiles'].toUpperCase(),
                        style: Theme.of(context).textTheme.labelSmall?.copyWith(color: scheme.onSurfaceVariant, letterSpacing: 1)),
                  ),
                  // Above the list and outside it: always in reach, however
                  // many profiles there are.
                  Padding(
                    padding: const EdgeInsets.fromLTRB(12, 0, 12, 6),
                    child: AddProfileChip(label: _t['newProfile'], onTap: _addProfile),
                  ),
                  if (_dropping)
                    Padding(
                      padding: const EdgeInsets.fromLTRB(20, 4, 20, 8),
                      child: Text(_t['dropProfileHere'],
                          style: Theme.of(context).textTheme.bodyMedium?.copyWith(color: scheme.onPrimaryContainer)),
                    ),
                  Expanded(
                    child: ListView(
                      padding: const EdgeInsets.symmetric(horizontal: 12),
                      children: [
                        for (final p in profiles)
                          Padding(
                            padding: const EdgeInsets.only(bottom: 6),
                            child: ProfileChip(
                              profile: p,
                              selected: _tab == 0 && p['id'] == activeId,
                              onTap: () => _activateProfile(p['id'] as String),
                            ),
                          ),
                      ],
                    ),
                  ),
                  const Divider(height: 1),
                  ListTile(
                    leading: const Icon(Icons.tune),
                    title: Text(_t['general']),
                    selected: _tab == 1,
                    onTap: () => setState(() => _tab = 1),
                  ),
                  ListTile(
                    leading: const Icon(Icons.info_outline),
                    title: Text(_t['about']),
                    onTap: () => _showAbout(context),
                  ),
                  const SizedBox(height: 8),
                ],
              ),
            ),
          ),
          const VerticalDivider(width: 1),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Padding(
                  padding: const EdgeInsets.fromLTRB(24, 20, 24, 0),
                  child: Text(title, style: Theme.of(context).textTheme.headlineSmall),
                ),
                Expanded(
                  child: switch (_tab) {
                    0 => _CopyArea(child: _profilePage(showChips: false)),
                    _ => _CopyArea(child: _generalPage()),
                  },
                ),
              ],
            ),
          ),
        ],
        ),
      ),
      floatingActionButton: _floatingSupported ? null : _micFab(),
    );
  }

  Widget _micFab() => FloatingActionButton.extended(
        onPressed: _listening ? _stop : _start,
        icon: Icon(_listening ? Icons.stop : Icons.mic),
        label: Text(_t[_listening ? 'stop' : 'dictate']),
      );

  // ------------------------------------------------ profiles

  Future<void> _activateProfile(String id) async {
    if (id != _profiles.activeId) {
      if (_listening) _stop();
      _profiles.activate(id);
      await _saveSettings();
      await _loadKey();
      _voiceModel = null;
      _voiceOn = false;
      await _loadVoice();
      _applyVoice();
      _snack(_t.fmt('profileSwitched', {'n': _profiles.active['title']}));
    }
    if (mounted) setState(() => _tab = 0);
  }

  Future<void> _deleteProfile(Map<String, dynamic> p) async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(_t['deleteProfile']),
        content: Text(_t.fmt('deleteProfileBody', {'n': p['title']})),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx, false), child: Text(_t['cancel'])),
          FilledButton(onPressed: () => Navigator.pop(ctx, true), child: Text(_t['remove'])),
        ],
      ),
    );
    if (ok != true) return;
    final id = p['id'] as String;
    final wasActive = id == _profiles.activeId;
    if (wasActive && _listening) _stop();
    try {
      final f = File('$_voiceDir${Platform.pathSeparator}voice_commands_$id.bin');
      if (await f.exists()) await f.delete();
    } catch (_) {}
    _profiles.delete(id);
    await _saveSettings();
    if (wasActive) {
      await _loadKey();
      _voiceModel = null;
      _voiceOn = false;
      await _loadVoice();
      _applyVoice();
    }
    if (mounted) setState(() {});
  }

  /// The plus button: a new profile with the wizard, or one from a file.
  Future<void> _addProfile() async {
    final choice = await showDialog<int>(
      context: context,
      builder: (ctx) => SimpleDialog(
        title: Text(_t['newProfile']),
        children: [
          ListTile(
            leading: const Icon(Icons.auto_fix_high_outlined),
            title: Text(_t['createWithWizard']),
            onTap: () => Navigator.pop(ctx, 0),
          ),
          ListTile(
            leading: const Icon(Icons.file_upload_outlined),
            title: Text(_t['importProfile']),
            subtitle: Text(_t['importProfileSub']),
            onTap: () => Navigator.pop(ctx, 1),
          ),
        ],
      ),
    );
    if (choice == 0) await _startWizard();
    if (choice == 1) await _pickProfileFile();
  }

  /// The profile as a file the user places: name, icon, colour and every
  /// setting of the profile, trained words included. Keys and the
  /// recorded commands are not in it (see [Profiles.exported]).
  Future<void> _exportProfile(Map<String, dynamic> p) async {
    final title = (p['title'] as String? ?? '').trim();
    final data = _profiles.exported(p['id'] as String, app: appName, build: about().buildNumber);
    // Everything that belongs to the profile goes along: its recorded
    // start and stop commands (the matcher's values, no sound) and the
    // spoken signs of this device (general, but needed to dictate as
    // before). No key.
    try {
      final voice = File(_voiceFileOf(p['id'] as String));
      if (await voice.exists()) {
        final plain = jsonDecode(await sealedLoad(path: voice.path, keyHex: await _voiceKey()) ?? 'null');
        if (plain is Map<String, dynamic> && plain['model'] != null) data['voice_commands'] = plain;
      }
    } catch (_) {}
    final signs = (_settings['app'] as Map<String, dynamic>?)?['signs'];
    if (signs is Map && signs.isNotEmpty) data['spoken_signs'] = deepCopy(signs.cast<String, dynamic>());
    final bytes = Uint8List.fromList(utf8.encode(const JsonEncoder.withIndent('  ').convert(data)));
    // Only what every file system takes in a file name.
    // Spaces become underscores: "Anna_Muster_profile.json".
    final safe = title
        .replaceAll(RegExp(r'[^\p{L}\p{N} _-]', unicode: true), '')
        .trim()
        .replaceAll(RegExp(r'\s+'), '_');
    try {
      final saved = await FilePicker.saveFile(
        dialogTitle: _t['exportProfile'],
        fileName: safe.isEmpty ? 'profile.json' : '${safe}_profile.json',
        mimeType: 'application/json',
        bytes: bytes,
      );
      if (saved != null) _snack(_t.fmt('profileExported', {'n': title}));
    } catch (e) {
      _snack(_t.fmt('profileExportFailed', {'e': e}));
    }
  }

  Future<void> _pickProfileFile() async {
    try {
      final picked = await FilePicker.pickFiles(
        dialogTitle: _t['importProfile'],
        type: FileType.custom,
        allowedExtensions: ['json'],
      );
      if (picked.isEmpty) return;
      final f = picked.first;
      if ((await f.length() ?? 0) > _profileFileMax) return _snack(_t['importNotProfile']);
      await _importProfile(utf8.decode(await f.readAsBytes()));
    } catch (_) {
      _snack(_t['importNotProfile']);
    }
  }

  Future<void> _importDropped(String path) async {
    // The wizard edits a profile live: nothing is taken in meanwhile.
    if (_wizardStep != null) return;
    try {
      final f = File(path);
      if (await f.length() > _profileFileMax) return _snack(_t['importNotProfile']);
      await _importProfile(await f.readAsString());
    } catch (_) {
      _snack(_t['importNotProfile']);
    }
  }

  /// No profile file is anywhere near this size (trained words included).
  static const _profileFileMax = 4 * 1024 * 1024;

  /// A profile file's content becomes a new profile and the active one.
  /// The settings store reads every value as it saves: a file with a
  /// value it cannot read is refused and nothing is changed.
  Future<void> _importProfile(String content) async {
    Object? data;
    try {
      data = jsonDecode(content);
    } catch (_) {}
    final p = _profiles.imported(data, fallbackTitle: _t['newProfile'], providers: _providers);
    if (p == null) return _snack(_t['importNotProfile']);
    final id = p['id'] as String;
    // The spoken signs of the file join this device's: a word this device
    // already has a rule for keeps it.
    final app = (_settings['app'] ??= <String, dynamic>{}) as Map<String, dynamic>;
    final signsBefore = app['signs'] == null ? null : jsonEncode(app['signs']);
    final fileSigns = data is Map<String, dynamic> ? data['spoken_signs'] : null;
    if (fileSigns is Map) {
      final mine = (app['signs'] ??= <String, dynamic>{}) as Map<String, dynamic>;
      fileSigns.forEach((lang, list) {
        if (lang is! String || list is! List) return;
        final have = (mine[lang] ??= <dynamic>[]) as List;
        for (final sign in list) {
          if (sign is! Map || sign['say'] is! String) continue;
          final say = (sign['say'] as String).trim().toLowerCase();
          if (say.isEmpty || have.any((h) => h is Map && '${h['say']}'.trim().toLowerCase() == say)) continue;
          have.add(<String, dynamic>{'say': sign['say'], 'write': sign['write'] is String ? sign['write'] : ''});
        }
      });
    }
    void signsBack() {
      if (signsBefore == null) {
        app.remove('signs');
      } else {
        app['signs'] = jsonDecode(signsBefore);
      }
    }

    try {
      await settingsSave(path: _settingsPath, json: jsonEncode(_settings));
      // As the store wrote them: a file of an earlier build has its word
      // lists moved into the vocabulary.
      _settings = jsonDecode(await settingsLoad(path: _settingsPath)) as Map<String, dynamic>;
    } catch (_) {
      _profiles.list.removeWhere((q) => q['id'] == id);
      signsBack();
      return _snack(_t['importNotProfile']);
    }
    // The recorded start and stop commands of the file become those of
    // the new profile, encrypted with this device's key.
    final fileVoice = data is Map<String, dynamic> ? data['voice_commands'] : null;
    if (fileVoice is Map<String, dynamic> && fileVoice['model'] is String) {
      try {
        await sealedSave(path: _voiceFileOf(id), keyHex: await _voiceKey(), plain: jsonEncode(fileVoice));
      } catch (_) {}
    }
    if (_listening) _stop();
    _profiles.activate(id);
    await _saveSettings();
    await _loadKey();
    _voiceModel = null;
    _voiceOn = false;
    await _loadVoice();
    _applyVoice();
    if (mounted) setState(() => _tab = 0);
    _snack(_t.fmt('profileImported', {'n': _profiles.active['title']}));
  }

  /// The active profile: chips (phone), header, the six sections, status.
  Widget _profilePage({required bool showChips}) {
    final p = _profiles.active;
    // A tap on the page beside the controls takes back the stretch
    // selected in "teach from the last text".
    // Kept out of the accessibility tree: with a tap to offer, the
    // detector becomes a node above the whole page, and a node that comes
    // and goes there makes Flutter's Windows accessibility bridge fail
    // ("Failed to update ui::AXTree"). The Cancel button is the
    // accessible way to take the selection back.
    return GestureDetector(
      behavior: HitTestBehavior.translucent,
      excludeFromSemantics: true,
      onTap: _teachFrom == null ? null : () => setState(() => _teachFrom = _teachTo = null),
      child: ListView(
      padding: const EdgeInsets.all(16),
      children: [
        if (showChips) ...[
          SizedBox(
            height: 60,
            child: ListView(
              scrollDirection: Axis.horizontal,
              children: [
                // First: in reach without scrolling past every profile.
                Padding(
                  padding: const EdgeInsets.only(right: 8),
                  child: AddProfileChip(label: _t['newProfile'], compact: true, onTap: _addProfile),
                ),
                for (final q in _profiles.list)
                  Padding(
                    padding: const EdgeInsets.only(right: 8),
                    child: ProfileChip(
                      profile: q,
                      selected: q['id'] == p['id'],
                      compact: true,
                      onTap: () => _activateProfile(q['id'] as String),
                    ),
                  ),
              ],
            ),
          ),
          const SizedBox(height: 16),
        ],
        _profileHeader(p),
        const SizedBox(height: 16),
        _providerSection(),
        const SizedBox(height: 16),
        _languageSection(),
        const SizedBox(height: 16),
        _correctionSection(),
        const SizedBox(height: 16),
        _commandsSection(),
        const SizedBox(height: 16),
        _vocabularySection(),
        const SizedBox(height: 16),
        _impairedSection(),
        const SizedBox(height: 16),
        _ventilatorSection(),
        const SizedBox(height: 16),
        _statusStrip(),
        // Last on the page, a second way next to the bin in the header.
        if (p['id'] != kDefaultProfileId) ...[
          const SizedBox(height: 24),
          Center(
            child: OutlinedButton.icon(
              style: OutlinedButton.styleFrom(
                foregroundColor: Theme.of(context).colorScheme.error,
                side: BorderSide(color: Theme.of(context).colorScheme.error, width: 1.5),
                shape: const StadiumBorder(),
                padding: const EdgeInsets.symmetric(horizontal: 24, vertical: 14),
              ),
              icon: const Icon(Icons.delete_outline),
              label: Text(_t['deleteProfile']),
              onPressed: () => _deleteProfile(p),
            ),
          ),
          const SizedBox(height: 8),
        ],
      ],
      ),
    );
  }

  Widget _profileHeader(Map<String, dynamic> p) {
    final color = profileColor(p);
    final isDefault = p['id'] == kDefaultProfileId;
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(12),
        child: Row(children: [
          Container(
            width: 48,
            height: 48,
            decoration: BoxDecoration(color: color, borderRadius: BorderRadius.circular(14)),
            child: Icon(profileIcon(p), color: Colors.white, size: 26),
          ),
          const SizedBox(width: 12),
          Expanded(
            child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Text(p['title'] as String? ?? '', style: Theme.of(context).textTheme.titleMedium),
              Text(
                ((p['subtitle'] as String?)?.isNotEmpty ?? false) ? p['subtitle'] as String : _t['profileSettings'],
                style: Theme.of(context).textTheme.bodySmall,
              ),
            ]),
          ),
          IconButton(
            tooltip: _t['editProfile'],
            icon: const Icon(Icons.edit_outlined),
            onPressed: () => _startWizard(id: p['id'] as String),
          ),
          IconButton(
            tooltip: _t['exportProfile'],
            icon: const Icon(Icons.file_download_outlined),
            onPressed: () => _exportProfile(p),
          ),
          if (!isDefault)
            IconButton(
              tooltip: _t['deleteProfile'],
              icon: const Icon(Icons.delete_outline),
              onPressed: () => _deleteProfile(p),
            ),
        ]),
      ),
    );
  }

  /// The notes of this run as a list that opens: closed, it shows how
  /// many there are and the newest one; open, all of them with their
  /// time, a button that copies them with the settings, and one that
  /// empties the list.
  Widget _notesTile() {
    final small = Theme.of(context).textTheme.bodySmall;
    return ExpansionTile(
      tilePadding: EdgeInsets.zero,
      childrenPadding: const EdgeInsets.only(bottom: 8),
      expandedCrossAxisAlignment: CrossAxisAlignment.start,
      leading: const Icon(Icons.info_outline),
      title: Text(_t.fmt('notesTitle', {'n': _notes.length})),
      // The newest note and the lines below change while dictating: not
      // in the accessibility tree (see the status line above); the title
      // with the count and the buttons are.
      subtitle: ExcludeSemantics(
        child: Text(_notes.first.text, maxLines: 1, overflow: TextOverflow.ellipsis, style: small),
      ),
      children: [
        Text(_t['notesBody'], style: small),
        const SizedBox(height: 4),
        Wrap(spacing: 8, children: [
          OutlinedButton.icon(
            icon: const Icon(Icons.copy, size: 18),
            label: Text(_t['notesCopy']),
            onPressed: () {
              Clipboard.setData(ClipboardData(text: _notesReport()));
              _snack(_t['notesCopied']);
            },
          ),
          TextButton(
            onPressed: () => setState(_notes.clear),
            child: Text(_t['notesClear']),
          ),
        ]),
        const SizedBox(height: 4),
        ExcludeSemantics(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              for (final n in _notes)
                Padding(
                  padding: const EdgeInsets.symmetric(vertical: 2),
                  child: Text(
                    '${n.clock}  ${n.text}${n.times > 1 ? '  (×${n.times})' : ''}',
                    style: small,
                  ),
                ),
            ],
          ),
        ),
      ],
    );
  }

  /// What the dictation costs and what is going on
  /// right now (state, level, errors, the fallback window's text).
  Widget _statusStrip() {
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            if (_recordedMs > 0)
              Text(
                _t.fmt('usageLine', {
                  'u': _clock(_uploadedMs),
                  'r': _clock(_recordedMs),
                  'x': (_uploadedMs / _recordedMs).toStringAsFixed(1),
                }),
                style: Theme.of(context).textTheme.bodySmall,
              ),
            const SizedBox(height: 8),
            // What changes during dictation sits behind one fixed
            // accessibility node per area whose label changes: nodes
            // appearing and vanishing several times a second made Flutter's
            // Windows accessibility bridge log "Failed to update ui::AXTree".
            Semantics(
              container: true,
              label: _t.fmt('status', {'s': _state}),
              child: ExcludeSemantics(child: Text('$_state${_speech ? ' · ${_t['speech']}' : ''}')),
            ),
            const SizedBox(height: 6),
            ExcludeSemantics(child: LinearProgressIndicator(value: ((_level + 60) / 60).clamp(0.0, 1.0))),
            if (_notes.isNotEmpty) _notesTile(),
            if (_suggestion.isNotEmpty) Padding(padding: const EdgeInsets.only(top: 4), child: Text(_t.fmt('suggested', {'s': _suggestion}))),
            if (_fallbackReason != null) ...[const SizedBox(height: 8), _fallbackCard()],
            if (_interim.isNotEmpty) ...[
              const SizedBox(height: 8),
              ExcludeSemantics(child: Text(_interim, style: const TextStyle(fontStyle: FontStyle.italic))),
            ],
            if (_finals.isNotEmpty) ...[
              const SizedBox(height: 8),
              Semantics(
                container: true,
                label: _t.fmt('lastRecognised', {'s': _finals.last}),
                child: ExcludeSemantics(child: Text(_finals.last, maxLines: 3, overflow: TextOverflow.ellipsis)),
              ),
            ],
          ],
        ),
      ),
    );
  }

  // ------------------------------------------------ general settings

  Widget _generalPage() {
    return ListView(
      padding: const EdgeInsets.all(16),
      children: [
        _appLanguageSection(),
        const SizedBox(height: 16),
        _micSection(),
        const SizedBox(height: 16),
        _signsSection(),
        if (_floatingSupported) ...[const SizedBox(height: 16), _floatingSection()],
        if (_buttonsMovable) ...[const SizedBox(height: 16), _positionsSection()],
        if (BackgroundControl.supported) ...[const SizedBox(height: 16), _backgroundSection()],
        if (otherAppsCard() case final card?) ...[const SizedBox(height: 16), card],
      ],
    );
  }

  Widget _appLanguageSection() {
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(_t.appLanguage, style: Theme.of(context).textTheme.titleMedium),
            DropdownButton<String>(
              value: _appLanguage.isEmpty ? 'eng' : _appLanguage,
              isExpanded: true,
              items: [for (final code in UiStrings.codes) DropdownMenuItem(value: code, child: Text(UiStrings.of(code).name))],
              onChanged: (code) {
                if (code == null) return;
                (_settings['app'] ??= <String, dynamic>{})['language'] = code == 'eng' ? '' : code;
                _saveSettings();
                _sendButtonHints();
              },
            ),
          ],
        ),
      ),
    );
  }

  // ------------------------------------------------ spoken signs

  /// The user's own spoken signs of every dictation language
  /// (`app.signs`, general: the same in every profile).
  Map<String, dynamic> get _signs =>
      ((_settings['app'] ??= <String, dynamic>{}) as Map<String, dynamic>)['signs'] ??= <String, dynamic>{};

  /// A sign as the list shows it.
  String _signShown(String written) => switch (written) {
        '\n' => '↵  ${_t['signNewLine']}',
        '\n\n' => '¶  ${_t['signNewParagraph']}',
        ' ' => '␣',
        _ => written,
      };

  Widget _signsSection() {
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(_t['signsTitle'], style: Theme.of(context).textTheme.titleMedium),
            const SizedBox(height: 4),
            Text(_t['signsBody'], style: Theme.of(context).textTheme.bodySmall),
            const SizedBox(height: 8),
            OutlinedButton.icon(
              onPressed: _openSigns,
              icon: const Icon(Icons.edit_outlined),
              label: Text(_t['signsOpen']),
            ),
          ],
        ),
      ),
    );
  }

  /// The page of the spoken signs, one dictation language at a time: the
  /// built-in words with a switch each, and the user's own words (a new
  /// word for a sign, or another sign for a built-in word).
  void _openSigns() {
    var language = _settings['providers']['language'] as String? ?? '';
    if (!kLanguages.containsKey(language)) language = '';
    final say = TextEditingController();
    final write = TextEditingController();
    Navigator.push(
      context,
      MaterialPageRoute<void>(
        builder: (_) => StatefulBuilder(
          builder: (page, setPage) {
            final small = Theme.of(page).textTheme.bodySmall;
            final scheme = Theme.of(page).colorScheme;
            final own = ((_signs[language] ??= <dynamic>[]) as List).cast<Map<String, dynamic>>();
            String key(String w) => w.trim().toLowerCase();
            Map<String, dynamic>? ownFor(String said) => own.where((e) => key(e['say'] as String) == key(said)).firstOrNull;
            final builtin = builtinSigns(language: language);
            // The user's own: everything with something written.
            final added = own.where((e) => (e['write'] as String? ?? '').isNotEmpty).toList();
            void changed() {
              own.removeWhere((e) => (e['say'] as String).trim().isEmpty);
              if (own.isEmpty) _signs.remove(language);
              _saveSettings();
              setPage(() {});
            }

            // ↵ and ¶ in the field stand for a new line and a new paragraph.
            final written = switch (write.text.trim()) { '↵' => '\n', '¶' => '\n\n', _ => write.text.trim() };
            final words = say.text.trim().split(RegExp(r'\s+')).where((w) => w.isNotEmpty).length;
            final canAdd = words >= 1 && words <= 3 && (written.isNotEmpty || write.text == ' ');
            void add() {
              final said = say.text.trim();
              own.removeWhere((e) => key(e['say'] as String) == key(said));
              own.add(<String, dynamic>{'say': said, 'write': write.text == ' ' ? ' ' : written});
              say.clear();
              write.clear();
              changed();
            }

            return Scaffold(
              appBar: AppBar(title: Text(_t['signsTitle'])),
              body: ListView(
                padding: const EdgeInsets.all(16),
                children: [
                  Text(_t['signsLanguage'], style: Theme.of(page).textTheme.titleSmall),
                  DropdownButton<String>(
                    value: language,
                    isExpanded: true,
                    items: kLanguages.entries.map((e) => DropdownMenuItem(value: e.key, child: Text(e.value))).toList(),
                    onChanged: (l) => setPage(() => language = l ?? ''),
                  ),
                  const SizedBox(height: 4),
                  Text(_t['signsApply'], style: small),
                  const SizedBox(height: 16),
                  Text(_t['signsOwn'], style: Theme.of(page).textTheme.titleSmall),
                  Row(crossAxisAlignment: CrossAxisAlignment.end, children: [
                    Expanded(
                      flex: 3,
                      child: TextField(
                        controller: say,
                        decoration: InputDecoration(labelText: _t['signSay'], isDense: true),
                        onChanged: (_) => setPage(() {}),
                      ),
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      flex: 2,
                      child: TextField(
                        controller: write,
                        decoration: InputDecoration(labelText: _t['signWrite'], isDense: true),
                        onChanged: (_) => setPage(() {}),
                        onSubmitted: (_) => canAdd ? add() : null,
                      ),
                    ),
                    IconButton(
                      tooltip: _t['signNewLine'],
                      icon: const Text('↵', style: TextStyle(fontSize: 20)),
                      onPressed: () => setPage(() => write.text = '↵'),
                    ),
                    IconButton(
                      tooltip: _t['signNewParagraph'],
                      icon: const Text('¶', style: TextStyle(fontSize: 20)),
                      onPressed: () => setPage(() => write.text = '¶'),
                    ),
                  ]),
                  const SizedBox(height: 4),
                  Text(_t['signsHint'], style: small),
                  const SizedBox(height: 8),
                  Align(
                    alignment: Alignment.centerLeft,
                    child: FilledButton.tonalIcon(
                      onPressed: canAdd ? add : null,
                      icon: const Icon(Icons.add),
                      label: Text(_t['addWord']),
                    ),
                  ),
                  for (final e in added)
                    Row(children: [
                      Expanded(flex: 3, child: Text(e['say'] as String)),
                      Expanded(flex: 2, child: Text(_signShown(e['write'] as String))),
                      IconButton(
                        visualDensity: VisualDensity.compact,
                        iconSize: 20,
                        icon: const Icon(Icons.delete_outline),
                        tooltip: _t['remove'],
                        onPressed: () {
                          own.remove(e);
                          changed();
                        },
                      ),
                    ]),
                  const SizedBox(height: 16),
                  Text(_t['signsBuiltin'], style: Theme.of(page).textTheme.titleSmall),
                  if (builtin.isEmpty) Text(_t['signsNone'], style: small),
                  for (final b in builtin)
                    // A built-in word the user gave another sign stands
                    // above, among the user's own.
                    if ((ownFor(b.say)?['write'] as String? ?? '').isEmpty)
                      Row(children: [
                        Expanded(flex: 3, child: Text(b.say)),
                        Expanded(
                          flex: 2,
                          child: Text(_signShown(b.write), style: TextStyle(color: scheme.onSurfaceVariant)),
                        ),
                        Switch(
                          value: ownFor(b.say) == null,
                          onChanged: (on) {
                            own.removeWhere((e) => key(e['say'] as String) == key(b.say));
                            if (!on) own.add(<String, dynamic>{'say': b.say, 'write': ''});
                            changed();
                          },
                        ),
                      ]),
                ],
              ),
            );
          },
        ),
      ),
    ).then((_) {
      say.dispose();
      write.dispose();
    });
  }

  // ------------------------------------------------ wizard

  Map<String, dynamic>? get _wizardProfile => _wizardId == null ? null : _profiles.byId(_wizardId!);

  /// New profile (no [id]): created from the active one with the
  /// impaired preset and made active, so the steps edit it live. An
  /// existing profile is made active first for the same reason.
  Future<void> _startWizard({String? id}) async {
    if (_listening) _stop();
    _wizardPrevActive = _profiles.activeId;
    if (id == null) {
      final n = _profiles.list.length;
      final p = _profiles.create(title: '${_t['newProfile']} $n', impaired: true, color: n % kProfileColors.length);
      _wizardNew = true;
      id = p['id'] as String;
    } else {
      _wizardNew = false;
    }
    if (id != _profiles.activeId) {
      _profiles.activate(id);
      await _saveSettings();
      await _loadKey();
      _voiceModel = null;
      _voiceOn = false;
      await _loadVoice();
      _applyVoice();
    }
    final p = _profiles.byId(id)!;
    _nameCtl.text = p['title'] as String? ?? '';
    _subCtl.text = p['subtitle'] as String? ?? '';
    if (mounted) {
      setState(() {
        _wizardId = id;
        _wizardStep = 0;
        _tab = 0;
      });
    }
  }

  Future<void> _finishWizard() async {
    final p = _wizardProfile;
    if (p != null && (p['title'] as String? ?? '').trim().isEmpty) p['title'] = _t['newProfile'];
    await _saveSettings();
    if (mounted) setState(() => _wizardStep = null);
  }

  Future<void> _cancelWizard() async {
    if (_wizardNew && _wizardId != null) {
      final id = _wizardId!;
      _profiles.delete(id);
      await _saveSettings();
      if (_wizardPrevActive != null && _profiles.byId(_wizardPrevActive!) != null && _wizardPrevActive != _profiles.activeId) {
        _profiles.activate(_wizardPrevActive!);
        await _saveSettings();
      }
      await _loadKey();
      _voiceModel = null;
      _voiceOn = false;
      await _loadVoice();
      _applyVoice();
    } else {
      // Edits of an existing profile are saved as they are made.
      await _saveSettings();
    }
    if (mounted) setState(() => _wizardStep = null);
  }

  Widget _wizardScaffold() {
    final step = _wizardStep!;
    final p = _wizardProfile;
    if (p == null) {
      WidgetsBinding.instance.addPostFrameCallback((_) => setState(() => _wizardStep = null));
      return const Scaffold(body: SizedBox.shrink());
    }
    final titles = ['stepProfile', 'stepProvider', 'stepLanguage', 'stepCorrection', 'stepCommands', 'stepImpaired'];
    final body = switch (step) {
      0 => _identityStep(p),
      1 => _providerSection(),
      2 => _languageSection(),
      3 => _correctionSection(),
      4 => Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            _commandsSection(),
            const SizedBox(height: 16),
            _vocabularySection(),
          ],
        ),
      _ => Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            _impairedSection(),
            const SizedBox(height: 16),
            _ventilatorSection(),
          ],
        ),
    };
    final last = step == _wizardSteps - 1;
    return PopScope(
      canPop: false,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop) {
          if (step > 0) {
            setState(() => _wizardStep = step - 1);
          } else {
            _cancelWizard();
          }
        }
      },
      child: Scaffold(
        appBar: AppBar(
          leading: IconButton(icon: const Icon(Icons.close), tooltip: _t['cancel'], onPressed: _cancelWizard),
          title: Text(_t.fmt('stepOf', {'n': step + 1, 't': _wizardSteps})),
        ),
        body: Center(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 720),
            child: _CopyArea(child: ListView(
              padding: const EdgeInsets.all(16),
              children: [
                LinearProgressIndicator(value: (step + 1) / _wizardSteps),
                const SizedBox(height: 16),
                Text(_t[titles[step]], style: Theme.of(context).textTheme.headlineSmall),
                const SizedBox(height: 4),
                Text(_t['${titles[step]}Body']),
                const SizedBox(height: 16),
                body,
              ],
            )),
          ),
        ),
        bottomNavigationBar: SafeArea(
          child: Padding(
            padding: const EdgeInsets.all(12),
            child: Row(children: [
              if (step > 0)
                OutlinedButton.icon(
                  onPressed: () => setState(() => _wizardStep = step - 1),
                  icon: const Icon(Icons.chevron_left),
                  label: Text(_t['back']),
                ),
              const Spacer(),
              FilledButton.icon(
                onPressed: last ? _finishWizard : () => setState(() => _wizardStep = step + 1),
                icon: Icon(last ? Icons.check : Icons.chevron_right),
                label: Text(_t[last ? 'finish' : 'next']),
              ),
            ]),
          ),
        ),
      ),
    );
  }

  /// Step 0: name, subtitle, icon and colour.
  Widget _identityStep(Map<String, dynamic> p) {
    final isDefault = p['id'] == kDefaultProfileId;
    final color = profileColor(p);
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(children: [
              Container(
                width: 56,
                height: 56,
                decoration: BoxDecoration(color: color, borderRadius: BorderRadius.circular(16)),
                child: Icon(profileIcon(p), color: Colors.white, size: 30),
              ),
              const SizedBox(width: 12),
              Expanded(
                child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                  Text(p['title'] as String? ?? '', style: Theme.of(context).textTheme.titleMedium),
                  if ((p['subtitle'] as String? ?? '').isNotEmpty) Text(p['subtitle'] as String),
                ]),
              ),
            ]),
            const SizedBox(height: 12),
            TextField(
              controller: _nameCtl,
              enabled: !isDefault,
              decoration: InputDecoration(
                labelText: _t['profileName'],
                helperText: isDefault ? _t['defaultFixedName'] : null,
                suffixIcon: isDefault ? null : _clearX(_nameCtl, onChanged: (v) => setState(() => p['title'] = v)),
              ),
              onChanged: (v) => setState(() => p['title'] = v),
            ),
            TextField(
              controller: _subCtl,
              decoration: InputDecoration(
                labelText: _t['profileSubtitle'],
                suffixIcon: _clearX(_subCtl, onChanged: (v) => setState(() => p['subtitle'] = v)),
              ),
              onChanged: (v) => setState(() => p['subtitle'] = v),
            ),
            const SizedBox(height: 16),
            Text(_t['profileIcon'], style: Theme.of(context).textTheme.titleSmall),
            const SizedBox(height: 4),
            Wrap(
              spacing: 8,
              runSpacing: 8,
              children: [
                for (final e in kProfileIcons.entries)
                  Semantics(
                    button: true,
                    selected: p['icon'] == e.key,
                    label: e.key,
                    child: Material(
                      color: p['icon'] == e.key ? color : Theme.of(context).colorScheme.surfaceContainerHighest,
                      borderRadius: BorderRadius.circular(12),
                      child: InkWell(
                        borderRadius: BorderRadius.circular(12),
                        onTap: () => setState(() => p['icon'] = e.key),
                        child: SizedBox(
                          width: 48,
                          height: 48,
                          child: Icon(e.value, color: p['icon'] == e.key ? Colors.white : null),
                        ),
                      ),
                    ),
                  ),
              ],
            ),
            const SizedBox(height: 16),
            Text(_t['profileColor'], style: Theme.of(context).textTheme.titleSmall),
            const SizedBox(height: 4),
            Wrap(
              spacing: 8,
              runSpacing: 8,
              children: [
                for (var i = 0; i < kProfileColors.length; i++)
                  Semantics(
                    button: true,
                    selected: (p['color'] as num?)?.toInt() == i,
                    label: '${_t['profileColor']} ${i + 1}',
                    child: InkWell(
                      borderRadius: BorderRadius.circular(24),
                      onTap: () => setState(() => p['color'] = i),
                      child: Container(
                        width: 44,
                        height: 44,
                        decoration: BoxDecoration(
                          color: kProfileColors[i],
                          shape: BoxShape.circle,
                          border: Border.all(
                            color: (p['color'] as num?)?.toInt() == i ? Theme.of(context).colorScheme.onSurface : Colors.transparent,
                            width: 3,
                          ),
                        ),
                        child: (p['color'] as num?)?.toInt() == i ? const Icon(Icons.check, color: Colors.white) : null,
                      ),
                    ),
                  ),
              ],
            ),
          ],
        ),
      ),
    );
  }

  /// The training-mode settings (`text.training`), created when missing.
  Map<String, dynamic> _training() {
    final text = (_settings['text'] ??= <String, dynamic>{}) as Map<String, dynamic>;
    final t = (text['training'] ??= <String, dynamic>{'enabled': true, 'words': <dynamic>[]}) as Map<String, dynamic>;
    t['words'] ??= <dynamic>[];
    t['enabled'] ??= true;
    return t;
  }

  static String _normWord(String s) => s.toLowerCase().replaceAll(RegExp(r'[^\p{L}\p{N}]', unicode: true), '');

  /// Store what the recogniser heard for [word] (nothing when it heard
  /// the word itself), with the speech service that heard it: a form is
  /// used only with its own service.
  void _learn(String word, String heard, {String? provider}) {
    final service = provider ?? _provider;
    final words = _training()['words'] as List;
    var entry = words.cast<Map<String, dynamic>>().where((e) => _normWord(e['word'] as String) == _normWord(word)).firstOrNull;
    if (entry == null) {
      entry = <String, dynamic>{'word': word, 'heard': <dynamic>[], 'always': false};
      words.add(entry);
    }
    final h = heard.trim().replaceAll(RegExp(r'[.,!?;:]+$'), '');
    if (h.isEmpty || _normWord(h) == _normWord(word)) return;
    final forms = (entry['heard'] ??= <dynamic>[]) as List;
    final same = forms
        .cast<Map<String, dynamic>>()
        .where((f) => (f['provider'] ?? '') == service && _normWord(f['text'] as String) == _normWord(h))
        .firstOrNull;
    if (same != null) {
      same['count'] = ((same['count'] as num?) ?? 0) + 1;
    } else {
      forms.add(<String, dynamic>{'text': h, 'count': 1, 'provider': service});
    }
  }

  /// Say [word] [takes] times; each take goes to the recogniser without
  /// hints and the answers become the word's heard forms.
  Future<void> _trainWord(String word, {int takes = 5, String? provider}) async {
    if (word.isEmpty) return;
    // The service the word is said to: the one in use, or another one
    // chosen on the page of the words (with its own key).
    final service = provider == null || provider.isEmpty ? _provider : provider;
    String key = '';
    try {
      key = await _secure.read(key: 'api_key:$service') ?? '';
    } catch (_) {}
    if (key.isEmpty) {
      _snack(_t.noKey(service));
      return;
    }
    var settingsJson = jsonEncode(_settings);
    if (service != _provider) {
      final other = jsonDecode(settingsJson) as Map<String, dynamic>;
      (other['providers'] as Map<String, dynamic>)['active'] = service;
      settingsJson = jsonEncode(other);
    }
    final denied = await ensureMicPermission();
    if (denied != null) {
      _snack(denied);
      return;
    }
    // Nothing may dictate while the takes are recorded.
    _engine.setVoiceTraining(active: true);
    final step = ValueNotifier<_VoiceStep>(_VoiceStep(_t.fmt('getReadyWord', {'w': word}), _StepKind.info));
    var cancelled = false;
    final heardAll = <String>[];
    if (!mounted) return;
    showDialog<void>(
      context: context,
      barrierDismissible: false,
      builder: (ctx) => AlertDialog(
        title: Text(_t.fmt('trainWordTitle', {'w': word})),
        content: ValueListenableBuilder<_VoiceStep>(
          valueListenable: step,
          builder: (_, st, _) => Column(mainAxisSize: MainAxisSize.min, children: [
            Icon(st.icon, size: 48, color: st.color(Theme.of(ctx).colorScheme)),
            const SizedBox(height: 12),
            Text(st.text, style: Theme.of(ctx).textTheme.titleMedium, textAlign: TextAlign.center),
            const SizedBox(height: 16),
            if (st.kind == _StepKind.listening) const LinearProgressIndicator(),
          ]),
        ),
        actions: [
          TextButton(
            onPressed: () {
              cancelled = true;
              Navigator.of(ctx).pop();
            },
            child: Text(_t['close']),
          ),
        ],
      ),
    ).then((_) => cancelled = true);
    Future<void> show(String text, _StepKind kind, [int ms = 0]) async {
      step.value = _VoiceStep(text, kind);
      if (ms > 0) await Future<void>.delayed(Duration(milliseconds: ms));
    }

    try {
      await show(_t['getReady'], _StepKind.info, 1200);
      var n = 1;
      var failures = 0;
      while (!cancelled && n <= takes) {
        await show(_t.fmt('sayWordTake', {'w': word, 'n': n, 't': takes}), _StepKind.listening);
        try {
          final heard = await trainingTake(settingsJson: settingsJson, credential: key, timeoutSecs: 10);
          if (cancelled) break;
          heardAll.add(heard);
          _learn(word, heard, provider: service);
          await show(heard.isEmpty ? _t['heardNothing'] : _t.fmt('heardTake', {'s': heard, 'n': n, 't': takes}), _StepKind.ok, 1400);
          n++;
        } catch (e) {
          if (cancelled) break;
          failures++;
          await show(_t.fmt('didntCatch', {'e': e}), _StepKind.retry, 1800);
          if (failures >= 3) break;
        }
      }
      if (heardAll.isNotEmpty) {
        await _saveSettings();
        final forms = heardAll.where((h) => h.isNotEmpty && _normWord(h) != _normWord(word)).toSet();
        final hits = heardAll.where((h) => _normWord(h) == _normWord(word)).length;
        await show(
          forms.isEmpty
              ? _t.fmt('trainedAsIs', {'w': word, 'n': hits, 't': heardAll.length})
              : _t.fmt('trainedLearned', {'w': word, 's': forms.join(', ')}),
          _StepKind.ok,
          3500,
        );
      }
    } finally {
      _engine.setVoiceTraining(active: false);
      if (!cancelled && mounted) Navigator.of(context, rootNavigator: true).pop();
      _applyVoice();
      if (mounted) setState(() {});
    }
  }

  /// Teach from the last recognised text: tap the first and the last wrong
  /// word, enter (or pick) the right one, Teach. The tapped stretch becomes
  /// a heard form of the word — as it comes back inside a sentence, which
  /// differs from the word said alone.
  List<Widget> _teachFromText(List<Map<String, dynamic>> learned) {
    if (_finals.isEmpty) return const [];
    if (_teachFinals != _finals.length) {
      _teachFinals = _finals.length;
      _teachFrom = _teachTo = null;
    }
    final all = _finals.join(' ').split(RegExp(r'\s+')).where((w) => w.isNotEmpty).toList();
    final words = all.length > 40 ? all.sublist(all.length - 40) : all;
    final from = _teachFrom, to = _teachTo;
    final selected = from == null || to == null ? '' : words.sublist(from, to + 1).join(' ');
    return [
      const SizedBox(height: 8),
      Text(_t['teachTitle'], style: Theme.of(context).textTheme.titleSmall),
      Text(_t['teachBody']),
      Wrap(
        spacing: 4,
        runSpacing: 0,
        children: [
          for (var i = 0; i < words.length; i++)
            FilterChip(
              // Chosen words are shown by their colour: a tick would make
              // the chip wider and move the words behind it.
              showCheckmark: false,
              label: Text(words[i]),
              selected: from != null && to != null && i >= from && i <= to,
              onSelected: (_) => setState(() {
                // The one selected word tapped again: nothing selected.
                if (from == i && to == i) {
                  _teachFrom = _teachTo = null;
                } else if (from == null || to == null || i < from || (from != to)) {
                  _teachFrom = _teachTo = i;
                } else {
                  _teachTo = i;
                }
              }),
            ),
        ],
      ),
      if (selected.isNotEmpty)
        Row(children: [
          Expanded(child: Text('„$selected“ → «${_trainCtl.text.trim().isEmpty ? '…' : _trainCtl.text.trim()}»')),
          FilledButton.tonal(
            onPressed: _trainCtl.text.trim().isEmpty
                ? null
                : () {
                    final word = _trainCtl.text.trim();
                    _learn(word, selected);
                    _saveSettings();
                    _snack(_t.learned(word, selected));
                    setState(() => _teachFrom = _teachTo = null);
                  },
            child: Text(_t['teach']),
          ),
          const SizedBox(width: 8),
          TextButton(
            onPressed: () => setState(() => _teachFrom = _teachTo = null),
            child: Text(_t['cancel']),
          ),
        ]),
      if (selected.isNotEmpty && learned.isNotEmpty)
        Wrap(
          spacing: 4,
          children: [
            for (final e in learned)
              ActionChip(
                label: Text(e['word'] as String),
                onPressed: () => setState(() => _trainCtl.text = e['word'] as String),
              ),
          ],
        ),
    ];
  }

  /// A personal profile with impaired speech: only there is each moment
  /// read several times, and only there can heard forms be swapped.
  bool get _canReplace =>
      !_profiles.activeIsDefault && (_settings['sound'] as Map<String, dynamic>)['impaired_voice'] != false;

  /// The words of the field, one or several separated by commas, into
  /// the vocabulary (a word already there stays as it is).
  void _addWords(String entered) {
    final added = entered.split(',').map((w) => w.trim()).where((w) => w.isNotEmpty).toList();
    if (added.isEmpty) return;
    for (final w in added) {
      _learn(w, '');
    }
    _trainCtl.clear();
    _saveSettings();
    _snack(_t.fmt('vocabAdded', {'w': added.join(', ')}));
  }

  /// The vocabulary: one list of the profile's own words with two uses,
  /// each on its switch. Sent to the speech service as words to expect
  /// (`text.word_proposals`); and, for a word that was also said five
  /// times, what the service hears for it written as the word
  /// (`text.training.enabled`), which needs a trained word to switch on.
  Widget _vocabularySection() {
    final t = _training();
    final words = (t['words'] as List).cast<Map<String, dynamic>>();
    final text = _settings['text'] as Map<String, dynamic>;
    final hasKey = _keyTail != null;
    final canReplace = _canReplace;
    final trained = words.any((e) => ((e['heard'] as List?) ?? const []).isNotEmpty);
    final entered = _trainCtl.text.trim();
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(_t['vocabTitle'], style: Theme.of(context).textTheme.titleMedium),
            const SizedBox(height: 4),
            Text(_t['vocabBodyTrain'], style: Theme.of(context).textTheme.bodySmall),
            SwitchListTile(
              contentPadding: EdgeInsets.zero,
              title: Text(_t['proposalsSwitch']),
              subtitle: Text(_t['proposalsSwitchBody']),
              value: text['word_proposals'] != false,
              onChanged: (b) {
                text['word_proposals'] = b;
                _saveSettings();
              },
            ),
            // Always shown; it can be turned on once a word was said five
            // times, in a personal profile with impaired speech.
            SwitchListTile(
              contentPadding: EdgeInsets.zero,
              title: Text(_t['replaceSwitch']),
              subtitle: Text(_t[!canReplace
                  ? 'replaceNeedsImpaired'
                  : (trained ? 'replaceSwitchBody' : 'replaceNeedsTraining')]),
              value: canReplace && trained && t['enabled'] != false,
              onChanged: canReplace && trained
                  ? (b) {
                      t['enabled'] = b;
                      _saveSettings();
                    }
                  : null,
            ),
            TextField(
              controller: _trainCtl,
              decoration: InputDecoration(
                labelText: _t['vocabWord'],
                hintText: _t['wordHint'],
                suffixIcon: _clearX(_trainCtl, onChanged: (_) => setState(() {})),
              ),
              onChanged: (_) => setState(() {}),
              onSubmitted: _addWords,
            ),
            const SizedBox(height: 8),
            Wrap(
              spacing: 8,
              runSpacing: 8,
              children: [
                FilledButton.tonalIcon(
                  onPressed: entered.isEmpty ? null : () => _addWords(_trainCtl.text),
                  icon: const Icon(Icons.add),
                  label: Text(_t['addWord']),
                ),
                // One word, said five times to the speech service in use.
                FilledButton.icon(
                  onPressed: hasKey && _state != 'Listening' && entered.isNotEmpty && !entered.contains(',')
                      ? () async {
                          await _trainWord(entered);
                          if (mounted) setState(() => _trainCtl.clear());
                        }
                      : null,
                  icon: const Icon(Icons.mic),
                  label: Text(_t['addAndTrain']),
                ),
              ],
            ),
            if (!hasKey) Padding(padding: const EdgeInsets.only(top: 4), child: Text(_t['enterKeyFirst'])),
            if (canReplace) ..._teachFromText(words),
            const SizedBox(height: 8),
            // The words have a page of their own (per profile).
            OutlinedButton.icon(
              onPressed: _openTrainedWords,
              icon: const Icon(Icons.list_alt),
              label: Text(_t.fmt('vocabWords', {'n': words.length})),
            ),
          ],
        ),
      ),
    );
  }

  /// The page of the active profile's vocabulary: each word with what a
  /// speech service heard for it (when it was said five times), a small
  /// play button to say it (where words are trained) and a button to
  /// delete it. The chips at the top choose whose heard
  /// forms are shown: every service hears in its own way, and only the
  /// forms of the service in use (and those stored before the service
  /// was kept) are applied.
  void _openTrainedWords() {
    // '' stands for the forms without a service.
    var shown = _provider;
    final search = TextEditingController();
    Navigator.push(
      context,
      MaterialPageRoute<void>(
        builder: (_) => StatefulBuilder(
          builder: (page, setPage) {
            final t = _training();
            final words = (t['words'] as List).cast<Map<String, dynamic>>();
            final hasKey = _keyTail != null;
            final scheme = Theme.of(page).colorScheme;
            final small = Theme.of(page).textTheme.bodySmall;
            List<Map<String, dynamic>> formsOf(Map<String, dynamic> e) =>
                ((e['heard'] as List?) ?? const []).cast<Map<String, dynamic>>();
            final withForms = {
              for (final e in words)
                for (final f in formsOf(e)) (f['provider'] ?? '') as String,
            };
            // Every service the app has, then services of earlier builds
            // that still hold forms, then the forms without a service.
            final services = [
              ..._providers,
              if (!_providers.contains(_provider)) _provider,
              ...withForms.where((p) => p.isNotEmpty && p != _provider && !_providers.contains(p)).toList()..sort(),
              if (withForms.contains('')) '',
            ];
            // The heard forms of the shown service, of every word, also
            // under [target] (one service, or null for all of them).
            void copyForms(String? target) {
              final to = [for (final s in services) if (s.isNotEmpty && s != shown && (target == null || s == target)) s];
              var n = 0;
              for (final e in words) {
                final forms = (e['heard'] ??= <dynamic>[]) as List;
                final from = formsOf(e).where((f) => (f['provider'] ?? '') == shown).toList();
                for (final f in from) {
                  for (final s in to) {
                    final there = formsOf(e).any((g) => (g['provider'] ?? '') == s && _normWord(g['text'] as String) == _normWord(f['text'] as String));
                    if (there) continue;
                    forms.add(<String, dynamic>{'text': f['text'], 'count': f['count'] ?? 1, 'provider': s});
                    n++;
                  }
                }
              }
              _snack(_t.fmt('formsCopied', {'n': n, 'p': target == null ? _t['copyFormsAll'] : _providerName(target)}));
            }

            if (!services.contains(shown)) shown = _provider;
            // In the order of the alphabet, and only what the search finds.
            final wanted = search.text.trim().toLowerCase();
            final listed = words.where((e) => (e['word'] as String).toLowerCase().contains(wanted)).toList()
              ..sort((a, b) => (a['word'] as String).toLowerCase().compareTo((b['word'] as String).toLowerCase()));
            void changed() {
              _saveSettings();
              setPage(() {});
              if (mounted) setState(() {});
            }

            return Scaffold(
              appBar: AppBar(
                title: Text('${_t.fmt('vocabWords', {'n': words.length})} – ${_profiles.active['title'] ?? ''}'),
              ),
              body: words.isEmpty
                  ? Center(child: Text(_t['noVocab']))
                  : Column(
                      children: [
                        Padding(
                          padding: const EdgeInsets.fromLTRB(16, 8, 16, 4),
                          child: TextField(
                            controller: search,
                            decoration: InputDecoration(
                              isDense: true,
                              prefixIcon: const Icon(Icons.search),
                              hintText: _t['searchVocab'],
                              suffixIcon: _clearX(search, onChanged: (_) => setPage(() {})),
                            ),
                            onChanged: (_) => setPage(() {}),
                          ),
                        ),
                        Padding(
                            padding: const EdgeInsets.fromLTRB(16, 4, 16, 4),
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Wrap(
                                  spacing: 8,
                                  runSpacing: 4,
                                  children: [
                                    for (final s in services)
                                      // The line below marks the service in use.
                                      Column(
                                        mainAxisSize: MainAxisSize.min,
                                        children: [
                                          ChoiceChip(
                                            visualDensity: VisualDensity.compact,
                                            showCheckmark: false,
                                            avatar: chipTick(s == shown),
                                            label: Text(s.isEmpty ? _t['formsEarlier'] : _providerName(s)),
                                            selected: s == shown,
                                            onSelected: (_) => setPage(() => shown = s),
                                          ),
                                          Container(
                                            height: 3,
                                            width: 28,
                                            decoration: BoxDecoration(
                                              color: s == _provider ? scheme.primary : Colors.transparent,
                                              borderRadius: BorderRadius.circular(2),
                                            ),
                                          ),
                                        ],
                                      ),
                                    PopupMenuButton<String>(
                                      tooltip: _t['copyForms'],
                                      enabled: withForms.contains(shown),
                                      icon: const Icon(Icons.copy_all),
                                      onSelected: (to) {
                                        copyForms(to.isEmpty ? null : to);
                                        changed();
                                      },
                                      itemBuilder: (_) => [
                                        PopupMenuItem(enabled: false, child: Text(_t['copyForms'])),
                                        for (final s in services)
                                          if (s.isNotEmpty && s != shown) PopupMenuItem(value: s, child: Text(_providerName(s))),
                                        PopupMenuItem(value: '', child: Text(_t['copyFormsAll'])),
                                      ],
                                    ),
                                  ],
                                ),
                                const SizedBox(height: 4),
                                Text(_t['formsPerService'], style: small),
                              ],
                            ),
                          ),
                        Expanded(
                          child: ListView.separated(
                            padding: const EdgeInsets.fromLTRB(16, 0, 8, 16),
                            itemCount: listed.length,
                            separatorBuilder: (_, _) => const Divider(height: 1),
                            itemBuilder: (_, n) {
                              final e = listed[n];
                              final heard = formsOf(e).where((f) => (f['provider'] ?? '') == shown).toList();
                              return Row(
                                children: [
                                  Expanded(
                                    child: Column(
                                      crossAxisAlignment: CrossAxisAlignment.start,
                                      children: [
                                        Text(e['word'] as String, style: Theme.of(page).textTheme.bodyMedium),
                                        if (heard.isNotEmpty)
                                          Text(
                                            _t.fmt('heardAs', {
                                              's': heard.map((f) => '${f['text']} ×${f['count'] ?? 1}').join(', '),
                                            }),
                                            style: small?.copyWith(color: scheme.onSurfaceVariant),
                                          ),
                                      ],
                                    ),
                                  ),
                                  // Filled: the shown service has heard forms
                                  // of the word. A tap says the word five times.
                                  IconButton(
                                    visualDensity: VisualDensity.compact,
                                    iconSize: 20,
                                    icon: Icon(
                                      heard.isEmpty ? Icons.mic_none : Icons.record_voice_over,
                                      color: heard.isEmpty ? scheme.onSurfaceVariant : scheme.primary,
                                    ),
                                    tooltip: _t[heard.isEmpty ? 'untrainedTip' : 'trainedTip'],
                                    onPressed: (hasKey || (shown.isNotEmpty && shown != _provider)) && _state != 'Listening'
                                        ? () async {
                                            await _trainWord(e['word'] as String, provider: shown);
                                            setPage(() {});
                                          }
                                        : null,
                                  ),
                                  IconButton(
                                    visualDensity: VisualDensity.compact,
                                    iconSize: 20,
                                    icon: const Icon(Icons.delete_outline),
                                    tooltip: _t['remove'],
                                    onPressed: () {
                                      (t['words'] as List).remove(e);
                                      changed();
                                    },
                                  ),
                                ],
                              );
                            },
                          ),
                        ),
                      ],
                    ),
            );
          },
        ),
      ),
    ).then((_) => search.dispose());
  }

  /// The floating buttons' look in the cards: a grey disc, a black glyph.
  static Widget _badge(IconData icon) => CircleAvatar(
        radius: 16,
        backgroundColor: const Color(0xFFDDDDDD),
        child: Icon(icon, size: 18, color: Colors.black),
      );

  Map<String, dynamic> get _providerOpts =>
      (_settings['providers']['options'] as Map<String, dynamic>)[_provider] as Map<String, dynamic>? ?? {};

  Widget _providerSection() {
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(children: [
              _badge(Icons.mic),
              const SizedBox(width: 10),
              Text(_t['providerTitle'], style: Theme.of(context).textTheme.titleMedium),
            ]),
            DropdownButton<String>(
              value: _providers.contains(_provider) ? _provider : null,
              isExpanded: true,
              items: _providers.map((p) => DropdownMenuItem(value: p, child: Text(_providerName(p)))).toList(),
              onChanged: (p) async {
                if (p == null) return;
                _settings['providers']['active'] = p;
                await _saveSettings();
                await _loadKey();
                setState(() {});
                _askConsentAtChoice(p);
              },
            ),
            _keyStatus(),
            ...providerControls(context, t: _t, provider: _provider, sound: _settings['sound'] as Map<String, dynamic>, save: _saveSettings),
            if (_provider == 'azure')
              TextField(
                controller: _regionCtl,
                decoration: InputDecoration(
                  labelText: _t['azureRegion'],
                  helperText: _t['azureRegionHelper'],
                  suffixIcon: _clearX(_regionCtl),
                ),
              ),
            Row(
              children: [
                Expanded(
                  child: TextField(
                    controller: _keyCtl,
                    obscureText: true,
                    decoration: InputDecoration(
                      labelText: _keyStored ? _t['newKey'] : _t.fmt('apiKeyFor', {'p': _providerName(_provider)}),
                      helperText: switch (_provider) {
                        'voiceitt' => 'Format: APP_ID:API_KEY',
                        'azure' => _t['azureKeyHelper'],
                        _ => null,
                      },
                      suffixIcon: _clearX(_keyCtl),
                    ),
                  ),
                ),
                const SizedBox(width: 8),
                FilledButton(onPressed: _saveKey, child: Text(_t['save'])),
              ],
            ),
            ...providerControlsBelowKey(context, t: _t, provider: _provider, sound: _settings['sound'] as Map<String, dynamic>, save: _saveSettings),
          ],
        ),
      ),
    );
  }

  /// Whether a key for the chosen provider is stored, and where.
  Widget _keyStatus() {
    final scheme = Theme.of(context).colorScheme;
    final (IconData icon, Color color, String text) = switch ((_keyReadError, _keyStored)) {
      (final String e, _) => (Icons.error_outline, scheme.error, _t.fmt('keyReadError', {'e': e})),
      (null, true) => (
          Icons.check_circle,
          Colors.green.shade700,
          _t.fmt('keyFound', {'p': _providerName(_provider), 's': _keyStoreName, 'k': _keyTail ?? ''}) +
              (_provider == 'azure' ? ' · ${_t['region']} ${_regionCtl.text.trim()}' : ''),
        ),
      (null, false) => (Icons.key_off, Colors.orange.shade800, _t.fmt('keyNone', {'p': _providerName(_provider)})),
    };
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 4),
      child: Row(
        children: [
          Icon(icon, color: color, size: 20),
          const SizedBox(width: 8),
          Expanded(child: Text(text, style: TextStyle(color: color))),
          if (_keyStored) TextButton(onPressed: _removeKey, child: Text(_t['remove'])),
        ],
      ),
    );
  }

  /// A number setting as "−  value  +" buttons. Not a Material Slider: it
  /// always keeps an overlay (its value bubble) whose accessibility node
  /// moves on every rebuild, which Flutter's Windows bridge rejects with
  /// "Failed to update ui::AXTree". Big buttons are also easier to hit.
  Widget _stepper({
    required String label,
    required num value,
    required num min,
    required num max,
    required num step,
    required String unit,
    required void Function(num) onChanged,
  }) {
    void set(num v) {
      setState(() => onChanged(v.clamp(min, max)));
      _saveSettings();
    }

    final text = '${value.round()} $unit';
    return Row(children: [
      SizedBox(width: 120, child: Text(label)),
      Semantics(
        button: true,
        label: _t.fmt('lower', {'l': label}),
        child: IconButton(
          icon: const Icon(Icons.remove),
          onPressed: value > min ? () => set(value - step) : null,
        ),
      ),
      Semantics(
        label: label,
        value: text,
        child: ExcludeSemantics(
          child: SizedBox(width: 80, child: Text(text, textAlign: TextAlign.center)),
        ),
      ),
      Semantics(
        button: true,
        label: _t.fmt('higher', {'l': label}),
        child: IconButton(
          icon: const Icon(Icons.add),
          onPressed: value < max ? () => set(value + step) : null,
        ),
      ),
    ]);
  }

  // ------------------------------------------------ live correction
  // LanguageTool account (optional): "e-mail:key", stored like a provider key.
  final _ltUserCtl = TextEditingController();
  final _ltKeyCtl = TextEditingController();
  bool _ltStored = false;
  String? _ltTail;

  // Keys of the text-model correctors, stored like provider keys
  // (`api_key:<id>`). The OpenAI key is the speech provider's key as well:
  // entered in either place, it serves both.
  final _correctorKeyCtls = {'openai': TextEditingController(), 'anthropic': TextEditingController()};
  final Map<String, (bool, String?)> _correctorKeys = {};

  /// Word suggestions need a text model as corrector and its key: the
  /// start button is grey while that range is chosen without them.
  void _syncSuggestions() {
    final corrector = (_text['corrector'] as String?) ?? '';
    // A text model with its key, or a speech service that tells what
    // else it heard for a word.
    final available = ((corrector == 'openai' || corrector == 'anthropic') && (_correctorKeys[corrector]?.$1 ?? false)) || serviceSuggests(_settings);
    _engine.setSuggestionsAvailable(available: available);
    KeyboardBridge.setSuggestionsAvailable(available);
  }

  Future<void> _loadCorrectorKey(String id) async {
    try {
      final k = await _secure.read(key: 'api_key:$id') ?? '';
      _correctorKeys[id] = (k.isNotEmpty, k.isEmpty ? null : k.substring(k.length > 4 ? k.length - 4 : 0));
      if (k.isNotEmpty) _engine.setCredential(provider: id, secret: k);
    } catch (_) {
      _correctorKeys[id] = (false, null);
    }
    if (mounted) setState(() {});
    _syncSuggestions();
  }

  Future<void> _saveCorrectorKey(String id) async {
    final k = _correctorKeyCtls[id]!.text.trim();
    if (k.isEmpty) return;
    try {
      _engine.setCredential(provider: id, secret: k);
      await _secure.write(key: 'api_key:$id', value: k);
      _correctorKeyCtls[id]!.text = '';
      _snack(_t.keySaved(_keyStoreName));
    } catch (e) {
      _snack(_t.savingFailed('$e'));
    }
    await _loadCorrectorKey(id);
    // The speech provider's card shows the same key.
    if (id == _provider) await _loadKey();
    if (mounted) setState(() {});
  }

  Future<void> _removeCorrectorKey(String id) async {
    try {
      await _secure.delete(key: 'api_key:$id');
      _engine.setCredential(provider: id, secret: '');
    } catch (_) {}
    await _loadCorrectorKey(id);
    if (id == _provider) await _loadKey();
    if (mounted) setState(() {});
  }

  /// Key status and entry for a text-model corrector.
  List<Widget> _correctorKeyRows(String id, String name) {
    final (stored, tail) = _correctorKeys[id] ?? (false, null);
    return [
      Row(children: [
        Icon(stored ? Icons.check_circle : Icons.key_off, size: 18, color: stored ? Colors.green.shade700 : Colors.orange.shade800),
        const SizedBox(width: 8),
        Expanded(
          child: Text(stored
              ? _t.fmt('keyFound', {'p': name, 's': _keyStoreName, 'k': tail ?? ''})
              : _t.fmt('keyNone', {'p': name})),
        ),
        if (stored) TextButton(onPressed: () => _removeCorrectorKey(id), child: Text(_t['remove'])),
      ]),
      Row(children: [
        Expanded(
          child: TextField(
            controller: _correctorKeyCtls[id],
            obscureText: true,
            decoration: InputDecoration(
              labelText: stored ? _t['newKey'] : _t.fmt('apiKeyFor', {'p': name}),
              helperText: id == 'openai' ? _t['openAiKeyShared'] : null,
              suffixIcon: _clearX(_correctorKeyCtls[id]),
            ),
            onSubmitted: (_) => _saveCorrectorKey(id),
          ),
        ),
        const SizedBox(width: 8),
        FilledButton(onPressed: () => _saveCorrectorKey(id), child: Text(_t['save'])),
      ]),
    ];
  }

  Map<String, dynamic> get _text => (_settings['text'] ??= <String, dynamic>{}) as Map<String, dynamic>;

  Future<void> _loadLtKey() async {
    try {
      final k = await _secure.read(key: 'api_key:languagetool') ?? '';
      _ltStored = k.isNotEmpty;
      _ltTail = k.isEmpty ? null : k.substring(k.length > 4 ? k.length - 4 : 0);
      final i = k.lastIndexOf(':');
      if (i > 0) _ltUserCtl.text = k.substring(0, i);
      if (k.isNotEmpty) _engine.setCredential(provider: 'languagetool', secret: k);
    } catch (_) {}
    if (mounted) setState(() {});
  }

  Future<void> _saveLtKey() async {
    final user = _ltUserCtl.text.trim();
    final key = _ltKeyCtl.text.trim();
    if (user.isEmpty || key.isEmpty) {
      _snack(_t['ltBothNeeded']);
      return;
    }
    final k = '$user:$key';
    try {
      _engine.setCredential(provider: 'languagetool', secret: k);
      await _secure.write(key: 'api_key:languagetool', value: k);
      _ltKeyCtl.text = '';
      await _loadLtKey();
    } catch (e) {
      _snack(_t.savingFailed('$e'));
    }
  }

  Future<void> _removeLtKey() async {
    try {
      await _secure.delete(key: 'api_key:languagetool');
      _engine.setCredential(provider: 'languagetool', secret: '');
    } catch (_) {}
    _ltUserCtl.text = '';
    await _loadLtKey();
  }

  Widget _correctionSection() {
    final on = (_settings['text'] as Map<String, dynamic>?)?['live_correction'] as bool? ?? false;
    final corrector = _text['corrector'] as String? ?? 'languagetool';
    final range = _text['correction_range'] as String? ?? 'cursor_to_end';
    final aiModelCtl = TextEditingController(text: _text['ai_model'] as String? ?? '');
    aiModelCtl.selection = TextSelection.collapsed(offset: aiModelCtl.text.length);
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(children: [
              _badge(Icons.auto_fix_high),
              const SizedBox(width: 10),
              Text(_t['correctionTitle'], style: Theme.of(context).textTheme.titleMedium),
            ]),
            // Who corrects: rules (LanguageTool) or a text model, for the
            // live correction and the correction button alike — and right
            // under it the account or key that corrector needs.
            Text(_t['correctorTitle'], style: Theme.of(context).textTheme.titleSmall),
            DropdownButton<String>(
              value: corrector,
              isExpanded: true,
              items: [
                DropdownMenuItem(value: 'ondevice', child: Text(_t['correctorOnDevice'])),
                DropdownMenuItem(value: 'languagetool', child: Text(_t['correctorLanguageTool'])),
                DropdownMenuItem(value: 'openai', child: Text(_t['correctorOpenAi'])),
                DropdownMenuItem(value: 'anthropic', child: Text(_t['correctorAnthropic'])),
              ],
              onChanged: (c) {
                if (c == null) return;
                _text['corrector'] = c;
                _saveSettings();
                _askConsentAtChoice(c);
              },
            ),
            if (corrector == 'ondevice')
              Padding(
                padding: const EdgeInsets.only(top: 4, bottom: 8),
                child: Text(_t['onDeviceBody'], style: Theme.of(context).textTheme.bodySmall),
              ),
            if (corrector == 'languagetool') ...[
              Row(children: [
                Icon(_ltStored ? Icons.check_circle : Icons.key_off,
                    size: 18, color: _ltStored ? Colors.green.shade700 : Colors.orange.shade800),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(_ltStored ? _t.fmt('ltFound', {'s': _keyStoreName, 'k': _ltTail}) : _t['ltNone']),
                ),
                if (_ltStored) TextButton(onPressed: _removeLtKey, child: Text(_t['remove'])),
              ]),
              TextField(
                controller: _ltUserCtl,
                decoration: InputDecoration(labelText: _t['ltEmail'], suffixIcon: _clearX(_ltUserCtl)),
              ),
              Row(children: [
                Expanded(
                  child: TextField(
                    controller: _ltKeyCtl,
                    obscureText: true,
                    decoration: InputDecoration(
                      labelText: _t['apiKey'],
                      hintText: _t['ltKeyHint'],
                      suffixIcon: _clearX(_ltKeyCtl),
                    ),
                    onSubmitted: (_) => _saveLtKey(),
                  ),
                ),
                const SizedBox(width: 8),
                FilledButton(onPressed: _saveLtKey, child: Text(_t['save'])),
              ]),
            ],
            if (corrector == 'openai') ..._correctorKeyRows('openai', 'OpenAI'),
            if (corrector == 'anthropic') ..._correctorKeyRows('anthropic', 'Anthropic'),
            if (corrector != 'ondevice')
              Padding(
                padding: const EdgeInsets.only(top: 4),
                child: Text(_t['fallbackOnDevice'], style: Theme.of(context).textTheme.bodySmall),
              ),
            if (corrector == 'openai' || corrector == 'anthropic')
              TextField(
                controller: aiModelCtl,
                decoration: InputDecoration(
                  labelText: _t['aiModel'],
                  helperText: _t['aiModelHelper'],
                  suffixIcon: _clearX(aiModelCtl, onChanged: (_) {
                    _text['ai_model'] = '';
                    _saveSettings();
                  }),
                ),
                onSubmitted: (v) {
                  _text['ai_model'] = v.trim();
                  _saveSettings();
                },
                onTapOutside: (_) {
                  if ((_text['ai_model'] as String? ?? '') != aiModelCtl.text.trim()) {
                    _text['ai_model'] = aiModelCtl.text.trim();
                    _saveSettings();
                  }
                },
              ),
            const SizedBox(height: 12),
            // What the correction button next to the microphone corrects.
            Text(_t['rangeTitle'], style: Theme.of(context).textTheme.titleSmall),
            const SizedBox(height: 6),
            SegmentedButton<String>(
              showSelectedIcon: false,
              segments: [
                ButtonSegment(value: 'click_to_click', label: Text(_t['rangeClickToClick'])),
                ButtonSegment(value: 'cursor_to_end', label: Text(_t['rangeCursorToEnd'])),
                ButtonSegment(value: 'single_word', label: Text(_t['rangeWord'])),
                ButtonSegment(value: 'whole_text', label: Text(_t['rangeWholeText'])),
                ButtonSegment(value: 'word_suggestions', label: Text(_t['rangeSuggest'])),
              ],
              selected: {range},
              onSelectionChanged: (sel) {
                _text['correction_range'] = sel.first;
                KeyboardBridge.setCorrectionRange(sel.first);
                _saveSettings();
              },
            ),
            const SizedBox(height: 4),
            Text(_t[range == 'click_to_click' ? 'rangeClickNote' : 'rangeNote'], style: Theme.of(context).textTheme.bodySmall),
            const SizedBox(height: 4),
            Text(_t['rangeButtonsNote'], style: Theme.of(context).textTheme.bodySmall),
            const Divider(height: 24),
            SwitchListTile(
              contentPadding: EdgeInsets.zero,
              title: Text(_t['correctionSwitch']),
              subtitle: InkWell(
                onTap: () => launchUrl(Uri.parse('https://languagetool.org')),
                child: Text(_t['correctionBody']),
              ),
              value: on,
              onChanged: (b) {
                (_settings['text'] ??= <String, dynamic>{})['live_correction'] = b;
                _saveSettings();
              },
            ),
            SwitchListTile(
              contentPadding: EdgeInsets.zero,
              title: Text(_t['rewriteSwitch']),
              subtitle: Text(_t['rewriteBody']),
              value: (_settings['text'] as Map<String, dynamic>?)?['correction_rewrites'] as bool? ?? false,
              onChanged: on
                  ? (b) {
                      (_settings['text'] ??= <String, dynamic>{})['correction_rewrites'] = b;
                      _saveSettings();
                      setState(() {});
                    }
                  : null,
            ),
            if (_suggestion.isNotEmpty) Padding(padding: const EdgeInsets.only(top: 4), child: Text(_t.fmt('suggested', {'s': _suggestion}))),
          ],
        ),
      ),
    );
  }

  /// The fine-tuning folds (and the test entries of the microphone list)
  /// are open.
  bool _advanced = false;

  /// Transcription language and the words the recogniser should expect.
  Widget _languageSection() {
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(_t['stepLanguage'], style: Theme.of(context).textTheme.titleMedium),
            DropdownButton<String>(
              value: _settings['providers']['language'] as String,
              isExpanded: true,
              items: kLanguages.entries.map((e) => DropdownMenuItem(value: e.key, child: Text(e.value))).toList(),
              onChanged: (l) {
                _settings['providers']['language'] = l;
                _saveSettings();
              },
            ),
            // German writing only; other languages have no such form.
            if (const {'deu', 'gsw'}.contains(_settings['providers']['language'])) _genderColonSwitch(),
            // The languages that have spoken commands.
            if (const {'deu', 'gsw', 'eng', 'fra', 'ita'}.contains(_settings['providers']['language'])) _quoteSwitch(),
          ],
        ),
      ),
    );
  }

  /// German: the gender colon for every feminine plural the word list
  /// knows. Plurals only; shown only while the language is German.
  Widget _genderColonSwitch() {
    return _textSwitch('genderColonAuto', 'genderColonAutoBody', 'gender_colon_auto');
  }

  /// The spoken words for the quotation marks, in the dictation
  /// language: on, they set the marks; off, they are written as words.
  Widget _quoteSwitch() {
    // The words as they are said in the dictation language.
    final (open, close) = switch (_settings['providers']['language']) {
      'eng' => ('Quote', 'End quote'),
      'fra' => ('Ouvrez les guillemets', 'Fermez les guillemets'),
      'ita' => ('Apri virgolette', 'Chiudi virgolette'),
      _ => ('Zitat', 'Zitat Ende'),
    };
    return SwitchListTile(
      contentPadding: EdgeInsets.zero,
      title: Text(_t.fmt('quoteSwitch', {'a': open, 'b': close})),
      subtitle: Text(_t['quoteSwitchBody']),
      value: _text['quote_commands'] as bool? ?? true,
      onChanged: (b) {
        _text['quote_commands'] = b;
        _saveSettings();
      },
    );
  }

  Widget _textSwitch(String title, String body, String key) {
    return SwitchListTile(
      contentPadding: EdgeInsets.zero,
      title: Text(_t[title]),
      subtitle: Text(_t[body]),
      value: _text[key] as bool? ?? true,
      onChanged: (b) {
        _text[key] = b;
        _saveSettings();
      },
    );
  }

  /// Voice and rhythm: the clear-speech or impaired preset, batch upload,
  /// and how the recording is cut (chunks and pause, or readings of the
  /// thought so far with agreed words only).
  Widget _impairedSection() {
    final sound = _settings['sound'] as Map<String, dynamic>;
    final vad = sound['vad'] as Map<String, dynamic>;
    final impaired = sound['impaired_voice'] != false;
    final opts = _providerOpts;
    final batch = (opts['transfer'] ?? 'Batch') == 'Batch';
    final plain = _profiles.activeIsDefault;
    final ownsTiming = soundOwnsTiming(sound);
    final note = soundNote(_t, isDefault: false);
    final batchSwitch = SwitchListTile(
      contentPadding: EdgeInsets.zero,
      title: Text(_t['batchUpload']),
      subtitle: Text(_t['batchBody']),
      value: batch,
      onChanged: (b) {
        final o = Map<String, dynamic>.from(opts);
        o['transfer'] = b ? 'Batch' : 'Streaming';
        (_settings['providers']['options'] as Map<String, dynamic>)[_provider] = o;
        _saveSettings();
      },
    );
    final pauseStepper = _stepper(
      label: _t[impaired && !plain ? 'pauseThought' : 'pause'],
      value: vad['silence_duration_ms'] as num,
      min: 300,
      max: 6000,
      step: 100,
      unit: 'ms',
      onChanged: (v) => vad['silence_duration_ms'] = v.round(),
    );
    // The Default profile: the plain setup, nothing to tune but the
    // transfer and the pause (both were settings before any tuning).
    if (plain) {
      return Card(
        child: Padding(
          padding: const EdgeInsets.all(12),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(_t['stepImpaired'], style: Theme.of(context).textTheme.titleMedium),
              const SizedBox(height: 4),
              Text(_t['defaultPlainNote'], style: Theme.of(context).textTheme.bodySmall),
              const SizedBox(height: 4),
              batchSwitch,
              pauseStepper,
              const SizedBox(height: 4),
              Text(soundNote(_t, isDefault: true) ?? '${_t['agc']}: ${_t['on']}', style: Theme.of(context).textTheme.bodySmall),
            ],
          ),
        ),
      );
    }
    // Personal profiles: a preset as the starting point, then every
    // rhythm trick on its own switch.
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(_t['stepImpaired'], style: Theme.of(context).textTheme.titleMedium),
            const SizedBox(height: 8),
            ...typingControls(context, t: _t, sound: sound, save: _saveSettings),
            // The kind of speech is chosen with the typing chips where the
            // program has them.
            if (!soundHasTyping) ...[
            SegmentedButton<bool>(
              segments: [
                ButtonSegment(value: false, label: Text(_t['clearSpeech']), icon: const Icon(Icons.record_voice_over_outlined)),
                ButtonSegment(value: true, label: Text(_t['impairedSpeech']), icon: const Icon(Icons.accessibility_new)),
              ],
              selected: {impaired},
              onSelectionChanged: (sel) {
                setState(() => Profiles.applyVoicePreset(_settings, sel.first));
                _saveSettings();
              },
            ),
            const SizedBox(height: 8),
            Text(_t[impaired ? 'impairedOn' : 'impairedOff'], style: Theme.of(context).textTheme.bodySmall),
            const SizedBox(height: 4),
            Text(_t['presetNote'], style: Theme.of(context).textTheme.bodySmall),
            ],
            pauseStepper,
            ...piecesControls(context, t: _t, sound: sound, save: _saveSettings, stepper: _stepper),
            // Transfer, piece length and the speech tricks: not used, and
            // not shown, while the program's own typing is on.
            if (!ownsTiming) ...[
            batchSwitch,
            _stepper(
              label: _t['chunkLength'],
              value: (vad['chunk_interval_ms'] as num) / 1000,
              min: 1,
              max: 60,
              step: 1,
              unit: 's',
              onChanged: (v) => vad['chunk_interval_ms'] = (v * 1000).round(),
            ),
            Text(_t['chunkNote'], style: Theme.of(context).textTheme.bodySmall),
            // Made for impaired speech and used only with it (the engine
            // leaves them out for clear speech): not shown there.
            if (impaired)
            ExpansionTile(
              tilePadding: EdgeInsets.zero,
              title: Text(_t['tricksTitle']),
              subtitle: Text(_t['tricksBody']),
              initiallyExpanded: _advanced || impaired,
              onExpansionChanged: (open) => setState(() => _advanced = open),
              children: [
                SwitchListTile(
                  contentPadding: EdgeInsets.zero,
                  title: Text(_t['agreedOnly']),
                  subtitle: Text(_t['agreedOnlyBody']),
                  value: vad['agreement'] == true,
                  onChanged: (b) {
                    vad['agreement'] = b;
                    _saveSettings();
                  },
                ),
                if (vad['agreement'] == true) ...[
                  _stepper(
                    label: _t['agreementStep'],
                    value: (vad['agreement_step_ms'] as num? ?? 1000),
                    min: 500,
                    max: 3000,
                    step: 250,
                    unit: 'ms',
                    onChanged: (v) => vad['agreement_step_ms'] = v.round(),
                  ),
                  _stepper(
                    label: _t['agreementWindows'],
                    value: (vad['agreement_windows'] as num? ?? 4),
                    min: 2,
                    max: 6,
                    step: 1,
                    unit: '',
                    onChanged: (v) => vad['agreement_windows'] = v.round(),
                  ),
                  _stepper(
                    label: _t['agreementSpan'],
                    value: (vad['agreement_span_ms'] as num? ?? 8000) / 1000,
                    min: 4,
                    max: 20,
                    step: 1,
                    unit: 's',
                    onChanged: (v) => vad['agreement_span_ms'] = (v * 1000).round(),
                  ),
                ],
                SwitchListTile(
                  contentPadding: EdgeInsets.zero,
                  title: Text(_t['recheck']),
                  value: vad['refine'] == true,
                  onChanged: (b) {
                    vad['refine'] = b;
                    _saveSettings();
                  },
                ),
                SwitchListTile(
                  contentPadding: EdgeInsets.zero,
                  title: Text(_t['quickText']),
                  value: vad['type_quick_text'] == true,
                  onChanged: vad['refine'] == true
                      ? (b) {
                          vad['type_quick_text'] = b;
                          _saveSettings();
                        }
                      : null,
                ),
              ],
            ),
            ],
            const Divider(height: 24),
            Text(_t['stepSound'], style: Theme.of(context).textTheme.titleSmall),
            if (note != null) Text(note, style: Theme.of(context).textTheme.bodySmall),
            SwitchListTile(
              contentPadding: EdgeInsets.zero,
              title: Text(_t['agc']),
              subtitle: Text(_t['agcBody']),
              value: sound['agc'] as bool? ?? true,
              onChanged: (b) {
                sound['agc'] = b;
                _saveSettings();
              },
            ),
            _stepper(
              label: _t['preamp'],
              value: sound['preamp_gain_db'] as num,
              min: 0,
              max: 24,
              step: 1,
              unit: 'dB',
              onChanged: (v) => sound['preamp_gain_db'] = v.toDouble(),
            ),
            ...soundControls(context, t: _t, sound: sound, save: _saveSettings, stepper: _stepper),
          ],
        ),
      ),
    );
  }

  /// Speaking on a ventilator: breathing pauses, also inside a word, end
  /// nothing; they are shortened for the speech service and word parts
  /// that still come back apart are joined.
  Widget _ventilatorSection() {
    final sound = _settings['sound'] as Map<String, dynamic>;
    final vent = (sound['ventilator'] ??= <String, dynamic>{}) as Map<String, dynamic>;
    final on = vent['enabled'] == true;
    final breath = (vent['breath_pause_ms'] as num?) ?? 3000;
    // The engine's rule: the set pause, but never less than a breath and a margin.
    final setPause = ((sound['vad'] as Map<String, dynamic>?)?['silence_duration_ms'] as num?) ?? 0;
    final thoughtEnd = setPause > breath + 1500 ? setPause : breath + 1500;
    Widget onOff(String title, String body, String key) => SwitchListTile(
          contentPadding: EdgeInsets.zero,
          title: Text(_t[title]),
          subtitle: Text(_t[body]),
          value: vent[key] != false,
          onChanged: (b) {
            vent[key] = b;
            _saveSettings();
          },
        );
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(_t['ventTitle'], style: Theme.of(context).textTheme.titleMedium),
            const SizedBox(height: 4),
            Text(_t['ventBody'], style: Theme.of(context).textTheme.bodySmall),
            SwitchListTile(
              contentPadding: EdgeInsets.zero,
              title: Text(_t['ventSwitch']),
              subtitle: Text(_t['ventSwitchBody']),
              value: on,
              onChanged: (b) {
                vent['enabled'] = b;
                vent['breath_pause_ms'] ??= 3000;
                vent['shorten_pauses'] ??= true;
                vent['join_words'] ??= true;
                _saveSettings();
              },
            ),
            if (on) ...[
              _stepper(
                label: _t['ventPause'],
                value: breath,
                min: 1000,
                max: 8000,
                step: 250,
                unit: 'ms',
                onChanged: (v) => vent['breath_pause_ms'] = v.round(),
              ),
              Text(
                _t.fmt('ventPauseBody', {'s': (thoughtEnd / 1000).toStringAsFixed(1)}),
                style: Theme.of(context).textTheme.bodySmall,
              ),
              onOff('ventShorten', 'ventShortenBody', 'shorten_pauses'),
              onOff('ventJoin', 'ventJoinBody', 'join_words'),
            ],
            ...ventilatorControls(context, t: _t, sound: sound, save: _saveSettings),
          ],
        ),
      ),
    );
  }

  /// Start and stop by voice.
  Widget _commandsSection() => _voiceSection();

  /// Milliseconds as m:ss.
  static String _clock(int ms) {
    final s = ms ~/ 1000;
    return '${s ~/ 60}:${(s % 60).toString().padLeft(2, '0')}';
  }

  /// The setup as plain text (English, for the makers): app and build, the
  /// system it runs on, the profile, and then its settings and the general
  /// settings in full, so the setup can be reproduced exactly. API keys
  /// (kept in the system's key store, never in the settings), dictated
  /// text, the other profiles and the computer's name are left out.
  String _settingsReport() {
    final a = about();
    final text = (_settings['text'] as Map<String, dynamic>?) ?? const {};
    return [
      '$appName ${a.coreVersion} (${a.buildNumber}), built ${a.buildDate}, ${a.gitSha}',
      'Built for: ${a.targetOs} / ${a.targetArch}',
      'System: ${Platform.operatingSystem} ${Platform.operatingSystemVersion}',
      'Device: ${_mobile ? 'phone or tablet' : 'computer'}, ${Platform.numberOfProcessors} processors, locale ${Platform.localeName}',
      'App language: ${_appLanguage.isEmpty ? 'eng' : _appLanguage}',
      '',
      'Profile: ${_profiles.active['title'] ?? ''}${_profiles.activeIsDefault ? ' (default)' : ''}',
      _activeSummary(),
      'Live correction: ${text['corrector'] ?? '-'}, range ${text['correction_range'] ?? '-'}',
      'Start and stop command: ${_voiceModel == null ? 'not recorded' : (_voiceOn ? 'on' : 'recorded, off')}',
      'Trained words: ${(_training()['words'] as List).length}',
      if (_shrinkSupported) 'Floating buttons: size $_buttonSize %, growth $_buttonGrowth %, grow under the mouse ${_shrinkButtons ? 'on' : 'off'}',
      '',
      // Everything needed to set the app up the same way again: the
      // active profile's settings in full (the other profiles are left
      // out) and the general settings. Neither holds a key.
      'Settings of this profile (settings.json):',
      const JsonEncoder.withIndent('  ').convert({
        for (final e in _settings.entries)
          if (e.key != 'profiles') e.key: e.value,
      }),
      '',
      'General settings (ui.json):',
      const JsonEncoder.withIndent('  ').convert(_ui),
    ].join('\n');
  }

  /// One line with the settings the next session runs with.
  String _activeSummary() {
    final opts = (_settings['providers']['options'] as Map<String, dynamic>)[_provider] as Map<String, dynamic>? ?? {};
    final sound = _settings['sound'] as Map<String, dynamic>;
    final vad = sound['vad'] as Map<String, dynamic>;
    final mic = (_settings['microphone'] as Map<String, dynamic>)['device_label'] as String? ?? _t['defaultMic'];
    final chunk = ((vad['chunk_interval_ms'] as num) / 1000).toStringAsFixed(0);
    final pause = ((vad['silence_duration_ms'] as num) / 1000).toStringAsFixed(1);
    final vocab = (_training()['words'] as List).length;
    // As the engine reads them: agreed words and the re-check only with
    // impaired speech.
    final impaired = sound['impaired_voice'] != false;
    return [
      _t[_profiles.activeIsDefault ? 'summaryDefault' : (sound['impaired_voice'] != false ? 'summaryImpaired' : 'summaryNormal')],
      // No saved options yet means the engine's default: batch.
      '$_provider · ${_t[(opts['transfer'] ?? 'Batch') == 'Batch' ? 'batch' : 'stream']} · ${kLanguages[_settings['providers']['language']] ?? _settings['providers']['language']} · ${_t['vocabulary']}: $vocab',
      impaired && vad['agreement'] == true
          ? _t.fmt('summaryAgreed', {'s': ((vad['agreement_step_ms'] as num? ?? 1000) / 1000).toStringAsFixed(1), 'p': pause})
          : _t.fmt('summaryChunks', {'c': chunk, 'p': pause, 'r': _t[impaired && vad['refine'] == true ? 'on' : 'off']}),
      [
        ?soundSummary(_t, sound),
        _t.fmt('summarySound', {'g': _t[sound['agc'] == false ? 'fixed' : 'auto'], 'm': mic}),
      ].join(' · '),
    ].join('\n');
  }

  /// Which preset the two VAD values match, '' when neither.
  void _saveReplayPath() {
    final path = _replayCtl.text.trim();
    if (path.isEmpty) {
      _snack(_t['enterWavPath']);
      return;
    }
    final mic = _settings['microphone'] as Map<String, dynamic>;
    mic['device_id'] = _replayPrefix + path;
    mic['device_label'] = path.split(Platform.pathSeparator).last;
    _saveSettings();
  }

  Widget _micSection() {
    final mic = _settings['microphone'] as Map<String, dynamic>;
    final current = mic['device_id'] as String?;
    final ids = _mics.map((m) => m.id).toList();
    final replaying = current != null && current.startsWith(_replayPrefix);
    if (replaying && _replayCtl.text.isEmpty) _replayCtl.text = current.substring(_replayPrefix.length);
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(_t['micTitle'], style: Theme.of(context).textTheme.titleMedium),
            DropdownButton<String?>(
              value: replaying
                  ? _replayPrefix
                  : ids.contains(current)
                      ? current
                      : null,
              isExpanded: true,
              hint: Text(_t['systemDefault']),
              items: [
                DropdownMenuItem<String?>(value: null, child: Text(_t['systemDefault'])),
                ..._mics.map((m) => DropdownMenuItem<String?>(value: m.id, child: Text(m.isDefault ? '${m.name} ${_t['defaultSuffix']}' : m.name))),
                if (_advanced || replaying) DropdownMenuItem<String?>(value: _replayPrefix, child: Text(_t['replayEntry'])),
              ],
              onChanged: (id) {
                if (id == _replayPrefix) {
                  // The path field below completes the device id.
                  mic['device_id'] = _replayPrefix + _replayCtl.text.trim();
                  mic['device_label'] = _t['recording'];
                } else {
                  mic['device_id'] = id;
                  mic['device_label'] = _mics.where((m) => m.id == id).map((m) => m.name).firstOrNull;
                }
                _saveSettings();
              },
            ),
            if (replaying) ...[
              TextField(
                controller: _replayCtl,
                decoration: InputDecoration(
                  labelText: _t['wavLabel'],
                  helperText: _t['wavHelper'],
                  suffixIcon: _clearX(_replayCtl),
                ),
                onSubmitted: (_) => _saveReplayPath(),
              ),
              Align(
                alignment: Alignment.centerRight,
                child: FilledButton(onPressed: _saveReplayPath, child: Text(_t['useFile'])),
              ),
            ],
            // How the system prepares the microphone's signal, where the
            // system lets a program choose.
            if (Platform.isWindows && !replaying) ...[
              const SizedBox(height: 8),
              Text(_t['micSignalTitle'], style: Theme.of(context).textTheme.bodySmall),
              DropdownButton<String>(
                value: const {'speech', 'device', 'raw'}.contains(mic['windows_signal']) ? mic['windows_signal'] as String : 'speech',
                isExpanded: true,
                items: [
                  DropdownMenuItem(value: 'speech', child: Text(_t['micSignalSpeech'])),
                  DropdownMenuItem(value: 'device', child: Text(_t['micSignalDevice'])),
                  DropdownMenuItem(value: 'raw', child: Text(_t['micSignalRaw'])),
                ],
                onChanged: (mode) {
                  if (mode == null) return;
                  mic['windows_signal'] = mode;
                  _saveSettings();
                },
              ),
              Text(_t['micSignalHint'], style: Theme.of(context).textTheme.bodySmall),
            ],
          ],
        ),
      ),
    );
  }

  Widget _fallbackCard() {
    return Card(
      color: Theme.of(context).colorScheme.primaryContainer,
      child: Padding(
        padding: const EdgeInsets.all(12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(_t.fmt('fallbackTitle', {'r': _fallbackReason})),
            const SizedBox(height: 8),
            SelectableText(_fallbackText),
            const SizedBox(height: 8),
            Row(children: [
              FilledButton(
                onPressed: () {
                  try {
                    _engine.transferToTarget();
                  } catch (e) {
                    _snack('$e');
                  }
                },
                child: Text(_t['insertFocused']),
              ),
              const SizedBox(width: 8),
              OutlinedButton(
                onPressed: () {
                  Clipboard.setData(ClipboardData(text: _fallbackText));
                  _engine.clearSessionText();
                  setState(() {
                    _fallbackReason = null;
                    _fallbackText = '';
                  });
                },
                child: Text(_t['copy']),
              ),
            ]),
          ],
        ),
      ),
    );
  }

  /// The providers' own spelling for the ids the core names them by.
  static const _providerNames = {
    'deepgram': 'Deepgram',
    'voiceitt': 'Voiceitt',
    'openai': 'OpenAI',
    'elevenlabs': 'ElevenLabs',
    'azure': 'Microsoft Azure',
    'anthropic': 'Anthropic',
    'languagetool': 'LanguageTool',
  };

  static const _contactAddress = 'bettina@ideenkaffee.ch';

  static String _providerName(String id) =>
      addedProviderNames[id] ?? _providerNames[id] ?? (id.isEmpty ? id : id[0].toUpperCase() + id.substring(1));

  void _showAbout(BuildContext context) {
    final a = about();
    final text = Theme.of(context).textTheme.bodyLarge;
    final head = Theme.of(context).textTheme.titleMedium;
    // Every service the app can send speech or text to: the speech
    // recognizers of this build, and the services of the live correction.
    final speech = [for (final id in a.providers) _providerName(id)];
    const correction = ['LanguageTool', 'OpenAI', 'Anthropic'];
    List<Widget> bullets(List<String> names) => [
          for (final n in names)
            Padding(
              padding: const EdgeInsets.only(left: 8, top: 4),
              child: Text('•  $n', style: text),
            ),
        ];
    // The firm's logo in the maker's section: as large and as far in from
    // the right edge as it was; smaller on a narrow screen, so that name
    // and firm beside it keep their lines.
    final narrow = MediaQuery.sizeOf(context).width < 500;
    final logoHeight = narrow ? 64.0 : 118.0;
    final logoWidth = logoHeight * 1600 / 1295; // the picture's proportions
    final logoInset = narrow ? 0.0 : 28.0;
    // The height of the two lines the logo is centred on.
    const makerLines = 48.0;
    showDialog<void>(
      context: context,
      builder: (ctx) => AlertDialog(
        // White like the icon's own tile, so the icon needs no frame.
        backgroundColor: Colors.white,
        surfaceTintColor: Colors.transparent,
        title: Text(_t['about']),
        content: SizedBox(
          width: 560,
          child: SingleChildScrollView(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                // The app itself: its name, its version and its icon.
                Row(
                  crossAxisAlignment: CrossAxisAlignment.center,
                  children: [
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          // The name in the pink of the app's icon, bold.
                          Text('$appName App', style: Theme.of(context).textTheme.titleLarge?.copyWith(color: iconPink, fontWeight: FontWeight.bold)),
                          const SizedBox(height: 8),
                          Text(_t.fmt('aboutVersion', {'v': a.coreVersion, 'b': a.buildNumber, 'd': a.buildDate}), style: text),
                        ],
                      ),
                    ),
                    const SizedBox(width: 16),
                    // A little in from the dialog's right edge.
                    Padding(
                      padding: const EdgeInsets.only(right: 28),
                      child: Image.asset('assets/icon/logo_white_bg.png', height: 96, fit: BoxFit.contain, semanticLabel: appName),
                    ),
                  ],
                ),
                const SizedBox(height: 8),
                const Divider(),
                const SizedBox(height: 8),
                Text(_t['contact'], style: head),
                const SizedBox(height: 4),
                InkWell(
                  onTap: () => launchUrl(Uri(scheme: 'mailto', path: _contactAddress)),
                  child: Text(
                    _contactAddress,
                    style: text?.copyWith(
                      color: Theme.of(context).colorScheme.primary,
                      decoration: TextDecoration.underline,
                      decorationColor: Theme.of(context).colorScheme.primary,
                    ),
                  ),
                ),
                const SizedBox(height: 20),
                Text('${_t['providers']} – ${_t['providersSpeech']}', style: head),
                ...bullets(speech),
                const SizedBox(height: 16),
                Text('${_t['providers']} – ${_t['providersCorrection']}', style: head),
                ...bullets(correction),
                const SizedBox(height: 8),
                // Who made it, at the very end and set apart by a second
                // line: the firm is the maker, not the product.
                const Divider(),
                const SizedBox(height: 16),
                Text(_t['aboutMaker'], style: head),
                const SizedBox(height: 4),
                // Name and firm, and the firm's logo at the right: its
                // middle is level with the middle of these two lines. The
                // logo is taller than the lines; it reaches above and
                // below them without moving the heading away from the
                // name.
                Row(
                  crossAxisAlignment: CrossAxisAlignment.center,
                  children: [
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text('Stephan Korner', style: text),
                          Text('Ideen Kaffee Korner', style: text),
                        ],
                      ),
                    ),
                    const SizedBox(width: 16),
                    Padding(
                      padding: EdgeInsets.only(right: logoInset),
                      child: SizedBox(
                        width: logoWidth,
                        height: makerLines,
                        child: OverflowBox(
                          minHeight: logoHeight,
                          maxHeight: logoHeight,
                          child: Image.asset('assets/icon/ikk_logo.png', width: logoWidth, height: logoHeight, fit: BoxFit.contain, semanticLabel: 'Ideen Kaffee'),
                        ),
                      ),
                    ),
                  ],
                ),
                // Room for the part of the logo that reaches below the lines.
                SizedBox(height: (logoHeight - makerLines) / 2 + 8),
              ],
            ),
          ),
        ),
        actions: [
          TextButton(
            onPressed: () {
              Navigator.pop(ctx);
              Navigator.push(
                context,
                MaterialPageRoute<void>(
                  builder: (_) => PrivacyPolicyScreen(
                    german: _appLanguage == 'deu' || _appLanguage == 'gsw',
                    appName: appName,
                    contact: _contactAddress,
                  ),
                ),
              );
            },
            child: Text(_t['privacyPolicy']),
          ),
          // Needed: the licences of the built-in components ask for their
          // notices to stay within the user's reach.
          TextButton(
            onPressed: () {
              Navigator.pop(ctx);
              Navigator.push(context, MaterialPageRoute<void>(builder: (_) => const LicensesScreen()));
            },
            child: Text(_t['licenses']),
          ),
          TextButton(onPressed: () => Navigator.pop(ctx), child: Text(_t['close'])),
        ],
      ),
    );
  }
}

/// The licence of the app and the notices of its components, one page.
class LicensesScreen extends StatelessWidget {
  const LicensesScreen({super.key});

  @override
  Widget build(BuildContext context) {
    final t = UiStrings.current;
    return Scaffold(
      appBar: AppBar(title: Text(t['licenses'])),
      body: SingleChildScrollView(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            // The licence by its name first, then the short notice, the
            // full licence text below it.
            SelectableText(licenceName, style: Theme.of(context).textTheme.titleMedium),
            const SizedBox(height: 4),
            SelectableText(licenceSource),
            const SizedBox(height: 12),
            SelectableText(noticeText()),
            const Divider(height: 32),
            SelectableText(licenseText()),
          ],
        ),
      ),
    );
  }
}

enum _StepKind { info, listening, ok, retry }

/// One message of the guided recording.
/// One note: when it came (last), what it says, how often in a row.
class _Note {
  _Note(this.at, this.text);
  DateTime at;
  final String text;
  int times = 1;

  String get clock => [at.hour, at.minute, at.second].map((v) => v.toString().padLeft(2, '0')).join(':');
}

class _VoiceStep {
  const _VoiceStep(this.text, this.kind);
  final String text;
  final _StepKind kind;

  IconData get icon => switch (kind) {
        _StepKind.listening => Icons.mic,
        _StepKind.ok => Icons.check_circle,
        _StepKind.retry => Icons.replay,
        _StepKind.info => Icons.info_outline,
      };

  Color color(ColorScheme c) => switch (kind) {
        _StepKind.listening => c.primary,
        _StepKind.ok => Colors.green.shade700,
        _StepKind.retry => Colors.orange.shade800,
        _StepKind.info => c.onSurfaceVariant,
      };
}

/// Text of a page that can be marked and copied. A click or tap anywhere
/// on the page takes the marking away again (a new one starts by dragging
/// or, on a phone, by a long press).
class _CopyArea extends StatefulWidget {
  const _CopyArea({required this.child});
  final Widget child;
  @override
  State<_CopyArea> createState() => _CopyAreaState();
}

class _CopyAreaState extends State<_CopyArea> {
  final _area = GlobalKey<SelectionAreaState>();
  @override
  Widget build(BuildContext context) => Listener(
        behavior: HitTestBehavior.translucent,
        onPointerDown: (e) {
          // The secondary button opens the menu with "Copy": the marking stays.
          if (e.buttons == kPrimaryButton) _area.currentState?.selectableRegion.clearSelection();
        },
        child: SelectionArea(key: _area, child: widget.child),
      );
}
