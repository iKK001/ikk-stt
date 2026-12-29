use std::sync::{Arc, Mutex as StdMutex};
use std::time::Duration;

use ikk_audio::{AudioError, AudioFrame, Capture};
use ikk_output::{AccessLevel, OutputError, TargetStatus, TextSink};
use ikk_stt::*;
use tokio::sync::mpsc;

use super::*;

// ---------- fakes ----------

/// Provider whose streaming session turns every pushed frame into a final
/// "f<n>" after cut_segment, so tests control exactly when finals appear.
struct FakeProvider;

struct FakeSession {
    pushed: usize,
    tx: mpsc::Sender<TranscriptEvent>,
    rx: mpsc::Receiver<TranscriptEvent>,
}

#[async_trait::async_trait]
impl StreamingSession for FakeSession {
    async fn push(&mut self, _f: AudioFrame) -> Result<(), SttError> {
        self.pushed += 1;
        let _ = self
            .tx
            .send(TranscriptEvent::Interim(format!("i{}", self.pushed)))
            .await;
        Ok(())
    }
    async fn cut_segment(&mut self) -> Result<(), SttError> {
        let _ = self.tx.send(TranscriptEvent::Final(format!("f{}", self.pushed))).await;
        Ok(())
    }
    async fn finish(&mut self) -> Result<(), SttError> {
        let _ = self.tx.send(TranscriptEvent::Final("tail".into())).await;
        let _ = self.tx.send(TranscriptEvent::Closed).await;
        Ok(())
    }
    fn events(&mut self) -> &mut mpsc::Receiver<TranscriptEvent> {
        &mut self.rx
    }
}

#[async_trait::async_trait]
impl Provider for FakeProvider {
    fn id(&self) -> ProviderId {
        ProviderId("fake".into())
    }
    fn display_name(&self) -> &'static str {
        "Fake"
    }
    fn capabilities(&self) -> Capabilities {
        Capabilities {
            streaming: true,
            interim: true,
            requires_network: true,
            own_audio: false,
            timed_words: false,
            ..Default::default()
        }
    }
    async fn transcribe(&self, _: AudioClip, _: &SessionConfig) -> Result<Transcript, SttError> {
        Err(SttError::Unsupported)
    }
    async fn stream(&self, _: &SessionConfig) -> Result<Box<dyn StreamingSession>, SttError> {
        let (tx, rx) = mpsc::channel(64);
        Ok(Box::new(FakeSession { pushed: 0, tx, rx }))
    }
    fn end_feedback(&self) {
        FEEDBACK_ENDED.fetch_add(1, std::sync::atomic::Ordering::SeqCst);
    }
}

/// How often a service was told that nothing more goes back.
static FEEDBACK_ENDED: std::sync::atomic::AtomicUsize = std::sync::atomic::AtomicUsize::new(0);

/// Capture fed by the test through a channel.
struct FakeCapture {
    rx: mpsc::Receiver<AudioFrame>,
}
impl Capture for FakeCapture {
    fn frames(&mut self) -> &mut mpsc::Receiver<AudioFrame> {
        &mut self.rx
    }
    fn level_dbfs(&self) -> f32 {
        -30.0
    }
    fn stop(self: Box<Self>) {}
}

#[derive(Clone, Default)]
struct SinkLog {
    typed: Arc<StdMutex<Vec<String>>>,
}

struct FakeSink {
    status: TargetStatus,
    typing_ok: bool,
    log: SinkLog,
}
impl TextSink for FakeSink {
    fn access_level(&self) -> AccessLevel {
        AccessLevel::BasicTyping
    }
    fn probe(&mut self) -> TargetStatus {
        self.status.clone()
    }
    fn type_text(&mut self, text: &str) -> Result<(), OutputError> {
        if self.typing_ok {
            self.log.typed.lock().unwrap().push(text.into());
            Ok(())
        } else {
            Err(OutputError::Failed("dropped".into()))
        }
    }
    fn backspace(&mut self, _: usize) -> Result<(), OutputError> {
        Ok(())
    }
}

fn speech_frame() -> AudioFrame {
    AudioFrame {
        samples: vec![0.3; 1600],
        sample_rate_hz: 16_000,
        offset: Duration::ZERO,
        speech: None,
    }
}
fn silence_frame() -> AudioFrame {
    AudioFrame {
        samples: vec![0.0005; 1600],
        sample_rate_hz: 16_000,
        offset: Duration::ZERO,
        speech: None,
    }
}

fn start_cfg() -> StartConfig {
    StartConfig {
        session: SessionConfig::new("fake"),
        capture: ikk_audio::CaptureConfig::default(),
        text: ikk_text::TextConfig::default(),
        vad_mode: ikk_audio::vad::VadMode::Normal,
        pause: Duration::from_millis(300),
        command_locale: "de-CH".into(),
        quote_commands: true,
        signs: Vec::new(),
        flow_ms: 0,
        correction: false,
        corrector: String::new(),
        correction_rewrites: false,
        review: false,
        report: false,
    }
}

struct Rig {
    handle: EngineHandle,
    frames: mpsc::Sender<AudioFrame>,
    log: SinkLog,
}

fn rig(status: TargetStatus, typing_ok: bool) -> Rig {
    let mut reg = ProviderRegistry::new();
    reg.register(Box::new(FakeProvider));
    let log = SinkLog::default();
    let sink = FakeSink {
        status,
        typing_ok,
        log: log.clone(),
    };
    let (ftx, frx) = mpsc::channel(256);
    let frx = Arc::new(StdMutex::new(Some(frx)));
    let opener: CaptureOpener = Box::new(move |_cfg| {
        let rx = frx.lock().unwrap().take().ok_or(AudioError::NoDevice)?;
        Ok(Box::new(FakeCapture { rx }) as Box<dyn Capture>)
    });
    let handle = Engine::spawn_with(reg, Box::new(sink), opener);
    Rig {
        handle,
        frames: ftx,
        log,
    }
}

async fn collect(handle: &mut EngineHandle, until: impl Fn(&EngineEvent) -> bool, max: Duration) -> Vec<EngineEvent> {
    let mut out = Vec::new();
    let deadline = tokio::time::Instant::now() + max;
    while let Ok(Some(ev)) = tokio::time::timeout_at(deadline, handle.events.recv()).await {
        let done = until(&ev);
        out.push(ev);
        if done {
            break;
        }
    }
    out
}

// ---------- tests ----------

#[tokio::test]
async fn consent_gate_then_full_dictation_into_target() {
    let Rig {
        mut handle,
        frames,
        log,
    } = rig(TargetStatus::Injectable(AccessLevel::BasicTyping), true);

    handle.send(EngineCommand::Start(Box::new(start_cfg()))).await;
    let evs = collect(
        &mut handle,
        |e| matches!(e, EngineEvent::ConsentRequired(_)),
        Duration::from_secs(1),
    )
    .await;
    assert!(evs
        .iter()
        .any(|e| matches!(e, EngineEvent::State(EngineState::AwaitingConsent))));

    handle.send(EngineCommand::GrantConsent("fake".into())).await;
    handle.send(EngineCommand::Start(Box::new(start_cfg()))).await;
    let evs = collect(
        &mut handle,
        |e| matches!(e, EngineEvent::State(EngineState::Listening)),
        Duration::from_secs(1),
    )
    .await;
    assert!(evs
        .iter()
        .any(|e| matches!(e, EngineEvent::State(EngineState::Listening))));

    // Speech, then a pause long enough for the VAD to close the segment.
    for _ in 0..5 {
        frames.send(speech_frame()).await.unwrap();
    }
    for _ in 0..12 {
        frames.send(silence_frame()).await.unwrap();
    }
    let evs = collect(
        &mut handle,
        |e| matches!(e, EngineEvent::Typed(_)),
        Duration::from_secs(2),
    )
    .await;
    assert!(evs.iter().any(|e| matches!(e, EngineEvent::Speech(true))), "{evs:?}");
    assert!(evs
        .iter()
        .any(|e| matches!(e, EngineEvent::Transcript(TranscriptEvent::Interim(_)))));
    assert!(evs.iter().any(|e| matches!(e, EngineEvent::Typed(_))));
    let first = log.typed.lock().unwrap()[0].clone();
    assert!(first.starts_with('f'), "{first}");

    handle.send(EngineCommand::Stop).await;
    let evs = collect(
        &mut handle,
        |e| matches!(e, EngineEvent::State(EngineState::Idle)),
        Duration::from_secs(3),
    )
    .await;
    assert!(evs
        .iter()
        .any(|e| matches!(e, EngineEvent::State(EngineState::Finishing))));
    // The session's finish() tail was typed too.
    let typed = log.typed.lock().unwrap().clone();
    assert_eq!(typed.len(), 2, "{typed:?}");
    assert_eq!(typed[1], " tail");
    handle.shutdown().await;
}

#[tokio::test]
async fn elevated_target_opens_fallback_and_transfers_later() {
    let Rig {
        mut handle,
        frames,
        log,
    } = rig(TargetStatus::Elevated, true);
    handle.send(EngineCommand::GrantConsent("fake".into())).await;
    handle.send(EngineCommand::Start(Box::new(start_cfg()))).await;
    let evs = collect(
        &mut handle,
        |e| matches!(e, EngineEvent::State(EngineState::Listening)),
        Duration::from_secs(1),
    )
    .await;
    assert!(evs.iter().any(|e| matches!(
        e,
        EngineEvent::FallbackRequired {
            reason: FallbackReason::Elevated,
            ..
        }
    )));

    for _ in 0..5 {
        frames.send(speech_frame()).await.unwrap();
    }
    for _ in 0..12 {
        frames.send(silence_frame()).await.unwrap();
    }
    let evs = collect(
        &mut handle,
        |e| matches!(e, EngineEvent::Transcript(TranscriptEvent::Final(_))),
        Duration::from_secs(2),
    )
    .await;
    assert!(evs
        .iter()
        .any(|e| matches!(e, EngineEvent::Transcript(TranscriptEvent::Final(t)) if t.starts_with('f'))));
    assert!(log.typed.lock().unwrap().is_empty(), "fallback must not type");

    handle.send(EngineCommand::Stop).await;
    collect(
        &mut handle,
        |e| matches!(e, EngineEvent::State(EngineState::Idle)),
        Duration::from_secs(3),
    )
    .await;
    // Probe still says Elevated → transfer refused, text kept.
    handle.send(EngineCommand::TransferToTarget).await;
    let evs = collect(
        &mut handle,
        |e| matches!(e, EngineEvent::Error(_)),
        Duration::from_secs(1),
    )
    .await;
    assert!(evs
        .iter()
        .any(|e| matches!(e, EngineEvent::Error(m) if m.contains("Elevated"))));
    handle.shutdown().await;
}

#[tokio::test]
async fn injection_failure_switches_to_fallback_keeping_text() {
    let Rig { mut handle, frames, .. } = rig(TargetStatus::Unknown, false);
    handle.send(EngineCommand::GrantConsent("fake".into())).await;
    handle.send(EngineCommand::Start(Box::new(start_cfg()))).await;
    collect(
        &mut handle,
        |e| matches!(e, EngineEvent::State(EngineState::Listening)),
        Duration::from_secs(1),
    )
    .await;
    for _ in 0..5 {
        frames.send(speech_frame()).await.unwrap();
    }
    for _ in 0..12 {
        frames.send(silence_frame()).await.unwrap();
    }
    let evs = collect(
        &mut handle,
        |e| matches!(e, EngineEvent::FallbackRequired { .. }),
        Duration::from_secs(2),
    )
    .await;
    assert!(evs.iter().any(|e| matches!(
        e,
        EngineEvent::FallbackRequired { reason: FallbackReason::InjectionFailed(_), carried_text } if carried_text.starts_with('f')
    )));
    handle.shutdown().await;
}

/// A provider whose stream says the stop phrase as its first final.
struct StopPhraseProvider;
#[async_trait::async_trait]
impl Provider for StopPhraseProvider {
    fn id(&self) -> ProviderId {
        ProviderId("fake".into())
    }
    fn display_name(&self) -> &'static str {
        "Cmd"
    }
    fn capabilities(&self) -> Capabilities {
        Capabilities {
            streaming: true,
            ..Default::default()
        }
    }
    async fn transcribe(&self, _: AudioClip, _: &SessionConfig) -> Result<Transcript, SttError> {
        Err(SttError::Unsupported)
    }
    async fn stream(&self, _: &SessionConfig) -> Result<Box<dyn StreamingSession>, SttError> {
        let (tx, rx) = mpsc::channel(8);
        tx.send(TranscriptEvent::Final("Diktat Stopp".into())).await.unwrap();
        Ok(Box::new(FakeSession { pushed: 0, tx, rx }))
    }
}

/// An engine with [`StopPhraseProvider`]; every opened microphone stays
/// open (its sender is kept).
fn stop_phrase_engine(log: &SinkLog) -> EngineHandle {
    let mut reg = ProviderRegistry::new();
    reg.register(Box::new(StopPhraseProvider));
    let kept: Arc<StdMutex<Vec<mpsc::Sender<AudioFrame>>>> = Arc::default();
    let opener: CaptureOpener = Box::new(move |_| {
        let (tx, rx) = mpsc::channel(8);
        kept.lock().unwrap().push(tx);
        Ok(Box::new(FakeCapture { rx }) as Box<dyn Capture>)
    });
    Engine::spawn_with(
        reg,
        Box::new(FakeSink {
            status: TargetStatus::Unknown,
            typing_ok: true,
            log: log.clone(),
        }),
        opener,
    )
}

#[tokio::test]
async fn spoken_stop_command_ends_session() {
    let log = SinkLog::default();
    let mut handle = stop_phrase_engine(&log);
    // With the start and stop commands on: the start word can bring the
    // dictation back, so the spoken stop counts.
    let takes = |w| vec![word(w, 1.0, 1.0), word(w, 0.9, 0.7), word(w, 1.12, 1.3)];
    let commands = ikk_wake::VoiceCommands::train(&takes(START_WORD), &takes(STOP_WORD)).unwrap();
    handle
        .send(EngineCommand::SetVoiceCommands(Some(Box::new(VoiceSetup {
            commands,
            start: start_cfg(),
        }))))
        .await;
    handle.send(EngineCommand::Start(Box::new(start_cfg()))).await;
    let evs = collect(
        &mut handle,
        |e| matches!(e, EngineEvent::State(EngineState::Idle)),
        Duration::from_secs(3),
    )
    .await;
    assert!(evs
        .iter()
        .any(|e| matches!(e, EngineEvent::Command(Intent::StopDictation))));
    assert!(evs
        .iter()
        .any(|e| matches!(e, EngineEvent::State(EngineState::Listening))));
    assert!(
        log.typed.lock().unwrap().iter().all(|t| !t.contains("Stopp")),
        "command text must not be typed"
    );
    handle.shutdown().await;
}

#[tokio::test]
async fn spoken_stop_is_text_without_the_start_and_stop_commands() {
    let log = SinkLog::default();
    let mut handle = stop_phrase_engine(&log);
    handle.send(EngineCommand::Start(Box::new(start_cfg()))).await;
    let evs = collect(
        &mut handle,
        |e| matches!(e, EngineEvent::State(EngineState::Idle)),
        Duration::from_millis(800),
    )
    .await;
    assert!(
        !evs.iter().any(|e| matches!(
            e,
            EngineEvent::Command(Intent::StopDictation) | EngineEvent::State(EngineState::Idle)
        )),
        "nothing may stop the dictation: {evs:?}"
    );
    assert!(
        log.typed.lock().unwrap().iter().any(|t| t.contains("Stopp")),
        "the words are text"
    );
    handle.shutdown().await;
}

#[tokio::test]
async fn spoken_signs_join_without_stray_spaces() {
    // Provider that emits the command phrase as a final.
    struct CmdProvider;
    #[async_trait::async_trait]
    impl Provider for CmdProvider {
        fn id(&self) -> ProviderId {
            ProviderId("fake".into())
        }
        fn display_name(&self) -> &'static str {
            "Cmd"
        }
        fn capabilities(&self) -> Capabilities {
            Capabilities {
                streaming: true,
                ..Default::default()
            }
        }
        async fn transcribe(&self, _: AudioClip, _: &SessionConfig) -> Result<Transcript, SttError> {
            Err(SttError::Unsupported)
        }
        async fn stream(&self, _: &SessionConfig) -> Result<Box<dyn StreamingSession>, SttError> {
            let (tx, rx) = mpsc::channel(16);
            for piece in [
                "hallo welt",
                "Punkt",
                "Neue Zeile",
                "weiter geht es",
                "Zitat",
                "kommt gut",
                "Zitat Ende",
                "und ging",
            ] {
                tx.send(TranscriptEvent::Final(piece.into())).await.unwrap();
            }
            Ok(Box::new(FakeSession { pushed: 0, tx, rx }))
        }
    }
    let mut reg = ProviderRegistry::new();
    reg.register(Box::new(CmdProvider));
    let log = SinkLog::default();
    let (_ftx, frx) = mpsc::channel(8);
    let frx = Arc::new(StdMutex::new(Some(frx)));
    let opener: CaptureOpener = Box::new(move |_| {
        Ok(Box::new(FakeCapture {
            rx: frx.lock().unwrap().take().unwrap(),
        }) as Box<dyn Capture>)
    });
    let mut handle = Engine::spawn_with(
        reg,
        Box::new(FakeSink {
            status: TargetStatus::Unknown,
            typing_ok: true,
            log: log.clone(),
        }),
        opener,
    );
    handle.send(EngineCommand::Start(Box::new(start_cfg()))).await;
    // The pieces are in the session's queue from the start; give them
    // time to be typed, then end the dictation.
    tokio::time::sleep(Duration::from_millis(400)).await;
    handle.send(EngineCommand::Stop).await;
    let evs = collect(
        &mut handle,
        |e| matches!(e, EngineEvent::State(EngineState::Idle)),
        Duration::from_secs(3),
    )
    .await;
    let _ = evs;
    // No space before the full stop, none at the start of the new line,
    // none inside the quotation marks; one after the closing mark.
    assert_eq!(
        log.typed.lock().unwrap().concat(),
        // ("tail" is what the test recogniser says when the session ends.)
        "hallo welt.\nWeiter geht es “kommt gut” und ging tail"
    );
    handle.shutdown().await;
}

// ---------- offline voice commands ----------

/// Synthetic word: voiced sounds (pitch, formant 1, formant 2, seconds).
fn word(sounds: &[(f32, f32, f32, f32)], speed: f32, gain: f32) -> Vec<f32> {
    let sr = 16_000f32;
    let mut out = Vec::new();
    let mut phase = 0f32;
    for &(f0, f1, f2, dur) in sounds {
        let n = (dur * speed * sr) as usize;
        for i in 0..n {
            let env = (std::f32::consts::PI * i as f32 / n as f32).sin().max(0.0);
            phase += f0 / sr;
            let mut v = 0f32;
            for h in 1..40 {
                let fh = f0 * h as f32;
                if fh > 7000.0 {
                    break;
                }
                let w = 1.0 / (1.0 + ((fh - f1) / 90.0).powi(2)) + 0.6 / (1.0 + ((fh - f2) / 120.0).powi(2));
                v += w * (2.0 * std::f32::consts::PI * h as f32 * phase).sin();
            }
            out.push(gain * 0.1 * env * v);
        }
    }
    out
}

const START_WORD: &[(f32, f32, f32, f32)] = &[
    (120.0, 300.0, 2300.0, 0.18),
    (130.0, 700.0, 1200.0, 0.22),
    (110.0, 500.0, 1800.0, 0.15),
];
const STOP_WORD: &[(f32, f32, f32, f32)] = &[
    (150.0, 600.0, 1000.0, 0.12),
    (140.0, 350.0, 900.0, 0.25),
    (160.0, 750.0, 1700.0, 0.12),
];

/// Microphone the test speaks into; every open gets a fresh stream.
type Mic = Arc<StdMutex<Option<mpsc::Sender<AudioFrame>>>>;

async fn say(mic: &Mic, samples: &[f32]) {
    let tx = mic.lock().unwrap().clone().expect("microphone open");
    let mut padded = vec![0.0005f32; 16_000];
    padded.extend_from_slice(samples);
    // Two seconds of room after the word (the command segmenter waits
    // 0.8 s of pause plus the detector's hangover).
    padded.extend(std::iter::repeat_n(0.0005f32, 32_000));
    for chunk in padded.chunks(1600) {
        let _ = tx
            .send(AudioFrame {
                samples: chunk.to_vec(),
                sample_rate_hz: 16_000,
                offset: Duration::ZERO,
                speech: None,
            })
            .await;
    }
}

#[tokio::test]
async fn voice_commands_start_and_stop_dictation() {
    let mut reg = ProviderRegistry::new();
    reg.register(Box::new(FakeProvider));
    let mic: Mic = Arc::new(StdMutex::new(None));
    let opener_mic = mic.clone();
    let opener: CaptureOpener = Box::new(move |_cfg| {
        let (tx, rx) = mpsc::channel(512);
        *opener_mic.lock().unwrap() = Some(tx);
        Ok(Box::new(FakeCapture { rx }) as Box<dyn Capture>)
    });
    let sink = FakeSink {
        status: TargetStatus::Injectable(AccessLevel::BasicTyping),
        typing_ok: true,
        log: SinkLog::default(),
    };
    let mut handle = Engine::spawn_with(reg, Box::new(sink), opener);
    let takes = |w| vec![word(w, 1.0, 1.0), word(w, 0.9, 0.7), word(w, 1.12, 1.3)];
    let commands = ikk_wake::VoiceCommands::train(&takes(START_WORD), &takes(STOP_WORD)).unwrap();
    handle.send(EngineCommand::GrantConsent("fake".into())).await;
    handle
        .send(EngineCommand::SetVoiceCommands(Some(Box::new(VoiceSetup {
            commands,
            start: start_cfg(),
        }))))
        .await;
    let ev = collect(
        &mut handle,
        |e| matches!(e, EngineEvent::VoiceStandby(true)),
        Duration::from_secs(3),
    )
    .await;
    assert!(
        ev.iter().any(|e| matches!(e, EngineEvent::VoiceStandby(true))),
        "standby: {ev:?}"
    );

    say(&mic, &word(START_WORD, 1.05, 0.8)).await;
    let ev = collect(
        &mut handle,
        |e| matches!(e, EngineEvent::State(EngineState::Listening)),
        Duration::from_secs(5),
    )
    .await;
    assert!(
        ev.iter()
            .any(|e| matches!(e, EngineEvent::VoiceCommand(ikk_wake::Command::Start))),
        "start word: {ev:?}"
    );
    assert!(ev
        .iter()
        .any(|e| matches!(e, EngineEvent::State(EngineState::Listening))));
    // Buttons go straight from waiting to dictating: "standby off" only
    // after "listening".
    assert!(
        !ev.iter().any(|e| matches!(e, EngineEvent::VoiceStandby(false))),
        "standby off before listening: {ev:?}"
    );

    say(&mic, &word(STOP_WORD, 0.95, 1.2)).await;
    let ev = collect(
        &mut handle,
        |e| matches!(e, EngineEvent::State(EngineState::Idle)),
        Duration::from_secs(10),
    )
    .await;
    assert!(
        ev.iter()
            .any(|e| matches!(e, EngineEvent::VoiceCommand(ikk_wake::Command::Stop))),
        "stop word: {ev:?}"
    );
    // And straight back from dictating to waiting: "standby on" before "idle".
    let pos = |f: fn(&EngineEvent) -> bool| ev.iter().position(f);
    let standby_on = pos(|e| matches!(e, EngineEvent::VoiceStandby(true))).expect("back to standby");
    let idle = pos(|e| matches!(e, EngineEvent::State(EngineState::Idle))).expect("idle");
    assert!(standby_on < idle, "standby on after idle: {ev:?}");
}

/// Provider that records the microphone itself (like Windows' recognizer).
struct OwnMicProvider;

struct SilentSession {
    rx: mpsc::Receiver<TranscriptEvent>,
    _tx: mpsc::Sender<TranscriptEvent>,
}

#[async_trait::async_trait]
impl StreamingSession for SilentSession {
    async fn push(&mut self, _f: AudioFrame) -> Result<(), SttError> {
        Ok(())
    }
    async fn cut_segment(&mut self) -> Result<(), SttError> {
        Ok(())
    }
    async fn finish(&mut self) -> Result<(), SttError> {
        let _ = self._tx.send(TranscriptEvent::Closed).await;
        Ok(())
    }
    fn events(&mut self) -> &mut mpsc::Receiver<TranscriptEvent> {
        &mut self.rx
    }
}

#[async_trait::async_trait]
impl Provider for OwnMicProvider {
    fn id(&self) -> ProviderId {
        ProviderId("fake".into())
    }
    fn display_name(&self) -> &'static str {
        "Own mic"
    }
    fn capabilities(&self) -> Capabilities {
        Capabilities {
            streaming: true,
            interim: true,
            requires_network: true,
            own_audio: true,
            timed_words: false,
            ..Default::default()
        }
    }
    async fn transcribe(&self, _: AudioClip, _: &SessionConfig) -> Result<Transcript, SttError> {
        Err(SttError::Unsupported)
    }
    async fn stream(&self, _: &SessionConfig) -> Result<Box<dyn StreamingSession>, SttError> {
        let (tx, rx) = mpsc::channel(8);
        Ok(Box::new(SilentSession { rx, _tx: tx }))
    }
}

#[tokio::test]
async fn stop_word_works_with_providers_that_own_the_microphone() {
    let mut reg = ProviderRegistry::new();
    reg.register(Box::new(OwnMicProvider));
    let mic: Mic = Arc::new(StdMutex::new(None));
    let opens = Arc::new(StdMutex::new(0usize));
    let (opener_mic, opener_opens) = (mic.clone(), opens.clone());
    let opener: CaptureOpener = Box::new(move |_cfg| {
        let (tx, rx) = mpsc::channel(512);
        *opener_mic.lock().unwrap() = Some(tx);
        *opener_opens.lock().unwrap() += 1;
        Ok(Box::new(FakeCapture { rx }) as Box<dyn Capture>)
    });
    let sink = FakeSink {
        status: TargetStatus::Injectable(AccessLevel::BasicTyping),
        typing_ok: true,
        log: SinkLog::default(),
    };
    let mut handle = Engine::spawn_with(reg, Box::new(sink), opener);
    let takes = |w| vec![word(w, 1.0, 1.0), word(w, 0.9, 0.7), word(w, 1.12, 1.3)];
    let commands = ikk_wake::VoiceCommands::train(&takes(START_WORD), &takes(STOP_WORD)).unwrap();
    handle.send(EngineCommand::GrantConsent("fake".into())).await;
    handle
        .send(EngineCommand::SetVoiceCommands(Some(Box::new(VoiceSetup {
            commands,
            start: start_cfg(),
        }))))
        .await;
    collect(
        &mut handle,
        |e| matches!(e, EngineEvent::VoiceStandby(true)),
        Duration::from_secs(3),
    )
    .await;

    say(&mic, &word(START_WORD, 1.0, 1.0)).await;
    let ev = collect(
        &mut handle,
        |e| matches!(e, EngineEvent::State(EngineState::Listening)),
        Duration::from_secs(5),
    )
    .await;
    assert!(
        ev.iter()
            .any(|e| matches!(e, EngineEvent::State(EngineState::Listening))),
        "{ev:?}"
    );
    // The listener stayed open: no second microphone stream was needed.
    assert!(
        !ev.iter().any(|e| matches!(e, EngineEvent::VoiceStandby(false))),
        "{ev:?}"
    );

    say(&mic, &word(STOP_WORD, 1.0, 1.0)).await;
    let ev = collect(
        &mut handle,
        |e| matches!(e, EngineEvent::State(EngineState::Idle)),
        Duration::from_secs(10),
    )
    .await;
    assert!(
        ev.iter()
            .any(|e| matches!(e, EngineEvent::VoiceCommand(ikk_wake::Command::Stop))),
        "stop word: {ev:?}"
    );
    assert!(ev.iter().any(|e| matches!(e, EngineEvent::State(EngineState::Idle))));
    assert_eq!(*opens.lock().unwrap(), 1, "one listener for the whole cycle");
}

#[tokio::test]
async fn settings_change_keeps_the_start_word_listener() {
    let mut reg = ProviderRegistry::new();
    reg.register(Box::new(FakeProvider));
    let mic: Mic = Arc::new(StdMutex::new(None));
    let opens = Arc::new(StdMutex::new(0usize));
    let (opener_mic, opener_opens) = (mic.clone(), opens.clone());
    let opener: CaptureOpener = Box::new(move |_cfg| {
        let (tx, rx) = mpsc::channel(512);
        *opener_mic.lock().unwrap() = Some(tx);
        *opener_opens.lock().unwrap() += 1;
        Ok(Box::new(FakeCapture { rx }) as Box<dyn Capture>)
    });
    let sink = FakeSink {
        status: TargetStatus::Injectable(AccessLevel::BasicTyping),
        typing_ok: true,
        log: SinkLog::default(),
    };
    let mut handle = Engine::spawn_with(reg, Box::new(sink), opener);
    let takes = |w| vec![word(w, 1.0, 1.0), word(w, 0.9, 0.7), word(w, 1.12, 1.3)];
    let commands = ikk_wake::VoiceCommands::train(&takes(START_WORD), &takes(STOP_WORD)).unwrap();
    handle.send(EngineCommand::GrantConsent("fake".into())).await;
    handle
        .send(EngineCommand::SetVoiceCommands(Some(Box::new(VoiceSetup {
            commands: commands.clone(),
            start: start_cfg(),
        }))))
        .await;
    collect(
        &mut handle,
        |e| matches!(e, EngineEvent::VoiceStandby(true)),
        Duration::from_secs(3),
    )
    .await;

    // Another language (or provider): same microphone settings.
    let mut changed = start_cfg();
    changed.session.language = "gsw".into();
    handle
        .send(EngineCommand::SetVoiceCommands(Some(Box::new(VoiceSetup {
            commands,
            start: changed,
        }))))
        .await;
    say(&mic, &word(START_WORD, 1.05, 0.8)).await;
    let ev = collect(
        &mut handle,
        |e| matches!(e, EngineEvent::State(EngineState::Listening)),
        Duration::from_secs(5),
    )
    .await;
    assert!(
        ev.iter()
            .any(|e| matches!(e, EngineEvent::State(EngineState::Listening))),
        "start word after a settings change: {ev:?}"
    );
    assert!(
        !ev.iter().any(|e| matches!(e, EngineEvent::VoiceStandby(false))),
        "listener closed: {ev:?}"
    );
}

/// Corrector that writes everything in capitals (so a correction is easy
/// to spot) and remembers what it was asked.
struct ShoutingCorrector {
    asked: Arc<StdMutex<Vec<String>>>,
}

#[async_trait::async_trait]
impl ikk_stt::TextCorrector for ShoutingCorrector {
    fn id(&self) -> &'static str {
        "shout"
    }
    fn display_name(&self) -> &'static str {
        "Shout"
    }
    async fn correct(
        &self,
        text: &str,
        _language: &str,
        _credential: Option<&str>,
    ) -> Result<Option<String>, SttError> {
        self.asked.lock().unwrap().push(text.to_string());
        let up = text.to_uppercase();
        Ok((up != text).then_some(up))
    }
}

#[tokio::test]
async fn live_correction_asks_consent_then_corrects_typed_text_in_place() {
    let mut reg = ProviderRegistry::new();
    reg.register(Box::new(FakeProvider));
    let asked = Arc::new(StdMutex::new(Vec::new()));
    reg.set_corrector(Arc::new(ShoutingCorrector { asked: asked.clone() }));
    let mic: Mic = Arc::new(StdMutex::new(None));
    let opener_mic = mic.clone();
    let opener: CaptureOpener = Box::new(move |_cfg| {
        let (tx, rx) = mpsc::channel(512);
        *opener_mic.lock().unwrap() = Some(tx);
        Ok(Box::new(FakeCapture { rx }) as Box<dyn Capture>)
    });
    let log = SinkLog::default();
    let sink = FakeSink {
        status: TargetStatus::Injectable(AccessLevel::BasicTyping),
        typing_ok: true,
        log: SinkLog {
            typed: log.typed.clone(),
        },
    };
    let mut handle = Engine::spawn_with(reg, Box::new(sink), opener);
    handle.send(EngineCommand::GrantConsent("fake".into())).await;
    // The checker needs the user's own account; without it nothing is sent.
    handle
        .send(EngineCommand::SetCredential(
            ProviderId("shout".into()),
            Secret::new("me@example.ch:key"),
        ))
        .await;
    let mut cfg = start_cfg();
    cfg.correction = true;
    cfg.correction_rewrites = true;
    handle.send(EngineCommand::Start(Box::new(cfg))).await;
    collect(
        &mut handle,
        |e| matches!(e, EngineEvent::State(EngineState::Listening)),
        Duration::from_secs(2),
    )
    .await;

    // First final: typed as it came, and the checker's consent is asked.
    let tx = mic.lock().unwrap().clone();
    if let Some(tx) = tx {
        tx.send(speech_frame()).await.unwrap();
    }
    collect(
        &mut handle,
        |e| matches!(e, EngineEvent::Transcript(TranscriptEvent::Interim(_))),
        Duration::from_secs(2),
    )
    .await;
    handle.send(EngineCommand::CutSegment).await;
    let ev = collect(
        &mut handle,
        |e| matches!(e, EngineEvent::ConsentRequired(_)),
        Duration::from_secs(2),
    )
    .await;
    assert!(
        ev.iter()
            .any(|e| matches!(e, EngineEvent::ConsentRequired(r) if r.id == "shout")),
        "{ev:?}"
    );
    assert!(asked.lock().unwrap().is_empty(), "text sent before consent");

    // Consent given: the next final triggers a correction of everything so far.
    handle.send(EngineCommand::GrantConsent("shout".into())).await;
    let tx = mic.lock().unwrap().clone();
    if let Some(tx) = tx {
        tx.send(speech_frame()).await.unwrap();
    }
    collect(
        &mut handle,
        |e| matches!(e, EngineEvent::Transcript(TranscriptEvent::Interim(_))),
        Duration::from_secs(2),
    )
    .await;
    handle.send(EngineCommand::CutSegment).await;
    let ev = collect(
        &mut handle,
        |e| matches!(e, EngineEvent::Transcript(TranscriptEvent::Replace(_))),
        Duration::from_secs(3),
    )
    .await;
    let replaced = ev.iter().find_map(|e| match e {
        EngineEvent::Transcript(TranscriptEvent::Replace(t)) => Some(t.clone()),
        _ => None,
    });
    assert_eq!(replaced.as_deref(), Some("F1 F2"), "{ev:?}");
    assert_eq!(asked.lock().unwrap().as_slice(), ["f1 f2"]);
    // The field was brought to the corrected text.
    let typed = log.typed.lock().unwrap().join("|");
    assert!(typed.contains("F1 F2") || typed.ends_with("F2"), "{typed}");
}

/// Chunked batch as the provider sees it: quick finals per chunk, then the
/// whole thought once more, which replaces them.
struct RefineProvider;
struct RefineSession {
    cuts: usize,
    tx: mpsc::Sender<TranscriptEvent>,
    rx: mpsc::Receiver<TranscriptEvent>,
}

#[async_trait::async_trait]
impl StreamingSession for RefineSession {
    async fn push(&mut self, _f: AudioFrame) -> Result<(), SttError> {
        Ok(())
    }
    async fn cut_segment(&mut self) -> Result<(), SttError> {
        self.cuts += 1;
        let _ = self
            .tx
            .send(TranscriptEvent::Final(format!("quick{}", self.cuts)))
            .await;
        if self.cuts == 2 {
            let _ = self
                .tx
                .send(TranscriptEvent::Refined {
                    segments: 2,
                    text: "the whole thought".into(),
                })
                .await;
        }
        Ok(())
    }
    async fn finish(&mut self) -> Result<(), SttError> {
        // Stopped mid-thought: the last chunk and the whole thought come
        // only now, in this order.
        if self.cuts == 1 {
            let _ = self.tx.send(TranscriptEvent::Final("quick2".into())).await;
            let _ = self
                .tx
                .send(TranscriptEvent::Refined {
                    segments: 2,
                    text: "the whole thought at stop".into(),
                })
                .await;
        }
        let _ = self.tx.send(TranscriptEvent::Closed).await;
        Ok(())
    }
    fn events(&mut self) -> &mut mpsc::Receiver<TranscriptEvent> {
        &mut self.rx
    }
}

#[async_trait::async_trait]
impl Provider for RefineProvider {
    fn id(&self) -> ProviderId {
        ProviderId("fake".into())
    }
    fn display_name(&self) -> &'static str {
        "Refine"
    }
    fn capabilities(&self) -> Capabilities {
        Capabilities {
            streaming: true,
            requires_network: true,
            ..Default::default()
        }
    }
    async fn transcribe(&self, _: AudioClip, _: &SessionConfig) -> Result<Transcript, SttError> {
        Err(SttError::Unsupported)
    }
    async fn stream(&self, _: &SessionConfig) -> Result<Box<dyn StreamingSession>, SttError> {
        let (tx, rx) = mpsc::channel(64);
        Ok(Box::new(RefineSession { cuts: 0, tx, rx }))
    }
}

#[tokio::test]
async fn live_correction_without_rewriting_only_suggests() {
    let mut reg = ProviderRegistry::new();
    reg.register(Box::new(FakeProvider));
    let asked = Arc::new(StdMutex::new(Vec::new()));
    reg.set_corrector(Arc::new(ShoutingCorrector { asked: asked.clone() }));
    let mic: Mic = Arc::new(StdMutex::new(None));
    let opener_mic = mic.clone();
    let opener: CaptureOpener = Box::new(move |_cfg| {
        let (tx, rx) = mpsc::channel(512);
        *opener_mic.lock().unwrap() = Some(tx);
        Ok(Box::new(FakeCapture { rx }) as Box<dyn Capture>)
    });
    let log = SinkLog::default();
    let sink = FakeSink {
        status: TargetStatus::Injectable(AccessLevel::BasicTyping),
        typing_ok: true,
        log: SinkLog {
            typed: log.typed.clone(),
        },
    };
    let mut handle = Engine::spawn_with(reg, Box::new(sink), opener);
    handle.send(EngineCommand::GrantConsent("fake".into())).await;
    // The checker needs the user's own account; without it nothing is sent.
    handle
        .send(EngineCommand::SetCredential(
            ProviderId("shout".into()),
            Secret::new("me@example.ch:key"),
        ))
        .await;
    let mut cfg = start_cfg();
    cfg.correction = true;
    cfg.correction_rewrites = false;
    handle.send(EngineCommand::Start(Box::new(cfg))).await;
    collect(
        &mut handle,
        |e| matches!(e, EngineEvent::State(EngineState::Listening)),
        Duration::from_secs(2),
    )
    .await;

    // First final: typed as it came, and the checker's consent is asked.
    let tx = mic.lock().unwrap().clone();
    if let Some(tx) = tx {
        tx.send(speech_frame()).await.unwrap();
    }
    collect(
        &mut handle,
        |e| matches!(e, EngineEvent::Transcript(TranscriptEvent::Interim(_))),
        Duration::from_secs(2),
    )
    .await;
    handle.send(EngineCommand::CutSegment).await;
    let ev = collect(
        &mut handle,
        |e| matches!(e, EngineEvent::ConsentRequired(_)),
        Duration::from_secs(2),
    )
    .await;
    assert!(
        ev.iter()
            .any(|e| matches!(e, EngineEvent::ConsentRequired(r) if r.id == "shout")),
        "{ev:?}"
    );
    assert!(asked.lock().unwrap().is_empty(), "text sent before consent");

    // Consent given: the next final triggers a correction of everything so far.
    handle.send(EngineCommand::GrantConsent("shout".into())).await;
    let tx = mic.lock().unwrap().clone();
    if let Some(tx) = tx {
        tx.send(speech_frame()).await.unwrap();
    }
    collect(
        &mut handle,
        |e| matches!(e, EngineEvent::Transcript(TranscriptEvent::Interim(_))),
        Duration::from_secs(2),
    )
    .await;
    handle.send(EngineCommand::CutSegment).await;
    let ev = collect(
        &mut handle,
        |e| matches!(e, EngineEvent::Suggestion(_)),
        Duration::from_secs(3),
    )
    .await;
    let replaced = ev.iter().find_map(|e| match e {
        EngineEvent::Suggestion(t) => Some(t.clone()),
        _ => None,
    });
    assert_eq!(replaced.as_deref(), Some("F1 F2"), "{ev:?}");
    assert_eq!(asked.lock().unwrap().as_slice(), ["f1 f2"]);
    // Nothing was typed over: no Replace event, the field keeps the raw text.
    assert!(
        !ev.iter()
            .any(|e| matches!(e, EngineEvent::Transcript(TranscriptEvent::Replace(_)))),
        "{ev:?}"
    );
    let typed = log.typed.lock().unwrap().join("|");
    assert!(!typed.contains("F1 F2"), "{typed}");
}

#[tokio::test]
async fn refined_thought_replaces_the_quick_chunks_in_the_typed_text() {
    let mut reg = ProviderRegistry::new();
    reg.register(Box::new(RefineProvider));
    let mic: Mic = Arc::new(StdMutex::new(None));
    let opener_mic = mic.clone();
    let opener: CaptureOpener = Box::new(move |_cfg| {
        let (tx, rx) = mpsc::channel(512);
        *opener_mic.lock().unwrap() = Some(tx);
        Ok(Box::new(FakeCapture { rx }) as Box<dyn Capture>)
    });
    let log = SinkLog::default();
    let sink = FakeSink {
        status: TargetStatus::Injectable(AccessLevel::BasicTyping),
        typing_ok: true,
        log: SinkLog {
            typed: log.typed.clone(),
        },
    };
    let mut handle = Engine::spawn_with(reg, Box::new(sink), opener);
    handle.send(EngineCommand::GrantConsent("fake".into())).await;
    handle.send(EngineCommand::Start(Box::new(start_cfg()))).await;
    collect(
        &mut handle,
        |e| matches!(e, EngineEvent::State(EngineState::Listening)),
        Duration::from_secs(2),
    )
    .await;
    handle.send(EngineCommand::CutSegment).await;
    collect(
        &mut handle,
        |e| matches!(e, EngineEvent::Transcript(TranscriptEvent::Final(_))),
        Duration::from_secs(2),
    )
    .await;
    handle.send(EngineCommand::CutSegment).await;
    let ev = collect(
        &mut handle,
        |e| matches!(e, EngineEvent::Transcript(TranscriptEvent::Replace(_))),
        Duration::from_secs(3),
    )
    .await;
    let replaced = ev.iter().find_map(|e| match e {
        EngineEvent::Transcript(TranscriptEvent::Replace(t)) => Some(t.clone()),
        _ => None,
    });
    assert_eq!(replaced.as_deref(), Some("the whole thought"), "{ev:?}");
    handle.send(EngineCommand::Stop).await;
    collect(
        &mut handle,
        |e| matches!(e, EngineEvent::State(EngineState::Idle)),
        Duration::from_secs(3),
    )
    .await;
    let typed = log.typed.lock().unwrap().concat();
    assert!(typed.ends_with("the whole thought"), "typed: {typed:?}");
}

#[tokio::test]
async fn refined_thought_arriving_at_stop_still_replaces_the_typed_text() {
    let mut reg = ProviderRegistry::new();
    reg.register(Box::new(RefineProvider));
    let mic: Mic = Arc::new(StdMutex::new(None));
    let opener_mic = mic.clone();
    let opener: CaptureOpener = Box::new(move |_cfg| {
        let (tx, rx) = mpsc::channel(512);
        *opener_mic.lock().unwrap() = Some(tx);
        Ok(Box::new(FakeCapture { rx }) as Box<dyn Capture>)
    });
    let log = SinkLog::default();
    let sink = FakeSink {
        status: TargetStatus::Injectable(AccessLevel::BasicTyping),
        typing_ok: true,
        log: SinkLog {
            typed: log.typed.clone(),
        },
    };
    let mut handle = Engine::spawn_with(reg, Box::new(sink), opener);
    handle.send(EngineCommand::GrantConsent("fake".into())).await;
    handle.send(EngineCommand::Start(Box::new(start_cfg()))).await;
    collect(
        &mut handle,
        |e| matches!(e, EngineEvent::State(EngineState::Listening)),
        Duration::from_secs(2),
    )
    .await;
    // One quick chunk typed, then Stop before the thought ended.
    handle.send(EngineCommand::CutSegment).await;
    collect(
        &mut handle,
        |e| matches!(e, EngineEvent::Transcript(TranscriptEvent::Final(_))),
        Duration::from_secs(2),
    )
    .await;
    handle.send(EngineCommand::Stop).await;
    let ev = collect(
        &mut handle,
        |e| matches!(e, EngineEvent::State(EngineState::Idle)),
        Duration::from_secs(5),
    )
    .await;
    let replaced = ev.iter().find_map(|e| match e {
        EngineEvent::Transcript(TranscriptEvent::Replace(t)) => Some(t.clone()),
        _ => None,
    });
    assert_eq!(replaced.as_deref(), Some("the whole thought at stop"), "{ev:?}");
    let typed = log.typed.lock().unwrap().concat();
    assert!(typed.ends_with("the whole thought at stop"), "typed: {typed:?}");
}

#[test]
fn the_place_decides_the_first_letter_of_a_replacement() {
    use super::{sentence_start, shape_correction, shape_replacement};
    // What stands in front of the range.
    assert_eq!(sentence_start("d. "), Some(true));
    assert_eq!(sentence_start("?” "), Some(true));
    assert_eq!(sentence_start("x\n"), Some(true));
    assert_eq!(sentence_start("as "), Some(false));
    assert_eq!(sentence_start("t, "), Some(false));
    assert_eq!(sentence_start("   "), None);
    // At a sentence start: a capital, whatever was replaced.
    assert_eq!(shape_replacement("alte", "neue", Some(true), "deu"), "Neue");
    // Inside a sentence: an ordinary word small, even where a noun stood;
    // a noun capital, even where a small word stood.
    assert_eq!(shape_replacement("Haus", "Schnell", Some(false), "deu"), "schnell");
    assert_eq!(shape_replacement("alte", "Haus", Some(false), "deu"), "Haus");
    assert_eq!(shape_replacement("alte", "haus", Some(false), "deu"), "Haus");
    // The range's own spaces stay at both ends; none is added.
    assert_eq!(shape_replacement(" alte ", "Neue", Some(false), "deu"), " neue ");
    assert_eq!(shape_replacement("alte", " Neue ", Some(false), "deu"), "neue");
    // A corrector's answer: the same edges, a capital at a sentence start,
    // no new capital on an unchanged first word inside a sentence.
    assert_eq!(
        shape_correction(" das haus ", "das Haus", Some(true), "deu"),
        " Das Haus "
    );
    assert_eq!(shape_correction("das haus", "Das Haus", Some(false), "deu"), "das Haus");
    // Also when the piece had a wrong capital before, or the corrector
    // changed the first word; a noun keeps its capital.
    assert_eq!(shape_correction("Das haus", "Das Haus", Some(false), "deu"), "das Haus");
    assert_eq!(shape_correction("unt das", "Und das", Some(false), "deu"), "und das");
    assert_eq!(
        shape_correction("haus und hof", "Haus und Hof", Some(false), "deu"),
        "Haus und Hof"
    );
    assert_eq!(shape_correction("das haus", "Das Haus", None, "deu"), "Das Haus");
}

#[test]
fn replacement_follows_case_and_sign_of_the_replaced_text() {
    assert_eq!(super::shape_replacement("Haus", "maus", None, "deu"), "Maus");
    assert_eq!(super::shape_replacement("haus", "Maus", None, "deu"), "maus");
    assert_eq!(super::shape_replacement("Haus,", "Maus", None, "deu"), "Maus,");
    assert_eq!(
        super::shape_replacement("das alte Haus.", "das neue Haus", None, "deu"),
        "das neue Haus."
    );
    assert_eq!(super::shape_replacement("Haus", "  ", None, "deu"), "");
    assert_eq!(super::shape_replacement("das", "Korner", None, "deu"), "Korner");
    // The recogniser's sentence capital and full stop go for a short
    // replacement of a lowercase word (the word list is case-blind, so a
    // noun put in for an adjective loses its capital too; names it does
    // not know keep theirs).
    assert_eq!(super::shape_replacement("alte", "Neue.", None, "deu"), "neue");
    assert_eq!(super::shape_replacement("alte", "Haus", None, "deu"), "haus");
    assert_eq!(
        super::shape_replacement("alte Haus", "Neue Scheune.", None, "deu"),
        "neue Scheune"
    );
    assert_eq!(
        super::shape_replacement("alte", "Das grosse Haus am See", None, "deu"),
        "das grosse Haus am See"
    );
}

#[test]
fn earlier_dictations_are_kept_up_to_a_length() {
    let mut earlier = String::new();
    keep_earlier(&mut earlier, "  ", 20);
    assert_eq!(earlier, "");
    keep_earlier(&mut earlier, " Grüsse aus Zürich. ", 20);
    assert_eq!(earlier, "Grüsse aus Zürich.");
    keep_earlier(&mut earlier, "Bis bald.", 20);
    assert_eq!(earlier, "us Zürich. Bis bald.");
    assert_eq!(earlier.chars().count(), 20);
}

/// The report switch turned off acts at once (found in a test on 2026-12-29):
/// nothing more goes back, and the services end what they keep open.
#[tokio::test]
async fn turned_off_the_report_switch_stops_all_feedback_at_once() {
    let Rig { mut handle, .. } = rig(TargetStatus::Injectable(AccessLevel::BasicTyping), true);
    let ended = FEEDBACK_ENDED.load(std::sync::atomic::Ordering::SeqCst);
    handle.send(EngineCommand::SetReport(false)).await;
    handle
        .send(EngineCommand::Feedback(Feedback {
            segments: vec!["seg_1".into()],
            text: "eins".into(),
            store: true,
            replacements: Vec::new(),
        }))
        .await;
    let evs = collect(
        &mut handle,
        |e| matches!(e, EngineEvent::FeedbackResult { .. }),
        Duration::from_secs(2),
    )
    .await;
    let Some(EngineEvent::FeedbackResult { ok, message, .. }) = evs.last() else {
        panic!("{evs:?}")
    };
    assert!(!ok);
    assert!(message.contains("switch is off"), "{message}");
    assert!(FEEDBACK_ENDED.load(std::sync::atomic::Ordering::SeqCst) > ended);
    handle.shutdown().await;
}

/// Found in a test on 2026-12-29: a whole sentence said again over a few
/// words inside a sentence went in with its full stop.
#[test]
fn a_sentence_said_again_inside_a_sentence_goes_in_without_its_full_stop() {
    let said = "Sehr gerne nochmal etwas super gerne probieren.";
    assert_eq!(
        shape_replacement(" gerne noch mal ", said, Some(false), "deu"),
        " sehr gerne nochmal etwas super gerne probieren "
    );
    assert_eq!(
        shape_replacement(" gerne noch mal ", said, None, "deu"),
        " sehr gerne nochmal etwas super gerne probieren "
    );
    // Words in front of a full stop: one full stop.
    assert_eq!(
        shape_replacement(" wirklich", "Überhaupt so.", Some(false), "deu"),
        " überhaupt so"
    );
    // A replaced text that ended a sentence keeps its sign.
    assert_eq!(
        shape_replacement("probieren.", "versuchen", Some(false), "deu"),
        "versuchen."
    );
}
