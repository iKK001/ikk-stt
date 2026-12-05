//! ElevenLabs Scribe adapter: batch over `/v1/speech-to-text`.
//! Live dictation uses the generic chunked batch session. Language is sent
//! as ISO-639-3 (`language_code`), which Scribe accepts directly.

use ikk_stt::*;
use reqwest::multipart::{Form, Part};

const URL: &str = "https://api.elevenlabs.io/v1/speech-to-text";
/// Pipeline rate: speech models work at 16 kHz internally, and a 48 kHz
/// upload is three times the data per chunk, which on a slow line delays
/// every result (tried 2026-10-30).
const RATE_HZ: u32 = 16_000;
/// Tried in this order when the settings name no model: an account
/// without the newer one gets the older. Measured 2026-12-05 on ten
/// recordings of an impaired voice (587 words, whole recordings):
/// scribe_v3 read 92 %, scribe_v2 87 %, at the same answer time
/// (0.4–1.1 s for 2–16 s of sound).
const DEFAULT_MODELS: [&str; 2] = ["scribe_v3", "scribe_v2"];

/// Scribe's `language_code` for a settings language (ISO-639-3). Scribe has
/// no code for Swiss German; its German model writes Swiss speech as
/// Standard German, like the other providers do. Empty = let Scribe detect.
fn scribe_language(iso639_3: &str) -> Option<String> {
    match iso639_3.trim() {
        "" => None,
        "gsw" => Some("deu".into()),
        other => Some(other.to_string()),
    }
}

pub struct ElevenLabs;

fn err(e: impl ToString) -> SttError {
    SttError::Provider(ErrorClass::from_message(&e.to_string()))
}

#[async_trait::async_trait]
impl Provider for ElevenLabs {
    fn id(&self) -> ProviderId {
        ProviderId("elevenlabs".into())
    }
    fn display_name(&self) -> &'static str {
        "ElevenLabs"
    }
    fn capabilities(&self) -> Capabilities {
        Capabilities {
            batch: true,
            requires_network: true,
            own_audio: false,
            timed_words: true,
            ..Default::default()
        }
    }

    async fn transcribe(&self, audio: AudioClip, cfg: &SessionConfig) -> Result<Transcript, SttError> {
        if audio.frames.is_empty() {
            return Ok(Transcript {
                text: String::new(),
                language: None,
                confidence: None,
                words: Vec::new(),
            });
        }
        let key = cfg
            .credential
            .as_ref()
            .map(|s| s.expose())
            .ok_or(SttError::MissingCredential)?;
        let wav = audio.to_wav(RATE_HZ);
        let models: Vec<String> = match &cfg.model {
            Some(m) => vec![m.clone()],
            None => DEFAULT_MODELS.iter().map(|m| m.to_string()).collect(),
        };
        let mut body = String::new();
        for (i, model) in models.iter().enumerate() {
            let mut form = Form::new()
                .text("model_id", model.clone())
                .text("tag_audio_events", "false")
                .part(
                    "file",
                    Part::bytes(wav.clone())
                        .file_name("audio.wav")
                        .mime_str("audio/wav")
                        .map_err(err)?,
                );
            if let Some(code) = scribe_language(&cfg.language) {
                form = form.text("language_code", code);
            }
            let r = crate::http::client()
                .post(URL)
                .header("xi-api-key", key)
                .multipart(form)
                .send()
                .await
                .map_err(err)?;
            let status = r.status().as_u16();
            body = r.text().await.unwrap_or_default();
            if status == 200 {
                break;
            }
            // The model is not there for this account: the next one.
            let model_refused = matches!(status, 400 | 404 | 422) && body.contains("model");
            if !(model_refused && i + 1 < models.len()) {
                return Err(SttError::Provider(ErrorClass::from_status(status, &body)));
            }
            tracing::info!(model, "model refused; trying the next");
        }
        let j: serde_json::Value = serde_json::from_str(&body).map_err(err)?;
        // Scribe lists words and spacing entries with start/end seconds.
        let words = j
            .get("words")
            .and_then(|w| w.as_array())
            .map(|arr| {
                arr.iter()
                    .filter(|w| w.get("type").and_then(|t| t.as_str()) != Some("spacing"))
                    .filter_map(|w| {
                        Some(crate_word(
                            w.get("text")?.as_str()?,
                            w.get("start")?.as_f64()?,
                            w.get("end")?.as_f64()?,
                        ))
                    })
                    .filter(|w| !w.text.is_empty())
                    .collect()
            })
            .unwrap_or_default();
        Ok(Transcript {
            text: j.get("text").and_then(|t| t.as_str()).unwrap_or("").trim().to_string(),
            language: j.get("language_code").and_then(|l| l.as_str()).map(String::from),
            confidence: j.get("language_probability").and_then(|c| c.as_f64()).map(|c| c as f32),
            words,
        })
    }

    async fn stream(&self, _cfg: &SessionConfig) -> Result<Box<dyn StreamingSession>, SttError> {
        Err(SttError::Unsupported)
    }
}

fn crate_word(text: &str, start: f64, end: f64) -> Word {
    Word {
        text: text.trim().to_string(),
        start: std::time::Duration::from_secs_f64(start.max(0.0)),
        end: std::time::Duration::from_secs_f64(end.max(start.max(0.0))),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn swiss_german_goes_to_the_german_model() {
        assert_eq!(scribe_language("gsw").as_deref(), Some("deu"));
        assert_eq!(scribe_language("deu").as_deref(), Some("deu"));
        assert_eq!(scribe_language(" "), None);
    }
}
