//! Version, legal texts, devices, settings and consent files.

#[flutter_rust_bridge::frb(init)]
pub fn init_app() {
    flutter_rust_bridge::setup_default_user_utils();
    // The default utils install a `log` logger at trace level, which dumps
    // every WebSocket frame; keep info and above.
    log::set_max_level(log::LevelFilter::Info);
    ikk_ffi::engine::init_logging();
}

pub struct AboutInfo {
    pub core_version: String,
    pub build_number: u32,
    pub git_sha: String,
    pub build_date: String,
    pub target_os: String,
    pub target_arch: String,
    pub core_license: String,
    pub providers: Vec<String>,
}

#[flutter_rust_bridge::frb(sync)]
pub fn about() -> AboutInfo {
    let a = ikk_ffi::about();
    AboutInfo {
        core_version: a.core_version,
        build_number: a.build_number,
        git_sha: a.git_sha,
        build_date: a.build_date,
        target_os: a.target_os,
        target_arch: a.target_arch,
        core_license: a.core_license,
        providers: a.providers,
    }
}

#[flutter_rust_bridge::frb(sync)]
pub fn core_version() -> String {
    ikk_ffi::core_version()
}
#[flutter_rust_bridge::frb(sync)]
pub fn license_text() -> String {
    ikk_ffi::license_text().to_string()
}
#[flutter_rust_bridge::frb(sync)]
pub fn notice_text() -> String {
    ikk_ffi::notice_text().to_string()
}
#[flutter_rust_bridge::frb(sync)]
pub fn third_party_text() -> String {
    ikk_ffi::third_party_text().to_string()
}

/// A spoken sign: what is said and what is written for it ("\n" a new
/// line, "\n\n" a new paragraph).
pub struct SpokenSign {
    pub say: String,
    pub write: String,
}

/// The spoken signs built in for a dictation language (ISO-639-3); empty
/// for a language without built-in ones.
#[flutter_rust_bridge::frb(sync)]
pub fn builtin_signs(language: String) -> Vec<SpokenSign> {
    ikk_engine::config::builtin_signs(&language)
        .into_iter()
        .map(|(say, write)| SpokenSign { say, write })
        .collect()
}

pub struct InputDevice {
    pub id: String,
    pub name: String,
    pub is_default: bool,
}

pub fn list_mics() -> Result<Vec<InputDevice>, String> {
    Ok(ikk_ffi::list_mics()?
        .into_iter()
        .map(|d| InputDevice {
            id: d.id,
            name: d.name,
            is_default: d.is_default,
        })
        .collect())
}

/// Desktop config directory; `None` on mobile (pass the app's documents dir).
#[flutter_rust_bridge::frb(sync)]
pub fn config_dir() -> Option<String> {
    ikk_ffi::config_dir()
}

/// Directory for data that stays on this machine (Windows: %LOCALAPPDATA%);
/// `None` on mobile (use the app's support dir).
#[flutter_rust_bridge::frb(sync)]
pub fn local_data_dir() -> Option<String> {
    ikk_ffi::local_data_dir()
}

/// A new random key for [`sealed_save`], hex, to keep in the secure store.
#[flutter_rust_bridge::frb(sync)]
pub fn sealed_new_key() -> Result<String, String> {
    ikk_ffi::sealed::new_key()
}
/// Write `plain` encrypted (AES-256-GCM) to `path`.
pub fn sealed_save(path: String, key_hex: String, plain: String) -> Result<(), String> {
    ikk_ffi::sealed::save(&path, &key_hex, &plain)
}
/// Read an encrypted file; `None` when it does not exist, an error when
/// the key does not fit.
pub fn sealed_load(path: String, key_hex: String) -> Result<Option<String>, String> {
    ikk_ffi::sealed::load(&path, &key_hex)
}

pub fn settings_load(path: String) -> Result<String, String> {
    ikk_ffi::settings_load(&path)
}
pub fn settings_save(path: String, json: String) -> Result<(), String> {
    ikk_ffi::settings_save(&path, &json)
}
pub fn consent_load(path: String) -> Result<String, String> {
    ikk_ffi::consent_load(&path)
}
pub fn consent_save(path: String, json: String) -> Result<(), String> {
    ikk_ffi::consent_save(&path, &json)
}

/// The app's window to the front and above the windows of other programs
/// (`top`), or an ordinary window again: for a question the person must
/// see, asked while another program is in front. Nothing on phones.
#[flutter_rust_bridge::frb(sync)]
pub fn set_app_on_top(top: bool) {
    ikk_overlay::set_app_on_top(top);
}

/// Whether this platform has the floating microphone button.
#[flutter_rust_bridge::frb(sync)]
pub fn floating_button_supported() -> bool {
    ikk_overlay::SUPPORTED
}
