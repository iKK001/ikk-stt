//! Text fields held through UI Automation, so that what was dictated
//! into one can be followed until the person leaves it. UI Automation's
//! objects belong to the thread that made them: one thread of its own
//! holds the fields and answers questions about them.

use std::collections::HashMap;
use std::sync::mpsc;
use std::sync::{Mutex, OnceLock};
use std::time::Duration;

use windows::Win32::UI::Accessibility::IUIAutomationElement;

use super::uia;
use crate::FieldRead;

/// How long a caller waits for an answer (a program that hangs must not
/// hold up the dictation).
const PATIENCE: Duration = Duration::from_millis(1500);

enum Ask {
    Hold(mpsc::Sender<Option<u64>>),
    Read(u64, mpsc::Sender<FieldRead>),
    Release(u64),
}

fn asks() -> Option<mpsc::Sender<Ask>> {
    static TX: OnceLock<Option<Mutex<mpsc::Sender<Ask>>>> = OnceLock::new();
    TX.get_or_init(|| {
        let (tx, rx) = mpsc::channel::<Ask>();
        std::thread::Builder::new()
            .name("ikk-field".into())
            .spawn(move || serve(rx))
            .ok()?;
        Some(Mutex::new(tx))
    })
    .as_ref()?
    .lock()
    .ok()
    .map(|tx| tx.clone())
}

fn focused() -> Result<IUIAutomationElement, uia::UiaError> {
    uia::with_automation(|a| unsafe { a.GetFocusedElement() }.map_err(|e| uia::UiaError::Backend(e.to_string())))
}

fn serve(rx: mpsc::Receiver<Ask>) {
    let mut held: HashMap<u64, IUIAutomationElement> = HashMap::new();
    let mut next = 1u64;
    for ask in rx {
        match ask {
            Ask::Hold(reply) => {
                let id = match focused() {
                    Ok(el)
                        if !uia::is_password(&el)
                            && (uia::text_pattern(&el).is_some() || uia::value_pattern(&el).is_some()) =>
                    {
                        let id = next;
                        next += 1;
                        held.insert(id, el);
                        Some(id)
                    }
                    _ => None,
                };
                let _ = reply.send(id);
            }
            Ask::Read(id, reply) => {
                let answer = match held.get(&id) {
                    None => FieldRead::Gone,
                    Some(el) => match uia::read_text(el) {
                        Ok(text) => {
                            let has_focus = focused()
                                .ok()
                                .and_then(|f| {
                                    uia::with_automation(|a| {
                                        Ok(unsafe { a.CompareElements(&f, el) }
                                            .map(|b| b.as_bool())
                                            .unwrap_or(false))
                                    })
                                    .ok()
                                })
                                .unwrap_or(false);
                            FieldRead::Text {
                                text: text.replace("\r\n", "\n").replace('\r', "\n"),
                                focused: has_focus,
                            }
                        }
                        Err(uia::UiaError::Password) => FieldRead::Unreadable,
                        // An element whose window closed answers nothing at all.
                        Err(_) if unsafe { el.CurrentControlType() }.is_err() => FieldRead::Gone,
                        Err(_) => FieldRead::Unreadable,
                    },
                };
                let _ = reply.send(answer);
            }
            Ask::Release(id) => {
                held.remove(&id);
            }
        }
    }
}

pub fn field_hold() -> Option<u64> {
    let (tx, rx) = mpsc::channel();
    asks()?.send(Ask::Hold(tx)).ok()?;
    rx.recv_timeout(PATIENCE).ok().flatten()
}

pub fn field_read(id: u64) -> FieldRead {
    let (tx, rx) = mpsc::channel();
    let Some(asks) = asks() else {
        return FieldRead::Unreadable;
    };
    if asks.send(Ask::Read(id, tx)).is_err() {
        return FieldRead::Unreadable;
    }
    rx.recv_timeout(PATIENCE).unwrap_or(FieldRead::Unreadable)
}

pub fn field_release(id: u64) {
    if let Some(asks) = asks() {
        let _ = asks.send(Ask::Release(id));
    }
}
