//! Persistent settings. Deliberately small (decision 2026-10-23): three
//! areas only — provider selection, sound, microphone. Everything else
//! (commands, wake word, profiles, TTS, …) is out of scope for v1. Credentials are NOT settings; they live in the platform
//! keychain, handled by the shell.

pub mod store;

use std::collections::BTreeMap;
use std::path::{Path, PathBuf};

use serde::{Deserialize, Serialize};

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct Settings {
    pub schema_version: u32,
    pub providers: ProviderSettings,
    pub sound: SoundSettings,
    pub microphone: MicrophoneSettings,
    #[serde(default)]
    pub text: TextSettings,
    /// The app itself (language of its own words).
    #[serde(default)]
    pub app: AppSettings,
    /// Named voice profiles (see [`ProfileSettings`]). The top-level
    /// `providers`, `sound` and `text` sections are always the active
    /// profile's live copy, so the engine and the CLI read them unchanged.
    #[serde(default)]
    pub profiles: ProfileSettings,
}

/// User profiles: each one bundles everything that depends on the voice and
/// the service (provider, language, correction, impaired-voice means,
/// trained words). `microphone` and `app` stay general. The shell
/// copies the active profile into the top-level sections when it is
/// chosen and the top-level sections back into it when they change; the
/// engine never looks at this section.
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct ProfileSettings {
    /// Id of the active profile; "default" is the built-in one that cannot
    /// be deleted (the clear-speech setup).
    #[serde(default = "default_profile_id")]
    pub active: String,
    #[serde(default)]
    pub list: Vec<Profile>,
}

fn default_profile_id() -> String {
    "default".into()
}

impl Default for ProfileSettings {
    fn default() -> Self {
        Self {
            active: default_profile_id(),
            list: Vec::new(),
        }
    }
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct Profile {
    pub id: String,
    pub title: String,
    #[serde(default)]
    pub subtitle: String,
    /// Icon name of the shell's icon set (e.g. "person", "mic").
    #[serde(default)]
    pub icon: String,
    /// Index into the shell's colour set.
    #[serde(default)]
    pub color: u32,
    pub providers: ProviderSettings,
    pub sound: SoundSettings,
    #[serde(default)]
    pub text: TextSettings,
}

/// Settings of the shell, kept here so that they round-trip through the
/// core's settings file like the rest.
#[derive(Debug, Clone, Default, Serialize, Deserialize)]
pub struct AppSettings {
    /// ISO 639-3 code of the app's own language ("" = English).
    #[serde(default)]
    pub language: String,
    /// The user's own spoken signs, for each dictation language (its
    /// ISO-639-3 code; "" = automatic): a new word for a sign, another
    /// sign for a built-in word, or a built-in word switched off (nothing
    /// written). They come before the built-in ones. General: the same
    /// in every profile.
    #[serde(default, skip_serializing_if = "BTreeMap::is_empty")]
    pub signs: BTreeMap<String, Vec<SpokenSign>>,
}

/// What happens to the text after recognition.
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct TextSettings {
    /// Grammar and spelling checked live by LanguageTool and corrected in
    /// place. Text leaves the device; asked for consent like a provider.
    #[serde(default)]
    pub live_correction: bool,
    /// Live correction rewrites the typed text (deletes and types again).
    /// Off: the corrected text is only shown in the app as a suggestion.
    #[serde(default)]
    pub correction_rewrites: bool,
    /// Who corrects: "languagetool" (grammar and spelling rules) or a text
    /// model, "openai" / "anthropic" (recognition errors from context as
    /// well). Also the corrector of the on-demand correction button.
    #[serde(default = "default_corrector")]
    pub corrector: String,
    /// Model name for a text-model corrector; empty = the vendor default.
    #[serde(default)]
    pub ai_model: String,
    /// What the correction button corrects: "cursor_to_end", "whole_text"
    /// or "click_to_click" (from one click position to the next).
    #[serde(default = "default_correction_range")]
    pub correction_range: String,
    /// German: the gender colon for every feminine plural of a person the
    /// word list knows ("Lehrerinnen" → "Lehrer:innen"), on the device.
    #[serde(default = "default_true")]
    pub gender_colon_auto: bool,
    /// Training mode: words entered once and said a few times.
    #[serde(default)]
    pub training: TrainingSettings,
    /// Word proposals: the personal vocabulary and the matching trained
    /// words go to the speech service as words to expect (where the
    /// service takes any). Off: no word list is sent; the lists are kept.
    #[serde(default = "default_true")]
    pub word_proposals: bool,
    /// "Zitat" / "Zitat Ende" (and the other spoken words for them) set
    /// the quotation marks of the dictation language. Off: the words are
    /// written as words.
    #[serde(default = "default_true")]
    pub quote_commands: bool,
    /// The dictation window by choice: what is dictated is kept in the
    /// app, the person looks at it there and inserts it when it is right.
    /// Nothing is typed before.
    #[serde(default)]
    pub review_before_insert: bool,
    /// What the person changes with the correction tools (a word picked
    /// from the choices, a part said again, a corrected range) goes back
    /// to the speech service, where the service learns from changes.
    #[serde(default)]
    pub report_corrections: bool,
}

/// One spoken sign of the user: what is said (up to three words) and
/// what is written for it; "\n" a new line, "\n\n" a new paragraph,
/// empty: the words are written as words.
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct SpokenSign {
    pub say: String,
    #[serde(default)]
    pub write: String,
}

impl Default for TextSettings {
    fn default() -> Self {
        Self {
            live_correction: false,
            correction_rewrites: false,
            corrector: String::new(),
            ai_model: String::new(),
            correction_range: String::new(),
            gender_colon_auto: false,
            training: TrainingSettings::default(),
            word_proposals: true,
            quote_commands: true,
            review_before_insert: false,
            report_corrections: false,
        }
    }
}

fn default_corrector() -> String {
    "languagetool".into()
}

fn default_correction_range() -> String {
    "cursor_to_end".into()
}

/// The vocabulary of a profile: one list of words. Every word is a word
/// the speech service is told to expect (`TextSettings::word_proposals`);
/// a word that was also said a few times has heard forms, which are
/// swapped for it on the device (`enabled`). Stored with the settings,
/// on the device; only the words themselves go to a provider.
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct TrainingSettings {
    #[serde(default = "default_true")]
    pub enabled: bool,
    #[serde(default)]
    pub words: Vec<LearnedEntry>,
}

impl Default for TrainingSettings {
    fn default() -> Self {
        Self {
            enabled: true,
            words: Vec::new(),
        }
    }
}

/// One trained word: how it is written, what the recogniser returned for
/// it (with how often), and whether its forms are swapped even where the
/// recogniser was sure (only for words whose mishearings are never real
/// words).
#[derive(Debug, Clone, Serialize, Deserialize, Default)]
pub struct LearnedEntry {
    pub word: String,
    #[serde(default)]
    pub heard: Vec<HeardForm>,
    #[serde(default)]
    pub always: bool,
}

#[derive(Debug, Clone, Serialize, Deserialize, Default)]
pub struct HeardForm {
    pub text: String,
    #[serde(default)]
    pub count: u32,
    /// The speech service that returned this form (its provider id).
    /// Every service mishears in its own way, so a form is used only
    /// with the service it came from. Empty: stored before the service
    /// was kept; such a form is used with every service.
    #[serde(default, skip_serializing_if = "String::is_empty")]
    pub provider: String,
}

impl TrainingSettings {
    /// Every word of the list, as proposals for the speech service
    /// (whether or not the swapping is switched on).
    pub fn vocabulary(&self) -> Vec<String> {
        self.words
            .iter()
            .map(|e| e.word.trim().to_string())
            .filter(|w| !w.is_empty())
            .collect()
    }

    /// A word without heard forms, unless the list has it already.
    pub fn add_word(&mut self, word: &str) {
        self.learn(word, "", "");
    }

    /// The entries as a session with the service `provider` uses them
    /// (empty when switched off): every word, each with the forms that
    /// service returned and the forms of unknown origin.
    pub fn learned_words(&self, provider: &str) -> Vec<ikk_text::LearnedWord> {
        if !self.enabled {
            return Vec::new();
        }
        self.words
            .iter()
            .filter(|e| !e.word.trim().is_empty())
            .map(|e| ikk_text::LearnedWord {
                word: e.word.trim().to_string(),
                heard: e
                    .heard
                    .iter()
                    .filter(|h| h.provider.is_empty() || h.provider == provider)
                    .map(|h| h.text.trim().to_string())
                    .filter(|h| !h.is_empty())
                    .collect(),
                always: e.always,
            })
            .collect()
    }

    /// Record what the service `provider` returned for `word`. A result
    /// equal to the word (ignoring case and punctuation) is a hit and not
    /// a form.
    pub fn learn(&mut self, word: &str, heard: &str, provider: &str) {
        let word = word.trim();
        let heard = heard.trim();
        if word.is_empty() {
            return;
        }
        let entry = match self
            .words
            .iter_mut()
            .find(|e| ikk_text::learned::norm(&e.word) == ikk_text::learned::norm(word))
        {
            Some(e) => e,
            None => {
                self.words.push(LearnedEntry {
                    word: word.to_string(),
                    ..Default::default()
                });
                self.words.last_mut().expect("just pushed")
            }
        };
        if heard.is_empty() || ikk_text::learned::norm(heard) == ikk_text::learned::norm(word) {
            return;
        }
        let heard_norm = ikk_text::learned::norm(heard);
        match entry
            .heard
            .iter_mut()
            .find(|h| h.provider == provider && ikk_text::learned::norm(&h.text) == heard_norm)
        {
            Some(h) => h.count += 1,
            None => entry.heard.push(HeardForm {
                text: heard.trim_end_matches(['.', ',', '!', '?', ';', ':']).to_string(),
                count: 1,
                provider: provider.to_string(),
            }),
        }
    }
}

/// The word lists kept with the speech services move into the profile's
/// one vocabulary; a word already there is not added again.
fn fold_keywords(providers: &mut ProviderSettings, text: &mut TextSettings) {
    for options in providers.options.values_mut() {
        for word in std::mem::take(&mut options.keywords) {
            text.training.add_word(&word);
        }
    }
}

// ---------------------------------------------------------------- providers

/// Which STT API is active and the per-provider options.
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct ProviderSettings {
    /// Provider id, e.g. "deepgram". Must be one the build compiled in.
    pub active: String,
    /// ISO-639-3 code, empty = auto-detect.
    pub language: String,
    /// Per-provider options keyed by provider id.
    pub options: BTreeMap<String, ProviderOptions>,
}

/// Transfer mode a provider should use when it supports both.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize, Default)]
pub enum TransferMode {
    /// WebSocket / Socket.IO, live interim text, no wait at stop.
    Streaming,
    /// Chunked upload: chunks cut between words, higher accuracy, the
    /// default — a live stream of unclear speech comes back empty.
    #[default]
    Batch,
}

/// Partial entries (the app writes just `{"transfer": "Batch"}`) take the
/// defaults for the rest.
#[derive(Debug, Clone, Serialize, Deserialize, Default)]
#[serde(default)]
pub struct ProviderOptions {
    /// Model id, e.g. "nova-3", "whisper-1", "scribe_v2".
    pub model: Option<String>,
    pub transfer: TransferMode,
    /// Bias terms (Deepgram keywords / keyterms, OpenAI prompt).
    pub keywords: Vec<String>,
    /// Voiceitt: inverse text normalisation, capitalisation, profanity filter.
    pub inverse_text_normalisation: bool,
    pub capitalisation: bool,
    pub filter_profanities: bool,
}

// -------------------------------------------------------------------- sound

/// iOS audio session mode; ignored on other platforms.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize, Default)]
pub enum IosSessionMode {
    /// "Raw": disables Apple's processing.
    Measurement,
    /// Mild AGC by iOS.
    #[default]
    Default,
    /// Aggressive voice processing.
    VoiceChat,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct SoundSettings {
    /// Master switch. Off: the pipeline as released for clear speech
    /// (v0.0.1(51): 2 s chunks cut at word gaps, 0.9 s pause, live
    /// streams where the provider has them). On: the impaired-voice
    /// setup being developed (agreed words only, batch, 4 s pause). The
    /// app writes the matching
    /// values into the fields below when this is toggled.
    #[serde(default = "default_true")]
    pub impaired_voice: bool,
    /// Software gain before anything else, 0..=24 dB.
    pub preamp_gain_db: f32,
    /// Automatic gain: speech is brought to a steady level before it is
    /// sent, whatever the microphone and distance.
    #[serde(default = "default_true")]
    pub agc: bool,
    pub ios_session_mode: IosSessionMode,
    pub vad: VadSettings,
    /// Speaking on a ventilator (see [`VentilatorSettings`]).
    #[serde(default)]
    pub ventilator: VentilatorSettings,
    /// Every other value of the section, kept as it is and written back
    /// unchanged: values for stages a program adds to the capture chain.
    #[serde(flatten)]
    pub extra: serde_json::Map<String, serde_json::Value>,
}

/// Speaking on a ventilator: the machine sets the rhythm of the breath, so
/// the voice stops for every breath wherever the breath falls — between
/// words and in the middle of one. With `enabled`, such a pause is no
/// end of anything: nothing is cut, closed or typed as final because of
/// it, the recogniser gets the speech with the pauses shortened, and the
/// parts of a word that still came back apart are put together.
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct VentilatorSettings {
    #[serde(default)]
    pub enabled: bool,
    /// The longest pause one breath of the machine makes, ms. Silence up
    /// to this length is part of the sentence; a thought ends only after
    /// a clearly longer one.
    #[serde(default = "default_breath_pause")]
    pub breath_pause_ms: u32,
    /// Shorten the breathing pauses in what the recogniser gets, so that
    /// the two halves of a word stand next to each other again.
    #[serde(default = "default_true")]
    pub shorten_pauses: bool,
    /// Put the parts of a word together when the recogniser wrote them
    /// apart ("Kran ken haus"), checked against the spelling dictionary.
    #[serde(default = "default_true")]
    pub join_words: bool,
}

fn default_breath_pause() -> u32 {
    3000
}

impl Default for VentilatorSettings {
    fn default() -> Self {
        Self {
            enabled: false,
            breath_pause_ms: default_breath_pause(),
            shorten_pauses: true,
            join_words: true,
        }
    }
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct VadSettings {
    /// Below this level the frame counts as silence.
    pub silence_threshold_db: f32,
    /// Silence this long closes a segment (Deepgram: endpointing).
    pub silence_duration_ms: u32,
    /// Silence this long starts a new paragraph / entry.
    pub long_pause_ms: u32,
    /// Batch mode: once a chunk is this long it is cut at the next gap
    /// between words (never inside one); without any gap at three times
    /// this length. Pauses cut as well.
    pub chunk_interval_ms: u32,
    /// Batch mode: when a pause ends a thought that took several chunks,
    /// transcribe it again in one piece and replace the quick chunk texts.
    #[serde(default)]
    pub refine: bool,
    /// With `refine`: type the quick chunk texts too and replace them
    /// later (off: show them only in the app, type each thought once).
    #[serde(default = "default_true")]
    pub type_quick_text: bool,
    /// Agreed words only: the thought so far is transcribed every
    /// `agreement_step_ms`; words that the last `agreement_windows`
    /// results agree on are typed and never changed. Overrides `refine`.
    #[serde(default = "default_true")]
    pub agreement: bool,
    #[serde(default = "default_agreement_step")]
    pub agreement_step_ms: u32,
    #[serde(default = "default_agreement_windows")]
    pub agreement_windows: u32,
    /// How far back each reading reaches, ms. Every second of speech is
    /// uploaded about `agreement_span_ms / agreement_step_ms` times, so
    /// this sets the provider cost; shorter spans give the recogniser
    /// less context for the words still open (8 s read like 12 s on the
    /// reference samples at ~70 % of the upload; 6 s dropped words).
    #[serde(default = "default_agreement_span")]
    pub agreement_span_ms: u32,
}

fn default_agreement_span() -> u32 {
    8_000
}

fn default_agreement_step() -> u32 {
    1000
}
fn default_agreement_windows() -> u32 {
    // Four readings remembered, a word out when three agree. Six with
    // four agreeing was tried live on the loudspeaker→phone path and lost
    // whole sentences (124 wrong of 240) where four lost 44–51.
    4
}

fn default_true() -> bool {
    true
}

// --------------------------------------------------------------- microphone

/// How Windows prepares the microphone signal; ignored on other
/// platforms.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize, Default)]
#[serde(rename_all = "snake_case")]
pub enum WindowsSignalMode {
    /// The processing Windows provides for speech recognition.
    #[default]
    Speech,
    /// What the device's driver does by default (often made for calls).
    Device,
    /// No processing.
    Raw,
}

#[derive(Debug, Clone, Serialize, Deserialize, Default)]
pub struct MicrophoneSettings {
    /// Backend device id; `None` = system default. On Windows this is the
    /// WASAPI endpoint id, on macOS/iOS the CoreAudio uid, on Android the
    /// AAudio device id, on Linux the ALSA/PipeWire name.
    pub device_id: Option<String>,
    /// Human-readable name shown in the picker; refreshed on each listing.
    pub device_label: Option<String>,
    /// Windows: the signal mode the microphone is opened with.
    #[serde(default)]
    pub windows_signal: WindowsSignalMode,
}

// ----------------------------------------------------------------- defaults

impl Default for ProviderSettings {
    fn default() -> Self {
        Self {
            // ElevenLabs: the steadiest reading of unclear speech in the
            // measurements (same words every run); others are one tap away.
            active: "elevenlabs".into(),
            language: "deu".into(),
            options: BTreeMap::new(),
        }
    }
}

impl Default for SoundSettings {
    /// The plain setup (the Default profile): automatic gain and nothing
    /// else.
    fn default() -> Self {
        Self {
            preamp_gain_db: 0.0,
            impaired_voice: false,
            agc: true,
            ios_session_mode: IosSessionMode::Default,
            vad: VadSettings::default(),
            ventilator: VentilatorSettings::default(),
            extra: serde_json::Map::new(),
        }
    }
}

impl Default for VadSettings {
    fn default() -> Self {
        // The plain setup: a 0.9 s pause ends a piece, batch providers get
        // 1.5 s pieces, no re-check, no agreed-words voting. The impaired
        // preset (3 s pieces, 4 s pause, voting) is a personal profile's
        // choice; its step, window and span values stay as defaults here.
        Self {
            silence_threshold_db: -45.0,
            silence_duration_ms: 900,
            long_pause_ms: 2500,
            chunk_interval_ms: 1500,
            refine: false,
            type_quick_text: false,
            agreement: false,
            agreement_step_ms: 1000,
            agreement_windows: 4,
            agreement_span_ms: 8_000,
        }
    }
}

impl Default for Settings {
    fn default() -> Self {
        Self {
            schema_version: SCHEMA_VERSION,
            providers: ProviderSettings::default(),
            sound: SoundSettings::default(),
            microphone: MicrophoneSettings::default(),
            text: TextSettings::default(),
            app: AppSettings::default(),
            profiles: ProfileSettings::default(),
        }
    }
}

#[derive(Debug, thiserror::Error)]
pub enum SettingsError {
    #[error("io: {0}")]
    Io(#[from] std::io::Error),
    #[error("parse: {0}")]
    Parse(#[from] serde_json::Error),
}

/// Current on-disk schema. Bump when a field changes meaning; `migrate`
/// upgrades older files in place.
pub const SCHEMA_VERSION: u32 = 4;

impl Settings {
    pub fn to_json(&self) -> Result<String, SettingsError> {
        Ok(serde_json::to_string_pretty(self)?)
    }
    pub fn from_json(s: &str) -> Result<Self, SettingsError> {
        let mut v: Self = serde_json::from_str(s)?;
        v.migrate();
        Ok(v)
    }

    /// Default settings file location (desktop).
    pub fn default_path() -> Option<PathBuf> {
        store::default_config_dir().map(|d| d.join(store::SETTINGS_FILE))
    }

    /// Load from `path`; a missing file yields defaults (first start).
    pub fn load(path: &Path) -> Result<Self, SettingsError> {
        let mut s: Self = store::read_json(path)?.unwrap_or_default();
        s.migrate();
        Ok(s)
    }

    pub fn save(&self, path: &Path) -> Result<(), SettingsError> {
        store::write_json(path, self)
    }

    /// Upgrade older schemas. Unknown newer versions are kept as they are.
    pub fn migrate(&mut self) {
        // Up to v3: a short-lived default of 12 s chunks is taken back
        // (files stamped v2 by that build included).
        if self.schema_version < 3 && self.sound.vad.chunk_interval_ms == 12000 {
            self.sound.vad.chunk_interval_ms = Self::default().sound.vad.chunk_interval_ms;
        }
        // v4 (historical): installs before the profiles moved to the
        // defaults of the day. Today's defaults are the
        // plain setup; the app's profile store sorts an old file into the
        // Default profile and, when it was tuned, a personal one.
        if self.schema_version < 4 {
            let d = Self::default();
            self.sound.vad.chunk_interval_ms = d.sound.vad.chunk_interval_ms;
            self.sound.vad.silence_duration_ms = d.sound.vad.silence_duration_ms;
            self.sound.vad.refine = d.sound.vad.refine;
        }
        if self.schema_version < SCHEMA_VERSION {
            self.schema_version = SCHEMA_VERSION;
        }
        // The vocabulary is one list per profile. Earlier it was kept
        // with each speech service (`keywords`): those words join the
        // list, here and in every stored profile.
        fold_keywords(&mut self.providers, &mut self.text);
        for p in &mut self.profiles.list {
            fold_keywords(&mut p.providers, &mut p.text);
        }
    }
    /// Options for the active provider (defaults if none stored).
    pub fn active_options(&self) -> ProviderOptions {
        self.providers
            .options
            .get(&self.providers.active)
            .cloned()
            .unwrap_or_default()
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn vocabulary_kept_with_the_services_joins_the_one_list() {
        let mut s = Settings::default();
        s.text.training.learn("Zürich", "Sirich", "deepgram");
        let with = |words: &[&str]| ProviderOptions {
            keywords: words.iter().map(|w| w.to_string()).collect(),
            ..Default::default()
        };
        s.providers.options.insert("openai".into(), with(&["Korner", "zürich"]));
        s.providers
            .options
            .insert("deepgram".into(), with(&["Korner", "Bettina"]));
        let mut round = Settings::from_json(&s.to_json().unwrap()).unwrap();
        assert_eq!(round.text.training.vocabulary(), ["Zürich", "Korner", "Bettina"]);
        assert!(round.providers.options.values().all(|o| o.keywords.is_empty()));
        // The trained word kept its form; the others have none.
        assert_eq!(round.text.training.words[0].heard.len(), 1);
        assert!(round.text.training.words[1].heard.is_empty());
        // Again: nothing changes.
        round.migrate();
        assert_eq!(round.text.training.vocabulary().len(), 3);
        // The words are proposals also while the swapping is off.
        round.text.training.enabled = false;
        assert_eq!(round.text.training.vocabulary().len(), 3);
        assert!(round.text.training.learned_words("deepgram").is_empty());
    }

    #[test]
    fn heard_forms_belong_to_their_service() {
        let mut t = TrainingSettings::default();
        t.learn("Zürich", "Sirich", "deepgram");
        t.learn("Zürich", "Sirich.", "deepgram");
        t.learn("Zürich", "Zürcher", "openai");
        // The same wrong form from another service is a form of its own.
        t.learn("Zürich", "Sirich", "openai");
        // A hit is no form.
        t.learn("Zürich", "zürich", "openai");
        // From a file written before the service was kept.
        t.words[0].heard.push(HeardForm {
            text: "Zirich".into(),
            count: 2,
            provider: String::new(),
        });
        assert_eq!(t.words.len(), 1);
        assert_eq!(t.words[0].heard[0].count, 2);
        assert_eq!(t.learned_words("deepgram")[0].heard, ["Sirich", "Zirich"]);
        assert_eq!(t.learned_words("openai")[0].heard, ["Zürcher", "Sirich", "Zirich"]);
        // A service nothing was said to: the word (a hint) and the old forms.
        assert_eq!(t.learned_words("azure")[0].heard, ["Zirich"]);
        // An old file reads as before and is written back without the field.
        let old: HeardForm = serde_json::from_str(r#"{"text":"x","count":1}"#).unwrap();
        assert!(old.provider.is_empty());
        assert_eq!(serde_json::to_string(&old).unwrap(), r#"{"text":"x","count":1}"#);
    }

    #[test]
    fn other_sound_values_are_kept() {
        let mut v: serde_json::Value = serde_json::from_str(&Settings::default().to_json().unwrap()).unwrap();
        v["sound"]["some_stage"] = serde_json::json!({ "on": true, "level": 3 });
        let s = Settings::from_json(&v.to_string()).unwrap();
        assert_eq!(s.sound.extra["some_stage"]["level"], 3);
        let back: serde_json::Value = serde_json::from_str(&s.to_json().unwrap()).unwrap();
        assert_eq!(back["sound"]["some_stage"], v["sound"]["some_stage"]);
        assert_eq!(back["sound"]["agc"], true);
    }

    #[test]
    fn roundtrip_and_defaults() {
        let s = Settings::default();
        let back = Settings::from_json(&s.to_json().unwrap()).unwrap();
        assert_eq!(back.providers.active, "elevenlabs");
        assert_eq!(back.sound.vad.silence_duration_ms, 900);
        assert!(!back.sound.vad.refine);
        assert!(!back.sound.vad.agreement);
        assert!(!back.sound.impaired_voice);
        assert!(back.sound.extra.is_empty());
        assert!(back.microphone.device_id.is_none());
        assert_eq!(back.active_options().transfer, TransferMode::Batch);
    }

    #[test]
    fn partial_provider_options_take_defaults() {
        let mut json: serde_json::Value = serde_json::from_str(&Settings::default().to_json().unwrap()).unwrap();
        json["providers"]["options"]["deepgram"] = serde_json::json!({ "transfer": "Batch" });
        let s = Settings::from_json(&json.to_string()).unwrap();
        assert_eq!(s.active_options().transfer, TransferMode::Batch);
        assert!(s.active_options().keywords.is_empty());
    }

    #[test]
    fn load_save_roundtrip_and_missing_file_is_default() {
        let dir = std::env::temp_dir().join(format!("ikk-settings-test-{}", std::process::id()));
        let path = dir.join("settings.json");
        let loaded = Settings::load(&path).unwrap();
        assert_eq!(loaded.providers.active, "elevenlabs");
        let mut s = loaded;
        s.providers.active = "openai".into();
        s.save(&path).unwrap();
        assert_eq!(Settings::load(&path).unwrap().providers.active, "openai");
        assert!(
            !dir.join("settings.json.tmp").exists(),
            "atomic write leaves no temp file"
        );
        let _ = std::fs::remove_dir_all(dir);
    }

    #[test]
    fn per_provider_options() {
        let mut s = Settings::default();
        s.providers.options.insert(
            "voiceitt".into(),
            ProviderOptions {
                transfer: TransferMode::Batch,
                capitalisation: true,
                ..Default::default()
            },
        );
        s.providers.active = "voiceitt".into();
        assert_eq!(s.active_options().transfer, TransferMode::Batch);
        assert!(s.active_options().capitalisation);
    }

    #[test]
    fn old_chunk_interval_is_migrated() {
        for stamped in [1, 2] {
            let mut s = Settings {
                schema_version: stamped,
                ..Default::default()
            };
            s.sound.vad.chunk_interval_ms = 12000;
            s.migrate();
            assert_eq!(s.sound.vad.chunk_interval_ms, 1500);
            assert_eq!(s.schema_version, SCHEMA_VERSION);
        }
        // v3 installs: chunk and pause to the defaults; the transfer choice
        // is kept.
        let mut s = Settings {
            schema_version: 3,
            ..Default::default()
        };
        s.sound.vad.chunk_interval_ms = 2000;
        s.sound.vad.silence_duration_ms = 900;
        s.sound.vad.refine = false;
        s.providers.options.insert(
            "elevenlabs".into(),
            ProviderOptions {
                transfer: TransferMode::Streaming,
                ..Default::default()
            },
        );
        s.migrate();
        assert_eq!(s.sound.vad.chunk_interval_ms, 1500);
        assert_eq!(s.sound.vad.silence_duration_ms, 900);
        assert!(!s.sound.vad.refine);
        assert_eq!(s.providers.options["elevenlabs"].transfer, TransferMode::Streaming);
        // A current file is left alone.
        let mut s = Settings::default();
        s.sound.vad.chunk_interval_ms = 2000;
        s.migrate();
        assert_eq!(s.sound.vad.chunk_interval_ms, 2000);
    }
}
