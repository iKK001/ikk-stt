//! Speech or background: how surely a block holds a voice.
//!
//! The measure comes from the speech model of `nnnoiseless`, run for its
//! probability only; the audio is left as it is. The model works on 48 kHz
//! frames of 480 samples in i16-range amplitudes, the pipeline runs at
//! 16 kHz in [-1, 1], so a block is upsampled and rescaled for it.

use nnnoiseless::DenoiseState;

const MODEL_FRAME: usize = nnnoiseless::FRAME_SIZE;
const MODEL_RATE: u32 = 48_000;
const I16_SCALE: f32 = i16::MAX as f32;

pub struct SpeechListener {
    state: Box<DenoiseState<'static>>,
    input_rate: u32,
    residual_48k: Vec<f32>,
    last_voice_prob: f32,
}

impl SpeechListener {
    pub fn new(input_rate: u32) -> Self {
        Self {
            state: DenoiseState::new(),
            input_rate,
            residual_48k: Vec::with_capacity(MODEL_FRAME * 2),
            last_voice_prob: 0.0,
        }
    }

    /// Speech probability (0..1): the highest over the 10 ms frames of the
    /// last block, so a word starting late in the block still counts.
    pub fn last_voice_probability(&self) -> f32 {
        self.last_voice_prob
    }

    /// Whether this input rate can be analysed (48 kHz or a divisor).
    pub fn supports_rate(&self) -> bool {
        self.factor().is_some()
    }

    fn factor(&self) -> Option<usize> {
        if self.input_rate == 0 || MODEL_RATE % self.input_rate != 0 {
            return None;
        }
        Some((MODEL_RATE / self.input_rate) as usize)
    }

    pub fn reset(&mut self) {
        self.state = DenoiseState::new();
        self.residual_48k.clear();
        self.last_voice_prob = 0.0;
    }

    /// Hear a block. A block shorter than one model frame is kept for the
    /// next call and leaves the probability as it was.
    pub fn analyse(&mut self, input: &[f32]) {
        let Some(factor) = self.factor() else {
            return;
        };
        if input.is_empty() {
            return;
        }
        if factor == 1 {
            self.residual_48k.extend_from_slice(input);
        } else {
            // Linear upsampling to the model's rate.
            for i in 0..input.len() {
                let a = input[i];
                let b = if i + 1 < input.len() { input[i + 1] } else { a };
                for k in 0..factor {
                    self.residual_48k.push(a + (b - a) * (k as f32 / factor as f32));
                }
            }
        }
        let full = self.residual_48k.len() / MODEL_FRAME;
        if full == 0 {
            return;
        }
        let mut in_frame = [0.0f32; MODEL_FRAME];
        let mut out_frame = [0.0f32; MODEL_FRAME];
        let mut prob = 0.0f32;
        for f in 0..full {
            let start = f * MODEL_FRAME;
            for (dst, &src) in in_frame.iter_mut().zip(&self.residual_48k[start..start + MODEL_FRAME]) {
                *dst = src * I16_SCALE;
            }
            prob = prob.max(self.state.process_frame(&mut out_frame, &in_frame));
        }
        self.residual_48k.drain(0..full * MODEL_FRAME);
        self.last_voice_prob = prob;
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn silence_is_not_speech() {
        let mut l = SpeechListener::new(16_000);
        assert!(l.supports_rate());
        for _ in 0..10 {
            l.analyse(&[0.0f32; 320]);
        }
        assert!(l.last_voice_probability() < 0.5);
    }

    #[test]
    fn unsupported_rate_is_left_alone() {
        let mut l = SpeechListener::new(44_100);
        assert!(!l.supports_rate());
        l.analyse(&[0.1f32; 1024]);
        assert_eq!(l.last_voice_probability(), 0.0);
    }

    #[test]
    fn a_short_block_waits_for_the_next() {
        let mut l = SpeechListener::new(16_000);
        l.analyse(&[0.0f32; 64]);
        assert_eq!(l.residual_48k.len(), 192);
    }
}
