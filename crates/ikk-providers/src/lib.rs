//! Cloud STT adapters. Each module is one provider, feature-gated, and uses
//! plain HTTP / WebSocket / Socket.IO so no vendor SDK enters the AGPL build.
//!
//! Deepgram, Voiceitt, OpenAI: batch + streaming. ElevenLabs: batch (chunked session for live).
//! Microsoft Azure: batch + streaming.

#[cfg(feature = "azure")]
pub mod azure;
#[cfg(feature = "deepgram")]
pub mod deepgram;
#[cfg(feature = "elevenlabs")]
pub mod elevenlabs;
#[cfg(feature = "languagetool")]
pub mod languagetool;
/// Text-model correctors (OpenAI, Anthropic): recognition errors from context.
pub mod llm;
#[cfg(feature = "openai")]
pub mod openai;
#[cfg(feature = "voiceitt")]
pub mod voiceitt;

mod http;
pub mod socketio;

use ikk_stt::ProviderRegistry;

/// Registers every compiled-in provider.
pub fn register_all(reg: &mut ProviderRegistry) {
    // What a program added at start comes first in every list.
    for p in ikk_stt::added_providers() {
        reg.register(p);
    }
    #[cfg(feature = "deepgram")]
    reg.register(Box::new(deepgram::Deepgram));
    #[cfg(feature = "voiceitt")]
    reg.register(Box::new(voiceitt::Voiceitt::default()));
    #[cfg(feature = "openai")]
    reg.register(Box::new(openai::OpenAi));
    #[cfg(feature = "elevenlabs")]
    reg.register(Box::new(elevenlabs::ElevenLabs));
    #[cfg(feature = "azure")]
    reg.register(Box::new(azure::Azure));
    // First: the corrector that works without an account; the engine
    // falls back to it when the chosen one has no key.
    reg.set_corrector(std::sync::Arc::new(ikk_ondevice::OnDevice));
    #[cfg(feature = "languagetool")]
    reg.set_corrector(std::sync::Arc::new(languagetool::LanguageTool));
    reg.set_corrector(std::sync::Arc::new(llm::AiCorrector::openai()));
    reg.set_corrector(std::sync::Arc::new(llm::AiCorrector::anthropic()));
    // Windows' own recognizer is under investigation (its online dictation
    // returned nothing in tests): only offered with IKK_WINDOWS_SPEECH=1.
    if std::env::var("IKK_WINDOWS_SPEECH").is_ok_and(|v| v == "1") {
        reg.register(Box::new(ikk_stt_windows::WindowsSpeech));
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn all_default_providers_register() {
        let mut reg = ProviderRegistry::new();
        register_all(&mut reg);
        assert_eq!(reg.ids().len(), 5);
    }
}
