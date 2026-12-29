//! Desktop sink: one hardened injection path per platform behind one
//! struct. Order on every write: focus guard (remembered target must be in
//! front, else restore it and settle), chunked typing with a minimum
//! per-character delay, retry, clipboard paste as last resort.

pub mod windows;

use windows as platform;

use std::time::Duration;

use tracing::{info, warn};

use crate::budget::{with_budget, PROBE_BUDGET};
use crate::chunk::{chunk_plan, is_typewriter, MIN_SAFE_CHAR_DELAY_MS};
use crate::rhythm::Rhythm;
use crate::{AccessLevel, Chord, InsertStyle, OutputError, TargetStatus, TextSink, Verification};

pub use crate::Key;

/// Platform primitives for actions outside a dictation session (the
/// correction button): press a chord, paste text, read and set the
/// clipboard. No focus guard: the user pressed a button for exactly this.
pub fn press_chord(chord: Chord, n: usize) -> Result<(), OutputError> {
    platform::press_chord(chord, n)
}

/// Paste `text` over the selection (clipboard, restored afterwards).
pub fn paste_text(text: &str) -> Result<(), OutputError> {
    platform::paste_clipboard(text)
}

/// One left click at a screen point (`shift`: extend a selection).
pub fn click_at(x: f64, y: f64, shift: bool) -> Result<(), OutputError> {
    platform::click_at(x, y, shift)
}

/// Which modifier keys the system takes as held right now, where that
/// can be asked (for the log).
pub fn modifiers_down() -> String {
    platform::modifiers_down()
}

/// Press the left button at one point, release at another.
pub fn drag(x1: f64, y1: f64, x2: f64, y2: f64) -> Result<(), OutputError> {
    platform::drag(x1, y1, x2, y2)
}

/// Select the text between two screen points by asking the program in
/// front itself (its accessibility tree): no mouse, no key. `false` where
/// that is not possible; the caller then selects another way.
pub fn select_between_quietly(from: (f64, f64), to: (f64, f64)) -> bool {
    {
        platform::select_between_points(from, to)
    }
}

/// Extend the cursor to the end of the text by asking the program in
/// front itself: no key. `false` where that is not possible.
pub fn select_to_end_quietly() -> bool {
    {
        platform::select_to_end()
    }
}

/// Select the text between two screen points the user clicked: a click at
/// the first, a Shift-click at the second — how every text editor extends a
/// selection. Coordinates as the platform's click capture reports them.
pub fn select_between(from: (f64, f64), to: (f64, f64)) -> Result<(), OutputError> {
    platform::click_at(from.0, from.1, false)?;
    std::thread::sleep(Duration::from_millis(160));
    platform::click_at(to.0, to.1, true)?;
    std::thread::sleep(Duration::from_millis(120));
    Ok(())
}

/// A double-click at a screen point: selects the word under it in every
/// text field (two clicks inside the system's double-click time).
pub fn double_click_at(x: f64, y: f64) -> Result<(), OutputError> {
    {
        platform::double_click_at(x, y)?;
        std::thread::sleep(Duration::from_millis(120));
        Ok(())
    }
}

/// When the user pressed the mouse button for the click a word is about
/// to be selected at (see [`note_user_click`]).
static USER_CLICK: std::sync::Mutex<Option<std::time::Instant>> = std::sync::Mutex::new(None);

/// The click capture tells how long ago the user's button went down, so
/// that [`complete_double_click_at`] knows whether one more click still
/// makes a double-click.
pub fn note_user_click(age: Option<Duration>) {
    if let Ok(mut c) = USER_CLICK.lock() {
        *c = age.and_then(|a| std::time::Instant::now().checked_sub(a));
    }
}

/// What selects the word under a click the user made `age` ago, with the
/// system's double-click time `limit`: one more click while that surely
/// still counts as the second of a double-click (`None`), or else a wait
/// until the user's click is forgotten and then a whole double-click
/// (`Some(wait)`). In between lies the risk of both: a single click that
/// selects nothing, or a triple one that selects the line.
pub fn word_click_plan(age: Option<Duration>, limit: Duration) -> Option<Duration> {
    // What sending the click itself takes, with room to spare.
    const SENDING: Duration = Duration::from_millis(120);
    const FORGOTTEN: Duration = Duration::from_millis(80);
    match age {
        Some(age) if age + SENDING < limit * 6 / 10 => None,
        Some(age) => Some((limit + FORGOTTEN).saturating_sub(age)),
        None => Some(limit + FORGOTTEN),
    }
}

/// The user just clicked at this point: one more click inside the system's
/// double-click time completes a double-click and selects the word. (Two
/// synthetic clicks after the user's own would make a triple-click, which
/// selects the whole line.)
pub fn complete_double_click_at(x: f64, y: f64) -> Result<(), OutputError> {
    {
        // A user who holds the button long (or a busy computer) uses up
        // the double-click time: then the word is selected by a
        // double-click of its own, once the user's click is forgotten.
        let age = USER_CLICK.lock().ok().and_then(|mut c| c.take()).map(|t| t.elapsed());
        match word_click_plan(age, platform::double_click_time()) {
            None => platform::click_at(x, y, false)?,
            Some(wait) => {
                std::thread::sleep(wait);
                platform::double_click_at(x, y)?;
            }
        }
        std::thread::sleep(Duration::from_millis(120));
        Ok(())
    }
}

/// Screen rectangle (x, y, width, height in points, origin top-left of the
/// main display) of the focused app's text selection, when its
/// accessibility tree tells; `None` otherwise.
pub fn selection_bounds() -> Option<(f64, f64, f64, f64)> {
    platform::selection_bounds()
}

/// The focused app's selected text with up to `before` characters in
/// front of it and `after` behind it, read from its accessibility tree:
/// nothing is selected, copied or moved for it. `None` when the app does
/// not tell (then the caller has to read with the keyboard).
pub fn selection_around(before: usize, after: usize) -> Option<(String, String, String)> {
    platform::selection_around(before, after)
}

/// Hold the focused text field, so that what was dictated into it can be
/// followed until the person leaves it: the id to read it with. `None`
/// for a password field and for one that does not give its text. Only
/// this computer ever sees what is read.
pub fn field_hold() -> Option<u64> {
    platform::field_hold()
}

/// The whole text of a held field now, also when it has lost the focus.
pub fn field_read(id: u64) -> crate::FieldRead {
    platform::field_read(id)
}

/// The field is no longer needed.
pub fn field_release(id: u64) {
    platform::field_release(id)
}

pub fn clipboard_text() -> Option<String> {
    arboard::Clipboard::new().ok()?.get_text().ok()
}

pub fn set_clipboard_text(text: &str) -> Result<(), OutputError> {
    let mut cb = arboard::Clipboard::new().map_err(|e| OutputError::Failed(format!("clipboard: {e}")))?;
    cb.set_text(text.to_string())
        .map_err(|e| OutputError::Failed(format!("clipboard set: {e}")))
}

const RETRIES: u32 = 3;
const RETRY_BACKOFF: Duration = Duration::from_millis(60);

pub struct DesktopSink {
    /// Per-character delay for typewriter mode; ≤ 1 = burst per chunk.
    typing_delay_ms: u32,
    /// Allow clipboard paste when keystrokes keep failing.
    clipboard_fallback: bool,
    /// Wait for the target to process each character before the next.
    sync_typing: bool,
    /// Insert text through the clipboard instead of keystrokes.
    paste_mode: bool,
    /// Type character by character and send the next only once the target
    /// shows the previous one (read back through the accessibility API).
    confirm_typing: bool,
    last_level: AccessLevel,
    /// Pauses between the characters of a whole segment (the per-character
    /// flow sets its own pauses before calling in).
    rhythm: Rhythm,
}

impl Default for DesktopSink {
    fn default() -> Self {
        Self::new()
    }
}

impl DesktopSink {
    pub fn new() -> Self {
        platform::start_foreground_tracker();
        Self {
            typing_delay_ms: MIN_SAFE_CHAR_DELAY_MS,
            clipboard_fallback: true,
            sync_typing: false,
            paste_mode: false,
            // Windows: unconfirmed keystrokes get garbled in slow targets
            // (Windows 11 Notepad turns bursts into repeats of one
            // character, measured 2026-10-24 even at 20 ms per character).
            confirm_typing: cfg!(target_os = "windows"),
            last_level: AccessLevel::BasicTyping,
            rhythm: Rhythm::default(),
        }
    }

    pub fn with_typing_delay(mut self, ms: u32) -> Self {
        self.typing_delay_ms = ms;
        self
    }

    pub fn with_sync_typing(mut self, on: bool) -> Self {
        self.sync_typing = on;
        self
    }

    pub fn with_paste_mode(mut self, on: bool) -> Self {
        self.paste_mode = on;
        self
    }

    pub fn with_confirmed_typing(mut self, on: bool) -> Self {
        self.confirm_typing = on;
        self
    }

    /// Visible typing rhythm without lost characters: each character waits
    /// for the target to show it. Targets that cannot be read back (or whose
    /// caret is not at the end) are typed at the paced delay instead. If a
    /// character never shows up, the typed part is deleted and the whole
    /// text is pasted, so the result is still exact.
    fn type_confirmed(&mut self, text: &str) -> Result<(), OutputError> {
        let total = text.chars().count();
        let mut typed = String::new();
        let mut verifiable = true;
        for (i, ch) in text.chars().enumerate() {
            let sent = std::time::Instant::now();
            platform::type_text(&ch.to_string())?;
            typed.push(ch);
            if verifiable {
                match wait_until_shown(&typed) {
                    Verification::Confirmed => {}
                    // Nothing to read, or other text after the caret: pace instead.
                    _ if i == 0 => verifiable = false,
                    _ => {
                        warn!(typed = i + 1, "typing not confirmed; replacing it by a paste");
                        platform::press(Key::Backspace, i + 1)?;
                        return platform::paste_clipboard(text);
                    }
                }
            }
            // The rhythm's pause, less what the confirmation already took.
            let pause = self.rhythm.delay_after(ch, total - i - 1);
            std::thread::sleep(pause.saturating_sub(sent.elapsed()).max(self.min_delay()));
        }
        Ok(())
    }

    fn min_delay(&self) -> Duration {
        Duration::from_millis(self.typing_delay_ms.max(MIN_SAFE_CHAR_DELAY_MS) as u64)
    }

    fn type_chunked(&mut self, text: &str) -> Result<(), OutputError> {
        if self.paste_mode {
            return platform::paste_clipboard(text);
        }
        if self.confirm_typing {
            return self.type_confirmed(text);
        }
        let delay = self.typing_delay_ms.max(MIN_SAFE_CHAR_DELAY_MS);
        // One character at a time from the engine's flow: it keeps the
        // rhythm itself (never below the floor), so no pause here.
        if text.chars().count() == 1 {
            return platform::type_text(text);
        }
        let total = text.chars().count();
        let mut done = 0;
        for chunk in chunk_plan(text) {
            if is_typewriter(delay) {
                for ch in chunk.chars() {
                    platform::type_text(&ch.to_string())?;
                    if self.sync_typing {
                        platform::wait_input_idle();
                    }
                    done += 1;
                    std::thread::sleep(self.rhythm.delay_after(ch, total - done).max(self.min_delay()));
                }
            } else {
                platform::type_text(&chunk)?;
            }
        }
        Ok(())
    }
}

/// How long one character may take to appear before typing is repaired.
const CONFIRM_TIMEOUT: Duration = Duration::from_millis(400);
const CONFIRM_POLL: Duration = Duration::from_millis(4);

fn wait_until_shown(expected: &str) -> Verification {
    let started = std::time::Instant::now();
    loop {
        match platform::confirm_tail(expected) {
            Verification::Mismatch if started.elapsed() < CONFIRM_TIMEOUT => std::thread::sleep(CONFIRM_POLL),
            v => return v,
        }
    }
}

impl Drop for DesktopSink {
    /// A pending clipboard restore must not be lost when the sink closes.
    fn drop(&mut self) {
        platform::restore_clipboard(true);
    }
}

impl TextSink for DesktopSink {
    fn access_level(&self) -> AccessLevel {
        self.last_level
    }

    fn probe(&mut self) -> TargetStatus {
        let status = match with_budget(PROBE_BUDGET, platform::probe) {
            Ok(s) => s,
            Err(_) => {
                warn!("target probe exceeded {:?}; assuming basic typing", PROBE_BUDGET);
                TargetStatus::Unknown
            }
        };
        if let TargetStatus::Injectable(level) = &status {
            self.last_level = *level;
        }
        platform::remember_target();
        info!(?status, "target probed");
        status
    }

    fn type_text(&mut self, text: &str) -> Result<(), OutputError> {
        if text.is_empty() {
            return Ok(());
        }
        platform::ensure_target_foreground()?;
        let mut last_err = None;
        for attempt in 0..RETRIES {
            match self.type_chunked(text) {
                Ok(()) => return Ok(()),
                Err(OutputError::FocusLost) => return Err(OutputError::FocusLost),
                Err(OutputError::PermissionMissing) => return Err(OutputError::PermissionMissing),
                Err(e) => {
                    warn!(attempt, %e, "typing failed");
                    last_err = Some(e);
                    std::thread::sleep(RETRY_BACKOFF * (attempt + 1));
                }
            }
        }
        if self.clipboard_fallback {
            warn!("keystrokes failed {RETRIES} times; pasting via clipboard");
            platform::paste_clipboard(text)?;
            return Ok(());
        }
        Err(last_err.unwrap_or(OutputError::Failed("typing failed".into())))
    }

    fn backspace(&mut self, n: usize) -> Result<(), OutputError> {
        if n == 0 {
            return Ok(());
        }
        platform::ensure_target_foreground()?;
        platform::press(Key::Backspace, n)
    }

    fn cursor_left(&mut self, n: usize) -> Result<(), OutputError> {
        platform::ensure_target_foreground()?;
        platform::press(Key::Left, n)
    }

    fn cursor_right(&mut self, n: usize) -> Result<(), OutputError> {
        platform::ensure_target_foreground()?;
        platform::press(Key::Right, n)
    }

    fn press(&mut self, chord: Chord, n: usize) -> Result<(), OutputError> {
        if n == 0 {
            return Ok(());
        }
        platform::ensure_target_foreground()?;
        platform::press_chord(chord, n)
    }

    fn verify(&mut self, expected_tail: &str) -> Verification {
        platform::verify_tail(expected_tail)
    }

    fn set_insert_style(&mut self, style: InsertStyle) {
        self.paste_mode = style == InsertStyle::Paste;
    }

    fn wants_whole_segments(&self) -> bool {
        // Both modes need the whole segment: paste inserts it at once,
        // confirmed typing sets its own rhythm and can repair it.
        self.paste_mode || self.confirm_typing
    }
}

#[cfg(test)]
mod word_click_tests {
    use super::word_click_plan;
    use std::time::Duration;

    #[test]
    fn a_quick_click_is_completed_a_slow_one_waited_out() {
        let ms = Duration::from_millis;
        let limit = ms(500);
        // Let go at once: one more click makes the double-click.
        assert_eq!(word_click_plan(Some(ms(90)), limit), None);
        // Held for a while: wait until the click is forgotten.
        assert_eq!(word_click_plan(Some(ms(300)), limit), Some(ms(280)));
        // Held longer than the double-click time: only the margin is left.
        assert_eq!(word_click_plan(Some(ms(900)), limit), Some(ms(0)));
        // Nothing known about the click: the whole time.
        assert_eq!(word_click_plan(None, limit), Some(ms(580)));
    }
}
