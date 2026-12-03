//! Focus guard: never type into a window the user did not focus when the
//! session started. The pure decision is here; platform guards compare the
//! remembered target with the current foreground window/app.

/// No remembered target → allow (nothing to protect). Remembered but not in
/// front → block, fail-closed: text in the wrong window is irreversible.
pub fn should_inject(has_target: bool, foreground_is_target: bool) -> bool {
    !has_target || foreground_is_target
}

/// Whether `typed` arrived in a field that now reads `field`: it stands
/// at the end, or — the cursor was inside the text, after a click or a
/// correction there — somewhere in it. Runs of white space count as one
/// space. Only text that is nowhere in the field did not arrive.
pub fn arrived(field: &str, typed: &str) -> bool {
    let join = |s: &str| s.split_whitespace().collect::<Vec<_>>().join(" ");
    let (field, typed) = (join(field), join(typed));
    typed.is_empty() || field.contains(&typed)
}

pub trait ForegroundGuard: Send {
    fn may_inject(&self) -> bool;
}

/// Platforms without focus tracking: always allow.
pub struct AllowAllGuard;

impl ForegroundGuard for AllowAllGuard {
    fn may_inject(&self) -> bool {
        true
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn blocks_only_known_wrong_target() {
        assert!(should_inject(false, false));
        assert!(should_inject(true, true));
        assert!(!should_inject(true, false));
        assert!(AllowAllGuard.may_inject());
    }

    #[test]
    fn typed_text_arrived_at_the_end_or_inside() {
        // At the end, whatever the line ending of the field.
        assert!(arrived("Guten Tag zusammen\r", "zusammen"));
        // The cursor stood inside the text: the words are not the tail.
        assert!(arrived("Guten Morgen liebe Leute, bis bald.", "liebe Leute"));
        assert!(arrived("eins  zwei\r\ndrei", "zwei drei"));
        // Nowhere in the field: it did not arrive.
        assert!(!arrived("Guten Tag", "zusammen"));
        assert!(!arrived("", "zusammen"));
    }
}
