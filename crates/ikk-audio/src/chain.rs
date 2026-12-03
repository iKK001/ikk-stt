//! Capture processing chain: preamp → level. The one place that defines
//! the order. Pure DSP state over blocks; no I/O.
//!
//! The chain also tells speech from background per block
//! ([`CaptureChain::speech_probability`]), so the chunker finds the gaps
//! between words in a loud room while the audio itself goes out untouched.
//!
//! A program can add stages of its own ([`add_stages`]): they get the
//! values of [`ChainConfig::extra`] and run in two places, after the
//! preamp and after the level stage.

use std::borrow::Cow;
use std::sync::OnceLock;

use serde_json::{Map, Value};

use crate::agc::{AgcConfig, AgcStage};
use crate::dsp::{apply_gain, db_to_linear};
use crate::listen::SpeechListener;

/// Stages added to the chain by the program that links them.
pub trait Stages: Send {
    /// Whether these stages measure speech themselves ([`Stages::speech`]);
    /// the chain then does not listen a second time.
    fn measures_speech(&self) -> bool {
        false
    }
    /// Whether [`Stages::late`] needs the speech probability, so the chain
    /// listens even when nobody else asked for it.
    fn wants_speech(&self) -> bool {
        false
    }
    /// After the preamp, before the level stage. May give back fewer
    /// samples than it got (buffering), also none.
    fn early(&mut self, samples: Vec<f32>) -> Vec<f32>;
    /// Speech probability (0..1) of the block last given to
    /// [`Stages::early`], when the stages measured it.
    fn speech(&self) -> Option<f32> {
        None
    }
    /// After the level stage, last in the chain. `speech` is the block's
    /// speech probability when it was measured.
    fn late(&mut self, samples: &mut [f32], speech: Option<f32>);
    fn reset(&mut self);
}

/// Builds the added stages from [`ChainConfig::extra`] and the sample
/// rate; `None` when the values turn every one of them off.
pub type StagesFactory = fn(&Map<String, Value>, u32) -> Option<Box<dyn Stages>>;

static FACTORY: OnceLock<StagesFactory> = OnceLock::new();

/// Adds stages to every chain built from now on. Once per program; a
/// second call changes nothing.
pub fn add_stages(factory: StagesFactory) {
    let _ = FACTORY.set(factory);
}

#[derive(Debug, Clone)]
pub struct ChainConfig {
    /// Software gain before anything else, dB (0 = off).
    pub preamp_gain_db: f32,
    /// Measure speech per block.
    pub listen: bool,
    pub agc: bool,
    pub agc_target_dbfs: f32,
    pub sample_rate_hz: u32,
    /// Values for added stages ([`add_stages`]); unused without them.
    pub extra: Map<String, Value>,
}

impl Default for ChainConfig {
    fn default() -> Self {
        Self {
            preamp_gain_db: 0.0,
            listen: false,
            agc: false,
            agc_target_dbfs: -20.0,
            sample_rate_hz: 16_000,
            extra: Map::new(),
        }
    }
}

pub struct CaptureChain {
    preamp: f32,
    stages: Option<Box<dyn Stages>>,
    listen: Option<SpeechListener>,
    agc: Option<AgcStage>,
}

impl CaptureChain {
    pub fn new(cfg: ChainConfig) -> Self {
        let rate = cfg.sample_rate_hz.max(1);
        let stages = FACTORY.get().and_then(|make| make(&cfg.extra, rate));
        let measured = stages.as_ref().is_some_and(|s| s.measures_speech());
        let wanted = stages.as_ref().is_some_and(|s| s.wants_speech());
        Self {
            preamp: db_to_linear(cfg.preamp_gain_db),
            listen: ((cfg.listen || wanted) && !measured).then(|| SpeechListener::new(cfg.sample_rate_hz)),
            stages,
            agc: cfg.agc.then(|| {
                AgcStage::new(AgcConfig {
                    target_dbfs: cfg.agc_target_dbfs,
                    ..Default::default()
                })
            }),
        }
    }

    /// Whether anything changes the audio.
    pub fn is_active(&self) -> bool {
        (self.preamp - 1.0).abs() > 1e-6 || self.agc.is_some() || self.stages.is_some()
    }

    /// Speech probability (0..1) of the last processed block, when it was
    /// measured.
    pub fn speech_probability(&self) -> Option<f32> {
        if let Some(p) = self.stages.as_ref().and_then(|s| s.speech()) {
            return Some(p);
        }
        self.listen
            .as_ref()
            .filter(|l| l.supports_rate())
            .map(|l| l.last_voice_probability())
    }

    /// Zero-copy when nothing changes the audio.
    pub fn process<'a>(&mut self, input: &'a [f32]) -> Cow<'a, [f32]> {
        if input.is_empty() {
            return Cow::Borrowed(input);
        }
        if !self.is_active() {
            if let Some(l) = self.listen.as_mut() {
                l.analyse(input);
            }
            return Cow::Borrowed(input);
        }
        let mut owned: Vec<f32> = input.to_vec();
        apply_gain(&mut owned, self.preamp);
        if let Some(s) = self.stages.as_mut() {
            owned = s.early(owned);
            if owned.is_empty() {
                return Cow::Owned(owned);
            }
        }
        if let Some(l) = self.listen.as_mut() {
            l.analyse(&owned);
        }
        if let Some(a) = self.agc.as_mut() {
            owned = a.process(&owned);
        }
        if self.stages.is_some() {
            let speech = self.speech_probability();
            if let Some(s) = self.stages.as_mut() {
                s.late(&mut owned, speech);
            }
        }
        Cow::Owned(owned)
    }

    pub fn reset(&mut self) {
        if let Some(s) = self.stages.as_mut() {
            s.reset();
        }
        if let Some(l) = self.listen.as_mut() {
            l.reset();
        }
        if let Some(a) = self.agc.as_mut() {
            a.reset();
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::dsp::rms;

    #[test]
    fn disabled_chain_is_identity_borrow() {
        let mut chain = CaptureChain::new(ChainConfig::default());
        assert!(!chain.is_active());
        let input = vec![0.1f32, -0.2, 0.3];
        assert!(matches!(chain.process(&input), Cow::Borrowed(_)));
    }

    #[test]
    fn listening_leaves_audio_alone_but_reports_speech() {
        let mut chain = CaptureChain::new(ChainConfig {
            listen: true,
            ..Default::default()
        });
        assert!(!chain.is_active());
        assert_eq!(chain.speech_probability(), Some(0.0));
        let input = vec![0.0f32; 3200];
        assert!(matches!(chain.process(&input), Cow::Borrowed(_)));
        let p = chain.speech_probability().unwrap();
        assert!(p < 0.5, "silence is not speech: {p}");
    }

    #[test]
    fn agc_only_boosts_quiet_signal() {
        let mut chain = CaptureChain::new(ChainConfig {
            agc: true,
            ..Default::default()
        });
        let quiet = vec![0.01f32; 1600];
        let mut last = Vec::new();
        for _ in 0..50 {
            last = chain.process(&quiet).into_owned();
        }
        assert!(rms(&last) > rms(&quiet) * 2.0);
    }

    #[test]
    fn preamp_applies_gain() {
        let mut chain = CaptureChain::new(ChainConfig {
            preamp_gain_db: 6.0,
            ..Default::default()
        });
        let out = chain.process(&[0.1f32; 10]).into_owned();
        assert!((out[0] - 0.1995).abs() < 1e-3);
    }
}
