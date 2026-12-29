//! Engine-independent speech-to-text model.
//!
//! This crate defines *what* a provider
//! is and *what* a session emits. It never knows a concrete provider and
//! never touches an audio device.

pub mod chunked;
pub mod lang;
pub mod merge;

use std::sync::Arc;
use std::time::Duration;

use ikk_audio::AudioFrame;
use serde::{Deserialize, Serialize};

/// Stable identifier of a provider, e.g. `"deepgram"`.
#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub struct ProviderId(pub String);

/// An API key or token. Never serialised, never logged.
#[derive(Clone)]
pub struct Secret(String);

impl Secret {
    pub fn new(value: impl Into<String>) -> Self {
        Self(value.into())
    }
    pub fn expose(&self) -> &str {
        &self.0
    }
}

impl std::fmt::Debug for Secret {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str("Secret(***)")
    }
}

/// What a provider can do. Drives routing and UI.
#[derive(Debug, Clone, Default, Serialize, Deserialize)]
pub struct Capabilities {
    pub batch: bool,
    pub streaming: bool,
    /// Streaming delivers provisional text before a segment is final.
    pub interim: bool,
    /// Streaming sessions may run a higher-quality batch pass on stop and
    /// append the tail the stream missed (Deepgram pattern).
    pub batch_replacement: bool,
    /// Sample rate the provider wants on the wire; `None` = pipeline rate.
    pub required_sample_rate_hz: Option<u32>,
    /// ISO-639-3 codes; empty = auto-detect only.
    pub languages: Vec<String>,
    /// Audio leaves the device. Always true for cloud providers.
    pub requires_network: bool,
    /// Most batch requests the provider accepts at once (`None`: the
    /// session's own limit). Azure's fast transcription allows one.
    pub max_in_flight: Option<usize>,
    /// The provider records the microphone itself (system recognizers);
    /// the engine then opens no capture and pushes no frames.
    pub own_audio: bool,
    /// Batch answers carry word times that hold still from one reading of
    /// the same speech to the next (within tens of milliseconds). The
    /// agreed-words mode then votes per moment instead of per text.
    pub timed_words: bool,
}

/// Something the user must set up outside the app before the provider
/// works, e.g. a system privacy switch.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct Setup {
    /// What is missing and why, for the user.
    pub message: String,
    /// Where to change it (a settings URI the shell can open), or empty.
    pub settings_url: String,
}

/// Streaming vs chunked batch, when a provider supports both.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize, Default)]
pub enum TransferMode {
    /// Live socket, interim text, no wait at stop.
    #[default]
    Streaming,
    /// Chunked upload, higher accuracy, 1–3 s wait per chunk.
    Batch,
}

/// Per-session settings handed to a provider. The engine builds this from
/// the user's settings; providers ignore what they do not support.
#[derive(Debug, Clone)]
pub struct SessionConfig {
    pub provider: ProviderId,
    pub credential: Option<Secret>,
    /// ISO-639-3 or empty for auto-detect.
    pub language: String,
    pub model: Option<String>,
    pub transfer: TransferMode,
    /// Bias terms with boost 1..=10 (Deepgram keywords, OpenAI prompt).
    pub keywords: Vec<(String, u8)>,
    /// Provider-side punctuation / number formatting.
    pub smart_format: bool,
    /// Silence that closes a segment server-side (Deepgram `endpointing`).
    pub endpointing: Duration,
    /// Provider-side utterance end signal (Deepgram `utterance_end_ms`).
    pub utterance_end: Duration,
    /// Batch mode: earliest cut at a gap between words (pauses cut as
    /// well, a timer at three times this length is the safety net); chunks
    /// are transcribed in parallel and released in order.
    pub chunk_interval: Duration,
    /// Batch mode: when a pause ends a thought that took several chunks,
    /// transcribe the whole thought again in one piece and replace the
    /// chunk texts (`Refined`). Quick first text, whole-recording quality
    /// a moment after the speaker stops.
    pub refine: bool,
    /// With `refine`: show the quick chunk texts only as `Interim` and type
    /// each thought once, when the second pass is in (or, if that fails,
    /// the chunk texts then). Off: type the chunks and replace them later.
    pub refine_preview: bool,
    /// Batch mode, agreed words only: the thought so far is transcribed
    /// every `step`; words that the last `windows` results agree on are
    /// typed and never changed, the rest at the pause. Replaces the
    /// quick chunks and the second pass.
    pub agreement: Option<Agreement>,
    /// Trained words (training mode, see [`ikk_text::learned`]): their
    /// heard forms are swapped in every result, and the ones resembling
    /// the thought so far go along as hints where the provider takes any.
    pub learned: Vec<ikk_text::LearnedWord>,
    /// The speaker's own words (names, terms): words no dictionary has.
    /// With `breath`, parts written apart that make one of them are
    /// joined like the parts of a dictionary word.
    pub vocabulary: Vec<String>,
    /// The trained words resembling the thought so far go along as hints
    /// (the user's switch for word proposals).
    pub hints: bool,
    /// The speaker is on a ventilator: pauses up to `longest` belong to
    /// the sentence, also inside a word (batch sessions).
    pub breath: Option<BreathPauses>,
    /// Values for session kinds a program adds ([`add_session`]); unused
    /// without them.
    pub extra: serde_json::Map<String, serde_json::Value>,
    /// Text models such a session kind may ask: those the person has
    /// stored a key for and allowed. Unused by the built-in kinds.
    pub text_models: Vec<TextModel>,
    /// The end of what earlier dictations of this program run wrote: for
    /// session kinds that judge a text by what stands before it. Unused
    /// by the built-in kinds.
    pub context: String,
    /// Other speech services such a session kind may ask as well: those
    /// the person has stored a key for and allowed. Unused by the
    /// built-in kinds.
    pub other_readers: Vec<OtherReader>,
}

/// A speech service with the person's key (see
/// [`SessionConfig::other_readers`]).
#[derive(Clone)]
pub struct OtherReader {
    pub provider: Arc<dyn Provider>,
    pub credential: Secret,
}

impl std::fmt::Debug for OtherReader {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(f, "OtherReader({})", self.provider.id().0)
    }
}

/// A text model with the person's key (see [`SessionConfig::text_models`]).
#[derive(Clone)]
pub struct TextModel {
    pub model: Arc<dyn TextCorrector>,
    pub credential: Secret,
}

impl std::fmt::Debug for TextModel {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(f, "TextModel({})", self.model.id())
    }
}

/// See [`SessionConfig::breath`].
#[derive(Debug, Clone, Copy)]
pub struct BreathPauses {
    /// The longest pause one breath makes.
    pub longest: Duration,
    /// Shorten such pauses in the clips that go to the recogniser.
    pub shorten: bool,
    /// Whether a string is a word of a language (word, language code):
    /// with it, word parts written apart are joined when the whole is a
    /// word and a part alone is not. `None`: nothing is joined.
    pub is_word: Option<fn(&str, &str) -> bool>,
    /// The language of a text, for sessions without a set language (the
    /// speech service finds it by itself): the code to pass to `is_word`.
    pub language_of: Option<fn(&str) -> &'static str>,
}

/// See [`SessionConfig::agreement`].
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Agreement {
    pub step: Duration,
    pub windows: usize,
    /// How far back a window reaches. The provider's response time grows
    /// with the clip (whisper-1: 5 s clip 1.3 s, 28 s clip 5.3 s), and the
    /// words still open only need the last several seconds of context;
    /// new words are aligned to the typed ones by their last words. The
    /// span also sets the cost: every second of speech is uploaded about
    /// `span / step` times. Measured on the two reference samples with
    /// ElevenLabs (live replay, two passes each): 12 s and 8 s read the
    /// same words (10× against 7× the recording uploaded); 6 s dropped
    /// words and left a 7 s gap.
    pub span: Duration,
}

impl Agreement {
    pub const DEFAULT_SPAN: Duration = Duration::from_secs(8);
}

impl SessionConfig {
    pub fn new(provider: impl Into<String>) -> Self {
        Self {
            provider: ProviderId(provider.into()),
            credential: None,
            language: String::new(),
            model: None,
            transfer: TransferMode::Streaming,
            keywords: Vec::new(),
            smart_format: true,
            endpointing: Duration::from_millis(800),
            utterance_end: Duration::from_millis(1000),
            chunk_interval: Duration::from_millis(2000),
            refine: false,
            refine_preview: false,
            agreement: None,
            breath: None,
            learned: Vec::new(),
            vocabulary: Vec::new(),
            hints: true,
            extra: serde_json::Map::new(),
            text_models: Vec::new(),
            context: String::new(),
            other_readers: Vec::new(),
        }
    }
}

/// A complete recording for batch transcription.
#[derive(Debug, Clone)]
pub struct AudioClip {
    pub frames: Vec<AudioFrame>,
}

impl AudioClip {
    pub fn sample_rate_hz(&self) -> u32 {
        self.frames
            .first()
            .map(|f| f.sample_rate_hz)
            .unwrap_or(ikk_audio::PIPELINE_SAMPLE_RATE_HZ)
    }
    pub fn samples(&self) -> Vec<f32> {
        self.frames.iter().flat_map(|f| f.samples.iter().copied()).collect()
    }
    pub fn duration(&self) -> Duration {
        self.frames.iter().map(|f| f.duration()).sum()
    }
    /// 16-bit PCM at `target_hz` (resampled if needed), the wire format most
    /// providers accept as `linear16` / `audio/wav`.
    pub fn to_pcm_s16le(&self, target_hz: u32) -> Vec<u8> {
        let samples = self.samples();
        let samples = ikk_audio::dsp::resample_linear(&samples, self.sample_rate_hz(), target_hz);
        let mut out = Vec::with_capacity(samples.len() * 2);
        for s in samples {
            out.extend_from_slice(&((s.clamp(-1.0, 1.0) * 32767.0) as i16).to_le_bytes());
        }
        out
    }
    /// WAV container around [`Self::to_pcm_s16le`].
    pub fn to_wav(&self, target_hz: u32) -> Vec<u8> {
        let pcm = self.to_pcm_s16le(target_hz);
        let mut w = Vec::with_capacity(44 + pcm.len());
        w.extend_from_slice(b"RIFF");
        w.extend_from_slice(&(36 + pcm.len() as u32).to_le_bytes());
        w.extend_from_slice(b"WAVEfmt ");
        w.extend_from_slice(&16u32.to_le_bytes());
        w.extend_from_slice(&1u16.to_le_bytes());
        w.extend_from_slice(&1u16.to_le_bytes());
        w.extend_from_slice(&target_hz.to_le_bytes());
        w.extend_from_slice(&(target_hz * 2).to_le_bytes());
        w.extend_from_slice(&2u16.to_le_bytes());
        w.extend_from_slice(&16u16.to_le_bytes());
        w.extend_from_slice(b"data");
        w.extend_from_slice(&(pcm.len() as u32).to_le_bytes());
        w.extend_from_slice(&pcm);
        w
    }
}

/// One recognised word with its position in the clip.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct Word {
    pub text: String,
    pub start: Duration,
    pub end: Duration,
}

/// Result of a batch transcription.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct Transcript {
    pub text: String,
    pub language: Option<String>,
    pub confidence: Option<f32>,
    /// Word timestamps when the provider gives them (ElevenLabs, whisper-1);
    /// the agreed-words mode votes per moment with them.
    #[serde(default)]
    pub words: Vec<Word>,
}

/// What a session emits over time: finals, interims, segment
/// refinements and batch replacements.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub enum TranscriptEvent {
    /// Provisional text; replaces the previous interim.
    Interim(String),
    /// Committed fragment; append.
    Final(String),
    /// Better text for the current rolling segment; replaces it.
    SegmentRefine(String),
    /// The whole thought transcribed in one piece once a pause ended it:
    /// replaces the last `segments` finals, which were its quick chunks.
    Refined { segments: usize, text: String },
    /// Full-audio batch pass; replaces everything emitted so far.
    Replace(String),
    /// Audio sent to the provider so far in this session, against audio
    /// recorded: what the session costs. Sent after every upload; the
    /// chunked and agreement modes upload the same speech several times.
    Usage { uploaded_ms: u64, recorded_ms: u64 },
    /// Provider or transport failure.
    Error(ErrorClass),
    /// More about the segment whose `Final` came just before: sent by
    /// services that name their segments and tell what else may have been
    /// said for a word. The shell offers it; nothing is typed from it.
    Segment(SegmentInfo),
    /// Provider closed the session.
    Closed,
}

/// A finished segment as its service names it, with its words.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct SegmentInfo {
    /// The service's name for the segment; [`Feedback`] refers to it.
    pub id: String,
    pub text: String,
    pub words: Vec<WordInfo>,
}

/// A word of a [`SegmentInfo`]; its place in `words` is its index.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct WordInfo {
    pub text: String,
    /// How sure the service is of the word (0..1), when it tells.
    #[serde(default)]
    pub confidence: Option<f32>,
    /// What else may have been said, the most likely first.
    #[serde(default)]
    pub alternatives: Vec<String>,
}

/// The text the person accepted for one or several segments, for a
/// service that learns from it ([`Provider::feedback`]).
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct Feedback {
    /// The segments the text stands for, in the order they were said.
    pub segments: Vec<String>,
    /// Their text as the person accepted it, changed or not.
    pub text: String,
    /// The person lets the service keep it; false: nothing is kept.
    pub store: bool,
    /// Words that were said again instead of being typed.
    #[serde(default)]
    pub replacements: Vec<Replaced>,
}

/// Words `start_word` ..= `end_word` of `segment` (indices into its
/// [`SegmentInfo::words`]) were replaced by saying them again, which
/// gave the segment `by_segment`.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct Replaced {
    pub segment: String,
    pub start_word: usize,
    pub end_word: usize,
    pub by_segment: String,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub enum ErrorClass {
    /// Wrong or expired credential; do not retry, tell the user.
    Unauthorized,
    /// Quota or rate limit; back off, maybe fall back.
    Throttled,
    /// Network gone; retry with backoff.
    Transport,
    /// Provider rejected the audio or config.
    BadRequest(String),
    Other(String),
}

impl ErrorClass {
    /// Map an HTTP status to a class. The provider's reason is logged
    /// (shortened, never the request), because the class alone cannot
    /// tell a wrong key from a key without the needed permission.
    pub fn from_status(status: u16, body: &str) -> Self {
        if status != 200 {
            let reason: String = body.chars().filter(|c| !c.is_control()).take(240).collect();
            tracing::warn!(status, reason, "provider refused the request");
        }
        match status {
            401 | 403 => Self::Unauthorized,
            429 | 402 => Self::Throttled,
            400 | 422 => Self::BadRequest(body.chars().take(200).collect()),
            s if s >= 500 => Self::Transport,
            _ => Self::Other(format!("HTTP {status}: {}", body.chars().take(200).collect::<String>())),
        }
    }

    /// Classify a free-text transport/provider error message.
    pub fn from_message(msg: &str) -> Self {
        let m = msg.to_lowercase();
        if [
            "401",
            "403",
            "unauthorized",
            "forbidden",
            "invalid api key",
            "invalid_api_key",
        ]
        .iter()
        .any(|k| m.contains(k))
        {
            Self::Unauthorized
        } else if m.contains("429") || m.contains("rate limit") || m.contains("quota") {
            Self::Throttled
        } else if [
            "no longer supported",
            "deprecated",
            "invalid value",
            "invalid_request",
            "unknown parameter",
            "invalid model",
            "model_not_found",
        ]
        .iter()
        .any(|k| m.contains(k))
        {
            Self::BadRequest(msg.chars().take(200).collect())
        } else {
            Self::Transport
        }
    }

    /// Whether retrying the same request can succeed.
    pub fn is_retryable(&self) -> bool {
        matches!(self, Self::Throttled | Self::Transport)
    }
}

#[derive(Debug, thiserror::Error)]
pub enum SttError {
    #[error("provider error: {0:?}")]
    Provider(ErrorClass),
    #[error("provider does not support this mode")]
    Unsupported,
    #[error("no credential for provider")]
    MissingCredential,
    /// A credential is set but not in the provider's format.
    #[error("credential not usable: {0}")]
    BadCredential(&'static str),
}

/// A live session. Audio goes in, events come out. Implemented by
/// true streaming adapters and by [`chunked::ChunkedBatchSession`].
#[async_trait::async_trait]
pub trait StreamingSession: Send {
    async fn push(&mut self, frame: AudioFrame) -> Result<(), SttError>;
    /// Close the segment spoken so far and deliver it as `Final` now.
    async fn cut_segment(&mut self) -> Result<(), SttError>;
    /// Flush and close. Remaining events (last finals, batch tail, `Closed`)
    /// are still delivered through [`Self::events`] afterwards; callers drain
    /// until `Closed`.
    async fn finish(&mut self) -> Result<(), SttError>;
    fn events(&mut self) -> &mut tokio::sync::mpsc::Receiver<TranscriptEvent>;
}

/// A speech-to-text provider. Implemented in `ikk-providers`,
/// `ikk-stt-local` and any additional engine crate.
#[async_trait::async_trait]
pub trait Provider: Send + Sync {
    fn id(&self) -> ProviderId;
    fn display_name(&self) -> &'static str;
    fn capabilities(&self) -> Capabilities;

    async fn transcribe(&self, audio: AudioClip, cfg: &SessionConfig) -> Result<Transcript, SttError>;

    /// A true streaming session. Providers without streaming return
    /// `Unsupported`; use [`open_session`] to get chunked batch instead.
    async fn stream(&self, cfg: &SessionConfig) -> Result<Box<dyn StreamingSession>, SttError>;

    /// What the user still has to set up before this provider works, if
    /// anything. Checked after consent, before a session opens.
    fn setup_needed(&self) -> Option<Setup> {
        None
    }

    /// The text the person accepted goes back to a service that learns
    /// from it. Services that take none answer `Unsupported`.
    async fn feedback(&self, _cfg: &SessionConfig, _feedback: Feedback) -> Result<(), SttError> {
        Err(SttError::Unsupported)
    }

    /// The person no longer lets the text go back: whatever the service
    /// keeps open for it (a connection on which the service may keep
    /// what it hears) ends now, before the next dictation.
    fn end_feedback(&self) {}
}

/// Whether `text` is written in the script of `language` (ISO-639-3).
/// Recognisers given a few seconds of unclear speech sometimes answer in
/// Japanese, Arabic or Georgian; such text is noise for a German
/// dictation. Languages this does not know about accept everything.
pub fn text_fits_language(text: &str, language: &str) -> bool {
    let latin = matches!(
        language,
        "deu"
            | "gsw"
            | "eng"
            | "fra"
            | "ita"
            | "spa"
            | "por"
            | "nld"
            | "swe"
            | "dan"
            | "nor"
            | "fin"
            | "pol"
            | "ces"
            | "hun"
            | "ron"
            | "tur"
    );
    if !latin {
        return true;
    }
    let letters: Vec<char> = text.chars().filter(|c| c.is_alphabetic()).collect();
    if letters.is_empty() {
        return true;
    }
    let foreign = letters
        .iter()
        .filter(|c| !matches!(**c, 'A'..='Z' | 'a'..='z' | '\u{00C0}'..='\u{024F}' | '\u{1E00}'..='\u{1EFF}'))
        .count();
    foreign * 2 < letters.len()
}

/// A session kind added by the program that links it: gets the provider
/// and the config (its own values in [`SessionConfig::extra`]) and
/// answers with a session, or `None` to leave the choice to
/// [`open_session`].
pub type SessionFactory = fn(Arc<dyn Provider>, &SessionConfig) -> Option<Box<dyn StreamingSession>>;

static SESSION_FACTORY: std::sync::OnceLock<SessionFactory> = std::sync::OnceLock::new();

/// Adds a session kind, asked first by every [`open_session`] from now
/// on. Once per program; a second call changes nothing.
pub fn add_session(factory: SessionFactory) {
    let _ = SESSION_FACTORY.set(factory);
}

/// Opens the best session for the config: an added kind if it takes the
/// config, streaming if requested and supported, otherwise chunked batch
/// over `transcribe`.
pub async fn open_session(
    provider: Arc<dyn Provider>,
    cfg: &SessionConfig,
) -> Result<Box<dyn StreamingSession>, SttError> {
    if let Some(session) = SESSION_FACTORY.get().and_then(|f| f(provider.clone(), cfg)) {
        return Ok(session);
    }
    let caps = provider.capabilities();
    if caps.streaming && (cfg.transfer == TransferMode::Streaming || !caps.batch) {
        return provider.stream(cfg).await;
    }
    if caps.batch {
        return Ok(Box::new(chunked::ChunkedBatchSession::new(provider, cfg.clone())));
    }
    Err(SttError::Unsupported)
}

/// Routing decision for a session: which provider, and what to fall back to.
#[derive(Debug, Clone)]
pub struct RoutingPolicy {
    pub primary: ProviderId,
    pub fallback: Option<ProviderId>,
}

/// Makes a provider a program adds to the built-in ones.
pub type ProviderFactory = fn() -> Box<dyn Provider>;

static ADDED_PROVIDERS: std::sync::Mutex<Vec<ProviderFactory>> = std::sync::Mutex::new(Vec::new());

/// Adds a provider to every registry filled from now on; it stands
/// before the built-in ones. Call once per provider, at start.
pub fn add_provider(factory: ProviderFactory) {
    ADDED_PROVIDERS.lock().unwrap_or_else(|e| e.into_inner()).push(factory);
}

/// The providers added with [`add_provider`], in the order they were added.
pub fn added_providers() -> Vec<Box<dyn Provider>> {
    ADDED_PROVIDERS
        .lock()
        .unwrap_or_else(|e| e.into_inner())
        .iter()
        .map(|f| f())
        .collect()
}

/// Registry of available providers; the engine selects from it.
#[derive(Default, Clone)]
pub struct ProviderRegistry {
    providers: Vec<Arc<dyn Provider>>,
    /// Correctors by id; the first one registered is the default.
    correctors: Vec<Arc<dyn TextCorrector>>,
}

impl ProviderRegistry {
    pub fn new() -> Self {
        Self::default()
    }
    pub fn register(&mut self, p: Box<dyn Provider>) {
        self.providers.push(Arc::from(p));
    }
    pub fn get(&self, id: &ProviderId) -> Option<Arc<dyn Provider>> {
        self.providers.iter().find(|p| &p.id() == id).cloned()
    }
    pub fn ids(&self) -> Vec<ProviderId> {
        self.providers.iter().map(|p| p.id()).collect()
    }
    /// A text corrector (grammar checker or text model); the first one
    /// registered is the default for sessions that name none.
    pub fn set_corrector(&mut self, c: Arc<dyn TextCorrector>) {
        self.correctors.retain(|x| x.id() != c.id());
        self.correctors.push(c);
    }
    /// The default corrector, if any.
    pub fn corrector(&self) -> Option<Arc<dyn TextCorrector>> {
        self.correctors.first().cloned()
    }
    /// The corrector with this id, or the default when the id is unknown
    /// or empty.
    pub fn corrector_named(&self, id: &str) -> Option<Arc<dyn TextCorrector>> {
        self.correctors
            .iter()
            .find(|c| c.id() == id)
            .cloned()
            .or_else(|| self.corrector())
    }
    /// The corrector that runs on the device, if one is registered.
    pub fn local_corrector(&self) -> Option<Arc<dyn TextCorrector>> {
        self.correctors.iter().find(|c| c.local()).cloned()
    }
    pub fn corrector_ids(&self) -> Vec<&'static str> {
        self.correctors.iter().map(|c| c.id()).collect()
    }
}

/// Corrects grammar and spelling of dictated text (LanguageTool and the
/// like). Text leaves the device, so it needs the user's consent like a
/// speech provider.
#[async_trait::async_trait]
pub trait TextCorrector: Send + Sync {
    /// Consent id, e.g. "languagetool".
    fn id(&self) -> &'static str;
    fn display_name(&self) -> &'static str;
    /// `language`: the settings language (ISO-639-3) or empty for auto.
    /// `credential`: the user's account with the checker, if any (higher
    /// limits); without it the anonymous service is used.
    /// Returns the corrected text, or `None` when nothing needs changing.
    async fn correct(&self, text: &str, language: &str, credential: Option<&str>) -> Result<Option<String>, SttError>;
    /// Like [`Self::correct`], for a range the person picked for
    /// correction themselves (a word, a few words): a checker may be
    /// bolder there than in running text.
    async fn correct_picked(
        &self,
        text: &str,
        language: &str,
        credential: Option<&str>,
    ) -> Result<Option<String>, SttError> {
        self.correct(text, language, credential).await
    }
    /// Runs on the device: needs neither a credential nor consent, since
    /// no text leaves the machine. The engine uses such a corrector when
    /// the chosen one has no key.
    fn local(&self) -> bool {
        false
    }
    /// Text-model correctors: which model to ask (empty = the default).
    /// Rule-based checkers ignore it.
    fn set_model(&self, _model: &str) {}
    /// Text-model correctors: write feminine plurals of persons with the
    /// gender colon ("Autor:innen"). Rule-based checkers ignore it.
    fn set_gender_colon(&self, _on: bool) {}
    /// Other things the person may have said in place of `marked` (up to
    /// five, the most likely first), judged with the text around it when
    /// `context` is not empty. Only text models can.
    async fn suggest(
        &self,
        _marked: &str,
        _context: &str,
        _language: &str,
        _credential: Option<&str>,
    ) -> Result<Vec<String>, SttError> {
        Err(SttError::Unsupported)
    }
    /// Text-model correctors: the speaker is on a ventilator, a word may
    /// have come back in parts. Rule-based checkers ignore it.
    fn set_broken_words(&self, _on: bool) {}
    /// Text models: one free question. `instruction` says what to do with
    /// `text`; `model` names the model to ask (empty = the one set).
    async fn ask(
        &self,
        _instruction: &str,
        _text: &str,
        _model: &str,
        _credential: Option<&str>,
    ) -> Result<String, SttError> {
        Err(SttError::Unsupported)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn secret_never_prints() {
        let s = Secret::new("sk-123");
        assert_eq!(format!("{s:?}"), "Secret(***)");
        assert_eq!(s.expose(), "sk-123");
    }

    #[test]
    fn error_classes() {
        assert_eq!(ErrorClass::from_status(401, ""), ErrorClass::Unauthorized);
        assert_eq!(ErrorClass::from_status(429, ""), ErrorClass::Throttled);
        assert!(matches!(ErrorClass::from_status(400, "bad"), ErrorClass::BadRequest(_)));
        assert_eq!(ErrorClass::from_status(503, ""), ErrorClass::Transport);
        assert_eq!(
            ErrorClass::from_message("ws: 401 Unauthorized"),
            ErrorClass::Unauthorized
        );
        assert!(ErrorClass::from_message("connection reset").is_retryable());
        assert!(!ErrorClass::from_message("invalid api key").is_retryable());
    }

    #[test]
    fn foreign_script_does_not_fit_a_latin_language() {
        assert!(text_fits_language("Hallo, ich möchte schreiben.", "deu"));
        assert!(text_fits_language("Zürich – Genève, 12 %", "gsw"));
        assert!(!text_fits_language("なめるな。", "deu"));
        assert!(!text_fits_language("იეცილივისუს, და ბირხემფასასუ.", "deu"));
        assert!(!text_fits_language("عليك.", "eng"));
        assert!(text_fits_language("なめるな。", "jpn"));
        assert!(text_fits_language("123", "deu"));
    }

    #[test]
    fn clip_wav_header() {
        let clip = AudioClip {
            frames: vec![AudioFrame {
                samples: vec![0.0; 160],
                sample_rate_hz: 16_000,
                offset: Duration::ZERO,
                speech: None,
            }],
        };
        let wav = clip.to_wav(16_000);
        assert_eq!(&wav[0..4], b"RIFF");
        assert_eq!(wav.len(), 44 + 320);
        assert_eq!(clip.to_pcm_s16le(48_000).len(), 960);
    }
}
