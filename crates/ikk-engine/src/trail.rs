//! What was dictated into a text field, followed until the person leaves
//! the field: the text each segment has there at the end, with the words
//! typed, changed or deleted by hand (2026-12-29). The service a segment
//! came from learns from it ([`ikk_stt::Provider::feedback`]); a segment
//! whose text cannot be told apart from the rest any more goes nowhere.
//!
//! The field is read again and again ([`Trail::observe`]). Between two
//! readings the text differs in one stretch (what stands in front of it
//! and behind it is the same): what lies wholly before or behind a
//! segment's place moves it, what lies inside makes it longer or shorter,
//! and a change that reaches from one segment into the next makes the two
//! one. A segment's place is found when what was typed for it shows up
//! in what came into the field since it was typed, and only in one place.
//! Where the readings come from, and the places in them, stay on this
//! computer: only a segment's text goes out.

use std::time::{Duration, Instant};

/// A typed piece that does not show up in the field within this time is
/// given up (the program changed it on the way in: an autocorrection).
const FIND_WITHIN: Duration = Duration::from_secs(30);

#[derive(Debug, Clone)]
struct Piece {
    /// The service's names of the segments this piece is the text of.
    ids: Vec<String>,
    /// What the service heard (to tell which segment it is).
    heard: String,
    /// What was typed for it, without the space in front.
    typed: Vec<char>,
    /// Its place in the field's text (characters, end not included).
    place: Option<(usize, usize)>,
    /// Where text came into the field since it was typed (while it has
    /// no place yet).
    fresh: Vec<(usize, usize)>,
    /// Its place can no longer be told: nothing goes out for it.
    lost: bool,
    /// Its words were all deleted.
    deleted: bool,
    sent: bool,
    at: Instant,
}

/// One text field and what was dictated into it.
#[derive(Debug)]
pub(crate) struct Trail {
    /// The held field (see `ikk_output::desktop::field_hold`).
    pub field: u64,
    /// The field's text at the last reading.
    text: Vec<char>,
    pieces: Vec<Piece>,
    /// The field was emptied at once (a message sent, a form submitted):
    /// the text before is what the person left.
    pub emptied: bool,
}

/// A segment's text as it stands in the field, ready to go back.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) struct Ready {
    pub ids: Vec<String>,
    pub text: String,
}

fn shift(x: usize, delta: isize) -> usize {
    (x as isize + delta).max(0) as usize
}

impl Trail {
    pub fn new(field: u64, text: &str) -> Self {
        Self {
            field,
            text: text.chars().collect(),
            pieces: Vec::new(),
            emptied: false,
        }
    }

    /// A piece was typed (`typed`, as it goes into the field) for what the
    /// service heard (`heard`).
    pub fn typed(&mut self, heard: &str, typed: &str) {
        let typed: Vec<char> = typed.trim().chars().collect();
        if typed.is_empty() {
            return;
        }
        self.pieces.push(Piece {
            ids: Vec::new(),
            heard: heard.trim().to_string(),
            typed,
            place: None,
            fresh: Vec::new(),
            lost: false,
            deleted: false,
            sent: false,
            at: Instant::now(),
        });
    }

    /// The service named the segment it heard as `heard`: the oldest
    /// typed piece with that text and no name takes the name. False when
    /// no piece has that text (nothing was typed for it).
    pub fn name(&mut self, id: &str, heard: &str) -> bool {
        let heard = heard.trim();
        match self
            .pieces
            .iter_mut()
            .find(|p| p.ids.is_empty() && !p.sent && p.heard == heard)
        {
            Some(p) => {
                p.ids.push(id.to_string());
                true
            }
            None => false,
        }
    }

    /// Whether something is still to go back from this field.
    pub fn open(&self) -> bool {
        self.pieces.iter().any(|p| !p.sent && !p.lost && !p.deleted)
    }

    /// A new reading of the field.
    pub fn observe(&mut self, now: &str) {
        let new: Vec<char> = now.chars().collect();
        if new == self.text {
            self.place_pieces();
            return;
        }
        // Emptied at once while dictated text stood in it: sent or
        // submitted. The last reading holds what the person left.
        if now.trim().is_empty() && self.pieces.iter().any(|p| p.place.is_some() && !p.sent) {
            self.emptied = true;
            return;
        }
        let word = |c: &char| !c.is_whitespace();
        let (n, m) = (self.text.len(), new.len());
        let mut p = self.text.iter().zip(&new).take_while(|(a, b)| a == b).count();
        let s = self.text[p..]
            .iter()
            .rev()
            .zip(new[p..].iter().rev())
            .take_while(|(a, b)| a == b)
            .count();
        let (mut old_end, mut new_end) = (n - s, m - s);
        // While app's own pieces are still on their way in, text that
        // comes in beside a piece is not taken for the person's.
        let waiting = self
            .pieces
            .iter()
            .any(|q| q.place.is_none() && !q.lost && !q.sent && !q.deleted);
        if old_end == p {
            self.insert(p, &new[p..new_end], waiting);
        } else {
            // A change that touches a word changes the whole word (so a
            // change at a segment's last word is a change of that segment).
            let joins_words = new_end == p && p > 0 && p < m && word(&new[p - 1]) && word(&new[p]);
            let touches_left = p > 0
                && word(&self.text[p - 1])
                && (word(&self.text[p]) || new.get(p).filter(|_| new_end > p).is_some_and(word) || joins_words);
            let touches_right = old_end < n
                && word(&self.text[old_end])
                && (word(&self.text[old_end - 1]) || (new_end > p && word(&new[new_end - 1])) || joins_words);
            if touches_left {
                while p > 0 && word(&self.text[p - 1]) {
                    p -= 1;
                }
            }
            if touches_right {
                while old_end < n && word(&self.text[old_end]) {
                    old_end += 1;
                    new_end += 1;
                }
            }
            self.replace(p, old_end, &new[p..new_end]);
        }
        // Where text came in, for the pieces still looked for.
        let delta = m as isize - n as isize;
        for piece in self
            .pieces
            .iter_mut()
            .filter(|q| q.place.is_none() && !q.lost && !q.sent)
        {
            let mut kept = Vec::new();
            let mut grown = (p, new_end);
            for &(f0, f1) in &piece.fresh {
                if f1 < p {
                    kept.push((f0, f1));
                } else if f0 > old_end {
                    kept.push((shift(f0, delta), shift(f1, delta)));
                } else {
                    let end = if f1 > old_end { shift(f1, delta) } else { new_end };
                    grown = (grown.0.min(f0), grown.1.max(end));
                }
            }
            if grown.1 > grown.0 {
                kept.push(grown);
            }
            kept.sort();
            piece.fresh = kept;
        }
        self.text = new;
        self.place_pieces();
    }

    /// Text came in at `x` (nothing went).
    fn insert(&mut self, x: usize, inserted: &[char], waiting: bool) {
        let l = inserted.len() as isize;
        let glued_front = inserted.last().is_some_and(|c| !c.is_whitespace());
        let glued_back = inserted.first().is_some_and(|c| !c.is_whitespace());
        let has_words = inserted.iter().any(|c| !c.is_whitespace());
        let trailing = inserted.iter().rev().take_while(|c| c.is_whitespace()).count();
        let starts: Vec<usize> = self
            .pieces
            .iter()
            .filter_map(|q| q.place.filter(|_| !q.lost && !q.deleted))
            .map(|q| q.0)
            .collect();
        let text = &self.text;
        for piece in self.pieces.iter_mut().filter(|q| !q.lost && !q.deleted && !q.sent) {
            let Some((a, b)) = piece.place else { continue };
            piece.place = Some(if x < a || (x == a && !glued_front) {
                (shift(a, l), shift(b, l))
            } else if x < b || (x == a && glued_front) || (x == b && glued_back && !waiting) {
                (a, shift(b, l))
            } else if x >= b
                && !waiting
                && has_words
                && text[b..x].iter().all(|c| c.is_whitespace())
                && !starts.iter().any(|&st| st > b && st < x)
                && !text[a..b].last().is_some_and(|c| ".!?…".contains(*c))
            {
                // Words typed by hand right behind a segment that has not
                // ended its sentence: they belong to it.
                (a, x + inserted.len() - trailing)
            } else {
                (a, b)
            });
        }
    }

    /// The stretch `[p, old_end)` was replaced by `by`.
    fn replace(&mut self, p: usize, old_end: usize, by: &[char]) {
        let delta = by.len() as isize - (old_end - p) as isize;
        let only_space = by.iter().all(|c| c.is_whitespace());
        // The piece whose end lies in the stretch, waiting for one whose
        // start lies there.
        let mut ends_inside: Option<usize> = None;
        for i in 0..self.pieces.len() {
            let piece = &self.pieces[i];
            if piece.lost || piece.deleted || piece.sent {
                continue;
            }
            let Some((a, b)) = piece.place else { continue };
            let place = if b <= p {
                Some((a, b))
            } else if a >= old_end {
                Some((shift(a, delta), shift(b, delta)))
            } else if a <= p && old_end <= b {
                Some((a, shift(b, delta)))
            } else if p <= a && b <= old_end {
                // The whole piece lay in the stretch.
                if only_space {
                    self.pieces[i].deleted = true;
                } else if ends_inside.is_none() {
                    self.pieces[i].lost = true;
                }
                // Inside a change across pieces: it goes with them.
                None
            } else if a < p {
                ends_inside = Some(i);
                None
            } else {
                // Its start lies in the stretch: one with the piece whose
                // end lies there, and with those between.
                match ends_inside.take() {
                    Some(first) => {
                        let fa = self.pieces[first].place.map_or(a, |q| q.0);
                        let mut ids = Vec::new();
                        let mut at = self.pieces[i].at;
                        for k in first..i {
                            let q = &mut self.pieces[k];
                            if q.sent || q.ids.is_empty() && q.place.is_none() && k != first {
                                continue;
                            }
                            ids.append(&mut q.ids);
                            at = at.min(q.at);
                            q.place = None;
                            q.sent = true;
                            q.lost = false;
                            q.deleted = false;
                        }
                        let q = &mut self.pieces[i];
                        ids.append(&mut q.ids);
                        q.ids = ids;
                        q.at = at;
                        Some((fa, shift(b, delta)))
                    }
                    None => {
                        self.pieces[i].lost = true;
                        None
                    }
                }
            };
            if let Some(place) = place {
                self.pieces[i].place = Some(place);
            } else if ends_inside != Some(i) {
                self.pieces[i].place = None;
            }
        }
        // A piece whose end lay in the stretch and that no other piece
        // joined: where it ends now cannot be told.
        if let Some(i) = ends_inside {
            self.pieces[i].lost = true;
            self.pieces[i].place = None;
        }
    }

    /// Pieces without a place: found where text came in since they were
    /// typed, in one place only.
    fn place_pieces(&mut self) {
        let taken: Vec<(usize, usize)> = self
            .pieces
            .iter()
            .filter_map(|p| p.place.filter(|_| !p.lost && !p.deleted))
            .collect();
        let text = &self.text;
        for piece in self
            .pieces
            .iter_mut()
            .filter(|p| p.place.is_none() && !p.lost && !p.sent && !p.deleted)
        {
            let len = piece.typed.len();
            let found: Vec<usize> = piece
                .fresh
                .iter()
                .flat_map(|&(f0, f1)| (f0..=f1.saturating_sub(len)).filter(move |&i| i + len <= f1))
                .filter(|&i| i + len <= text.len() && text[i..i + len] == piece.typed[..])
                .filter(|&i| !taken.iter().any(|&(a, b)| i < b && a < i + len))
                .collect();
            match found.as_slice() {
                [one] => {
                    piece.place = Some((*one, one + len));
                    piece.fresh.clear();
                }
                [] if piece.at.elapsed() > FIND_WITHIN => piece.lost = true,
                [] => {}
                _ => piece.lost = true,
            }
        }
        // The same place twice (one typed text found for two pieces): the
        // later one cannot be told apart.
        let places: Vec<(usize, usize)> = self.pieces.iter().filter_map(|p| p.place).collect();
        for piece in self.pieces.iter_mut() {
            if let Some(place) = piece.place {
                if places.iter().filter(|&&q| q == place).count() > 1 {
                    piece.lost = true;
                }
            }
        }
    }

    /// Joins the pieces of the named segments into one (a correction tool
    /// changed them together); nothing when one of them has no place.
    pub fn join(&mut self, ids: &[String]) {
        let at: Vec<usize> = (0..self.pieces.len())
            .filter(|&i| !self.pieces[i].sent && self.pieces[i].ids.iter().any(|id| ids.contains(id)))
            .collect();
        if at.len() < 2 {
            return;
        }
        let places: Option<Vec<(usize, usize)>> = at
            .iter()
            .map(|&i| self.pieces[i].place.filter(|_| !self.pieces[i].lost))
            .collect();
        let last = *at.last().unwrap();
        match places {
            Some(places) => {
                let start = places.iter().map(|p| p.0).min().unwrap_or(0);
                let end = places.iter().map(|p| p.1).max().unwrap_or(0);
                let mut joined = Vec::new();
                for &i in &at {
                    joined.extend(self.pieces[i].ids.clone());
                    if i != last {
                        self.pieces[i].ids.clear();
                        self.pieces[i].sent = true;
                        self.pieces[i].place = None;
                    }
                }
                self.pieces[last].ids = joined;
                self.pieces[last].place = Some((start, end));
            }
            None => {
                for &i in &at {
                    self.pieces[i].lost = true;
                }
            }
        }
    }

    /// What goes back now: every named piece with a place when `all`
    /// (the person left the field), else those typed longer than `older`
    /// ago. Each is given once; lost, deleted and unnamed ones are given
    /// up with them.
    pub fn take(&mut self, all: bool, older: Duration) -> Vec<Ready> {
        let mut out = Vec::new();
        for piece in self.pieces.iter_mut().filter(|p| !p.sent) {
            if !(all || piece.at.elapsed() >= older) {
                continue;
            }
            piece.sent = true;
            if piece.lost || piece.deleted || piece.ids.is_empty() {
                continue;
            }
            let Some((a, b)) = piece.place else { continue };
            let text: String = self.text[a..b.min(self.text.len())]
                .iter()
                .collect::<String>()
                .trim()
                .to_string();
            if !text.is_empty() {
                out.push(Ready {
                    ids: piece.ids.clone(),
                    text,
                });
            }
        }
        out
    }

    /// The ids of the pieces given up so far (nothing goes back for them).
    pub fn given_up(&self) -> Vec<String> {
        self.pieces
            .iter()
            .filter(|p| p.lost || p.deleted)
            .flat_map(|p| p.ids.clone())
            .collect()
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn trail_with(start: &str, pieces: &[(&str, &str)]) -> Trail {
        let mut t = Trail::new(1, start);
        let mut text = start.to_string();
        for (id, said) in pieces {
            let typed = if text.is_empty() {
                said.to_string()
            } else {
                format!(" {said}")
            };
            t.typed(said, &typed);
            text.push_str(&typed);
            t.observe(&text);
            assert!(t.name(id, said));
        }
        t
    }

    fn all(t: &mut Trail) -> Vec<(String, String)> {
        t.take(true, Duration::ZERO)
            .into_iter()
            .map(|r| (r.ids.join("+"), r.text))
            .collect()
    }

    /// Found in a test on 2026-12-29: "früh" typed by hand and "Bus"
    /// picked; the segment goes back as it stands in the field, with
    /// "früh".
    #[test]
    fn words_typed_by_hand_go_back_with_the_segment() {
        let mut t = trail_with("", &[("seg_1", "Morgen fahre ich mit dem Zug nach Bern.")]);
        t.observe("Morgen fahre ich früh mit dem Zug nach Bern.");
        t.observe("Morgen fahre ich früh mit dem Bus nach Bern.");
        assert_eq!(
            all(&mut t),
            vec![("seg_1".into(), "Morgen fahre ich früh mit dem Bus nach Bern.".into())]
        );
        // Once only.
        assert!(all(&mut t).is_empty());
    }

    #[test]
    fn every_segment_goes_back_changed_or_not_with_text_around_it() {
        let mut t = trail_with(
            "Liebe Anna,\n",
            &[("seg_1", "danke für die Karte."), ("seg_2", "Bis bald.")],
        );
        // Text typed by hand behind the dictation and in front of it.
        t.observe("Liebe Anna,\n danke für die Karte. Bis bald. Gruss");
        t.observe("Hallo! Liebe Anna,\n danke für die Karte. Bis bald. Gruss");
        assert_eq!(
            all(&mut t),
            vec![
                ("seg_1".into(), "danke für die Karte.".into()),
                ("seg_2".into(), "Bis bald.".into())
            ]
        );
    }

    #[test]
    fn a_word_added_at_the_end_of_a_segment_belongs_to_it_and_a_new_sentence_does_not() {
        let mut t = trail_with("", &[("seg_1", "Ich komme"), ("seg_2", "Bis bald.")]);
        t.observe("Ich komme morgen Bis bald.");
        t.observe("Ich komme morgen Bis bald. Tschüss.");
        assert_eq!(
            all(&mut t),
            vec![
                ("seg_1".into(), "Ich komme morgen".into()),
                ("seg_2".into(), "Bis bald.".into())
            ]
        );
    }

    #[test]
    fn a_change_across_two_segments_joins_them() {
        let mut t = trail_with(
            "",
            &[("seg_1", "Das ist ein"), ("seg_2", "lager Satz."), ("seg_3", "Danke.")],
        );
        // A text model changed the last word of one and the first of the next.
        t.observe("Das ist einen langen Satz. Danke.");
        assert_eq!(
            all(&mut t),
            vec![
                ("seg_1+seg_2".into(), "Das ist einen langen Satz.".into()),
                ("seg_3".into(), "Danke.".into())
            ]
        );
    }

    #[test]
    fn a_deleted_segment_and_one_that_cannot_be_told_apart_go_nowhere() {
        let mut t = trail_with(
            "",
            &[("seg_1", "Erstens."), ("seg_2", "Zweitens."), ("seg_3", "Drittens.")],
        );
        t.observe("Erstens. Drittens.");
        assert_eq!(
            all(&mut t),
            vec![
                ("seg_1".into(), "Erstens.".into()),
                ("seg_3".into(), "Drittens.".into())
            ]
        );
        assert_eq!(t.given_up(), vec!["seg_2".to_string()]);

        // The whole segment and more replaced in one go: not told apart.
        let mut t = trail_with("Vorher ", &[("seg_1", "eins zwei.")]);
        t.observe("Ganz anders.");
        assert!(all(&mut t).is_empty());
    }

    #[test]
    fn a_piece_is_found_where_it_came_in_not_where_the_same_words_stood_before() {
        let mut t = Trail::new(1, "Ja. Nein.");
        t.typed("Ja.", " Ja.");
        // Typed in two readings.
        t.observe("Ja. Nein. J");
        t.observe("Ja. Nein. Ja.");
        assert!(t.name("seg_1", "Ja."));
        t.observe("Ja. Nein. Ja, gut.");
        assert_eq!(all(&mut t), vec![("seg_1".into(), "Ja, gut.".into())]);

        // Not found at all (the program changed it on the way in): it
        // waits, and nothing goes back for it.
        let mut t = Trail::new(1, "");
        t.typed("gut.", "gut.");
        t.observe("Gut.");
        assert!(t.name("seg_1", "gut."));
        assert!(all(&mut t).is_empty());
    }

    #[test]
    fn a_field_emptied_at_once_keeps_the_text_the_person_left() {
        let mut t = trail_with("", &[("seg_1", "Bin gleich da.")]);
        t.observe("Bin gleich da!");
        t.observe("");
        assert!(t.emptied);
        assert_eq!(all(&mut t), vec![("seg_1".into(), "Bin gleich da!".into())]);
    }

    #[test]
    fn a_correction_tool_that_changed_two_segments_joins_them() {
        let mut t = trail_with("", &[("seg_1", "Hallo"), ("seg_2", "Welt.")]);
        t.join(&["seg_1".to_string(), "seg_2".to_string()]);
        assert_eq!(all(&mut t), vec![("seg_1+seg_2".into(), "Hallo Welt.".into())]);
    }

    #[test]
    fn only_old_pieces_go_before_the_person_leaves() {
        let mut t = trail_with("", &[("seg_1", "Eins.")]);
        assert!(t.take(false, Duration::from_secs(240)).is_empty());
        assert!(t.open());
        assert_eq!(t.take(false, Duration::ZERO).len(), 1);
        assert!(!t.open());
    }
}
