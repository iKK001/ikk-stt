//! Changes the person makes with the correction tools (a word picked
//! from the choices, a part said again, a range corrected by a text
//! model), told back to a speech service that learns from them
//! ([`ikk_stt::Provider::feedback`]).
//!
//! The service names every segment and gives its words
//! ([`ikk_stt::SegmentInfo`]). A change is known here as two texts: what
//! stood in the program in front and what stands there now. The words of
//! the old text are looked for in the segments (the last place they stand
//! wins, compared without case and signs) and replaced there; the
//! segment's text itself goes back as it stands in the field when the
//! person leaves it (`trail`); what is kept here says which words were
//! said again ([`Tracker::settle`]), which segments were changed together
//! ([`Tracker::joined`]), and what a part said again says.

use std::time::{Duration, Instant};

use ikk_stt::{Feedback, Replaced, SegmentInfo};

/// Segments older than this are forgotten (the service forgets them too).
const KEPT: Duration = Duration::from_secs(600);

#[derive(Debug, Clone)]
struct Token {
    text: String,
    /// The segment and the index of the service's word this still is;
    /// none for a word that came with a change.
    orig: Option<(String, usize)>,
    /// The segment of the part said again this word came with, if it
    /// came that way.
    said_in: Option<String>,
    alternatives: Vec<String>,
}

#[derive(Debug)]
struct Unit {
    /// The segments the text stands for: one, or several that follow
    /// each other after a change that reached across them.
    ids: Vec<String>,
    tokens: Vec<Token>,
    changed: bool,
    sent: bool,
    replacements: Vec<Replaced>,
    /// A part said again: reported with its own text, never changed.
    said_again: bool,
    at: Instant,
}

#[derive(Debug, Default)]
pub(crate) struct Tracker {
    units: Vec<Unit>,
}

fn plain(w: &str) -> String {
    w.chars()
        .filter(|c| c.is_alphanumeric())
        .flat_map(|c| c.to_lowercase())
        .collect()
}

fn words(text: &str) -> Vec<String> {
    text.split_whitespace().map(plain).filter(|w| !w.is_empty()).collect()
}

impl Tracker {
    /// A segment of the running dictation; `said_again`: it was dictated
    /// to take the place of a marked part.
    pub fn add(&mut self, info: SegmentInfo, said_again: bool) {
        self.units.retain(|u| u.at.elapsed() < KEPT);
        let tokens = info
            .words
            .iter()
            .enumerate()
            .map(|(i, w)| Token {
                text: w.text.clone(),
                orig: Some((info.id.clone(), i)),
                said_in: None,
                alternatives: w.alternatives.clone(),
            })
            .collect();
        self.units.push(Unit {
            ids: vec![info.id],
            tokens,
            changed: false,
            sent: false,
            replacements: Vec::new(),
            said_again,
            at: Instant::now(),
        });
    }

    /// Whether any word that can still be changed came with alternatives.
    pub fn has_alternatives(&self) -> bool {
        self.units
            .iter()
            .any(|u| !u.sent && u.tokens.iter().any(|t| !t.alternatives.is_empty()))
    }

    /// What else the service heard for `word`, the most likely first (the
    /// last place the word stands wins).
    pub fn alternatives(&self, word: &str) -> Vec<String> {
        let want = plain(word);
        if want.is_empty() {
            return Vec::new();
        }
        self.units
            .iter()
            .rev()
            .filter(|u| !u.sent)
            .flat_map(|u| u.tokens.iter().rev())
            .find(|t| plain(&t.text) == want && !t.alternatives.is_empty())
            .map(|t| t.alternatives.clone())
            .unwrap_or_default()
    }

    /// `from` was changed to `to` in the typed text; `by_segment`: by
    /// saying it again, which gave that segment. False when the words of
    /// `from` stand in no segment that can still be reported.
    pub fn changed(&mut self, from: &str, to: &str, by_segment: Option<&str>) -> bool {
        let want = words(from);
        if want.is_empty() {
            return false;
        }
        // Places to look: every stretch of units that follow each other
        // and can still be changed. The last stretch that holds the words wins.
        let mut stretch_end = self.units.len();
        while stretch_end > 0 {
            let open = |u: &Unit| !u.sent && !u.said_again;
            if !open(&self.units[stretch_end - 1]) {
                stretch_end -= 1;
                continue;
            }
            let mut start = stretch_end - 1;
            while start > 0 && open(&self.units[start - 1]) {
                start -= 1;
            }
            // (unit, token) of every word of the stretch that is a word.
            let flat: Vec<(usize, usize, String)> = (start..stretch_end)
                .flat_map(|u| {
                    self.units[u]
                        .tokens
                        .iter()
                        .enumerate()
                        .map(move |(t, tok)| (u, t, plain(&tok.text)))
                })
                .filter(|(_, _, w)| !w.is_empty())
                .collect();
            let found = (0..=flat.len().saturating_sub(want.len()))
                .rev()
                .find(|&i| flat.len() >= want.len() && flat[i..i + want.len()].iter().map(|f| &f.2).eq(want.iter()));
            if let Some(i) = found {
                let (first, last) = (&flat[i], &flat[i + want.len() - 1]);
                self.apply((first.0, first.1), (last.0, last.1), to, by_segment);
                return true;
            }
            stretch_end = start;
        }
        false
    }

    /// The tokens from `first` to `last` (unit, token; inclusive) become `to`.
    fn apply(&mut self, first: (usize, usize), last: (usize, usize), to: &str, by_segment: Option<&str>) {
        // A change across units: they become one (they follow each other).
        let (u, mut end_token) = (first.0, last.1);
        if last.0 > first.0 {
            end_token += (first.0..last.0).map(|k| self.units[k].tokens.len()).sum::<usize>();
            let merged: Vec<Unit> = self.units.drain(first.0 + 1..=last.0).collect();
            for m in merged {
                self.units[u].ids.extend(m.ids);
                self.units[u].tokens.extend(m.tokens);
                self.units[u].replacements.extend(m.replacements);
            }
        }
        let unit = &mut self.units[u];
        let removed: Vec<Token> = unit
            .tokens
            .splice(
                first.1..=end_token,
                to.split_whitespace().map(|w| Token {
                    text: w.to_string(),
                    orig: None,
                    said_in: by_segment.map(str::to_string),
                    alternatives: Vec::new(),
                }),
            )
            .collect();
        unit.changed = true;
        // Parts said again before whose words are changed once more here.
        let mut earlier: Vec<String> = Vec::new();
        for id in removed.iter().filter_map(|t| t.said_in.clone()) {
            if !earlier.contains(&id) {
                earlier.push(id);
            }
        }
        // One word for one word (a pick from the choices): the new word
        // keeps the choices, with the word it replaced among them, so the
        // person can pick again; the last pick is what goes back.
        if let ([old], false, None) = (removed.as_slice(), to.split_whitespace().nth(1).is_some(), by_segment) {
            if !old.alternatives.is_empty() {
                let mut again = vec![old.text.clone()];
                again.extend(old.alternatives.iter().filter(|a| plain(a) != plain(to)).cloned());
                unit.tokens[first.1].alternatives = again;
            }
        }
        if let Some(by) = by_segment {
            // Which of the service's words were said again, per segment.
            let mut spans: Vec<(String, usize, usize)> = Vec::new();
            for (id, index) in removed.iter().filter_map(|t| t.orig.clone()) {
                match spans.iter_mut().find(|s| s.0 == id) {
                    Some(s) => (s.1, s.2) = (s.1.min(index), s.2.max(index)),
                    None => spans.push((id, index, index)),
                }
            }
            for (segment, start_word, end_word) in spans {
                unit.replacements.push(Replaced {
                    segment,
                    start_word,
                    end_word,
                    by_segment: by.to_string(),
                });
            }
            // Words that had been said again and are said again anew: the
            // words of the service they stood for are now replaced by
            // the new part.
            for r in unit.replacements.iter_mut().filter(|r| earlier.contains(&r.by_segment)) {
                r.by_segment = by.to_string();
            }
            // The part said again is reported with it, as it was said.
            if let Some(b) = self
                .units
                .iter_mut()
                .find(|x| x.said_again && x.ids.first().map(String::as_str) == Some(by))
            {
                b.changed = true;
            }
        }
        // The earlier part itself must not go back as it was heard: the
        // person did not leave it. Changed by a pick or a text model, its
        // own text takes the same change (what was said there was
        // misheard). Said again anew, or changed together with words
        // from elsewhere, it is not reported at all: nobody accepted it.
        let old: Vec<String> = removed
            .iter()
            .map(|t| plain(&t.text))
            .filter(|w| !w.is_empty())
            .collect();
        for id in earlier {
            let Some(part) = self
                .units
                .iter_mut()
                .find(|x| x.said_again && !x.sent && x.ids.first() == Some(&id))
            else {
                continue;
            };
            let place = if by_segment.is_none() && !old.is_empty() {
                let have: Vec<String> = part.tokens.iter().map(|t| plain(&t.text)).collect();
                (0..=have.len().saturating_sub(old.len()))
                    .rev()
                    .find(|&i| have.len() >= old.len() && have[i..i + old.len()] == old[..])
            } else {
                None
            };
            match place {
                Some(i) => {
                    part.tokens.splice(
                        i..i + old.len(),
                        to.split_whitespace().map(|w| Token {
                            text: w.to_string(),
                            orig: None,
                            said_in: None,
                            alternatives: Vec::new(),
                        }),
                    );
                }
                None => part.changed = false,
            }
        }
    }

    /// The segments a correction tool changed together (they go back as
    /// one text).
    pub fn joined(&self) -> Vec<Vec<String>> {
        self.units
            .iter()
            .filter(|u| !u.sent && !u.said_again && u.ids.len() > 1)
            .map(|u| u.ids.clone())
            .collect()
    }

    /// The segments `ids` go back now with their text from the field:
    /// which of their words were said again, and the parts said again
    /// into them, each with its own text (a part said again anew or
    /// changed together with other words is not reported, see
    /// [`Tracker::changed`]). Nothing of them goes back a second time.
    pub fn settle(&mut self, ids: &[String]) -> (Vec<Replaced>, Vec<Feedback>) {
        let mut replacements = Vec::new();
        for u in self
            .units
            .iter_mut()
            .filter(|u| !u.sent && !u.said_again && u.ids.iter().any(|id| ids.contains(id)))
        {
            u.sent = true;
            replacements.append(&mut u.replacements);
        }
        let by: Vec<String> = replacements.iter().map(|r| r.by_segment.clone()).collect();
        let parts = self
            .units
            .iter_mut()
            .filter(|u| u.said_again && !u.sent && u.ids.first().is_some_and(|id| by.contains(id)))
            .filter_map(|u| {
                u.sent = true;
                u.changed.then(|| Feedback {
                    segments: u.ids.clone(),
                    text: u.tokens.iter().map(|t| t.text.as_str()).collect::<Vec<_>>().join(" "),
                    store: true,
                    replacements: Vec::new(),
                })
            })
            .collect();
        (replacements, parts)
    }

    /// Segments whose text could not be told in the field: nothing goes
    /// back for them.
    pub fn drop_segments(&mut self, ids: &[String]) {
        for u in self
            .units
            .iter_mut()
            .filter(|u| !u.said_again && u.ids.iter().any(|id| ids.contains(id)))
        {
            u.sent = true;
        }
    }

    /// What is ready to go back: every changed text not reported yet.
    #[cfg(test)]
    pub fn take(&mut self) -> Vec<Feedback> {
        self.units
            .iter_mut()
            .filter(|u| u.changed && !u.sent)
            .map(|u| {
                u.sent = true;
                Feedback {
                    segments: u.ids.clone(),
                    text: u.tokens.iter().map(|t| t.text.as_str()).collect::<Vec<_>>().join(" "),
                    store: true,
                    replacements: std::mem::take(&mut u.replacements),
                }
            })
            .collect()
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use ikk_stt::WordInfo;

    fn segment(id: &str, words: &[(&str, &[&str])]) -> SegmentInfo {
        SegmentInfo {
            id: id.into(),
            text: words.iter().map(|w| w.0).collect::<Vec<_>>().join(" "),
            words: words
                .iter()
                .map(|(t, alts)| WordInfo {
                    text: t.to_string(),
                    confidence: None,
                    alternatives: alts.iter().map(|a| a.to_string()).collect(),
                })
                .collect(),
        }
    }

    #[test]
    fn a_picked_word_goes_back_with_its_segment_and_nothing_else_does() {
        let mut t = Tracker::default();
        t.add(
            segment(
                "seg_1",
                &[
                    ("Ich", &[]),
                    ("wollte", &[]),
                    ("kurz", &[]),
                    ("mitteilen,", &["mit teilen", "mitzuteilen"]),
                ],
            ),
            false,
        );
        t.add(segment("seg_2", &[("dass", &[]), ("es", &[]), ("klappt.", &[])]), false);
        assert!(t.has_alternatives());
        assert_eq!(
            t.alternatives("Mitteilen"),
            vec!["mit teilen".to_string(), "mitzuteilen".to_string()]
        );
        assert!(t.alternatives("klappt").is_empty());
        // Nothing changed: nothing to report.
        assert!(t.take().is_empty());
        // A first pick, then another one for the same word: the choices
        // are still there (with the first word among them), and the last
        // pick is what goes back.
        assert!(t.changed("mitteilen", "mitzuteilen,", None));
        assert_eq!(
            t.alternatives("mitzuteilen"),
            vec!["mitteilen,".to_string(), "mit teilen".to_string()]
        );
        assert!(t.changed("mitzuteilen", "mitteilen,", None));
        assert!(t.changed("mitteilen", "mitzuteilen,", None));
        let back = t.take();
        assert_eq!(back.len(), 1);
        assert_eq!(back[0].segments, vec!["seg_1".to_string()]);
        assert_eq!(back[0].text, "Ich wollte kurz mitzuteilen,");
        assert!(back[0].store && back[0].replacements.is_empty());
        // Reported once: a later change of the same segment finds nothing.
        assert!(!t.changed("wollte", "will", None));
        assert!(t.take().is_empty());
    }

    #[test]
    fn a_part_said_again_names_the_words_it_replaces() {
        let mut t = Tracker::default();
        t.add(
            segment(
                "seg_1",
                &[
                    ("Ich", &[]),
                    ("wollte", &[]),
                    ("kurs", &[]),
                    ("mit", &[]),
                    ("teilen", &[]),
                ],
            ),
            false,
        );
        t.add(segment("seg_2", &[("kurz", &[]), ("mitteilen", &[])]), true);
        assert!(t.changed("kurs mit teilen", "kurz mitteilen", Some("seg_2")));
        let back = t.take();
        assert_eq!(back.len(), 2);
        assert_eq!(back[0].text, "Ich wollte kurz mitteilen");
        assert_eq!(
            back[0].replacements,
            vec![Replaced {
                segment: "seg_1".into(),
                start_word: 2,
                end_word: 4,
                by_segment: "seg_2".into()
            }]
        );
        assert_eq!(
            (back[1].segments.clone(), back[1].text.as_str()),
            (vec!["seg_2".to_string()], "kurz mitteilen")
        );
    }

    /// A part said again that the person did not leave as it was heard is
    /// never reported with the text that was heard.
    #[test]
    fn a_part_said_again_and_changed_once_more_does_not_go_back_as_heard() {
        // Misheard when said again, then put right by a pick: the part's
        // own text takes the pick.
        let mut t = Tracker::default();
        t.add(
            segment(
                "seg_1",
                &[
                    ("Ich", &[]),
                    ("wollte", &[]),
                    ("kurs", &[]),
                    ("mit", &[]),
                    ("teilen", &[]),
                ],
            ),
            false,
        );
        t.add(segment("seg_2", &[("kurz", &[]), ("mitzuteilen", &[])]), true);
        assert!(t.changed("kurs mit teilen", "kurz mitzuteilen", Some("seg_2")));
        assert!(t.changed("mitzuteilen", "mitteilen", None));
        let back = t.take();
        assert_eq!(back.len(), 2);
        assert_eq!(back[0].text, "Ich wollte kurz mitteilen");
        assert_eq!(
            back[0].replacements,
            vec![Replaced {
                segment: "seg_1".into(),
                start_word: 2,
                end_word: 4,
                by_segment: "seg_2".into()
            }]
        );
        assert_eq!(
            (back[1].segments.clone(), back[1].text.as_str()),
            (vec!["seg_2".to_string()], "kurz mitteilen")
        );

        // Misheard when said again, then said again anew: the first try
        // is not reported, and the replaced words name the second try.
        let mut t = Tracker::default();
        t.add(
            segment(
                "seg_1",
                &[
                    ("Ich", &[]),
                    ("wollte", &[]),
                    ("kurs", &[]),
                    ("mit", &[]),
                    ("teilen", &[]),
                ],
            ),
            false,
        );
        t.add(segment("seg_2", &[("Kurs", &[]), ("mieten", &[])]), true);
        assert!(t.changed("kurs mit teilen", "Kurs mieten", Some("seg_2")));
        t.add(segment("seg_3", &[("kurz", &[]), ("mitteilen", &[])]), true);
        assert!(t.changed("Kurs mieten", "kurz mitteilen", Some("seg_3")));
        let back = t.take();
        assert_eq!(
            back.iter().map(|f| f.segments[0].as_str()).collect::<Vec<_>>(),
            vec!["seg_1", "seg_3"]
        );
        assert_eq!(back[0].text, "Ich wollte kurz mitteilen");
        assert_eq!(
            back[0].replacements,
            vec![Replaced {
                segment: "seg_1".into(),
                start_word: 2,
                end_word: 4,
                by_segment: "seg_3".into()
            }]
        );
        assert_eq!(back[1].text, "kurz mitteilen");

        // Changed together with a word from elsewhere: not reported.
        let mut t = Tracker::default();
        t.add(segment("seg_1", &[("Das", &[]), ("ist", &[]), ("lager", &[])]), false);
        t.add(segment("seg_2", &[("langer", &[])]), true);
        assert!(t.changed("lager", "langer", Some("seg_2")));
        assert!(t.changed("ist langer", "war lange", None));
        let back = t.take();
        assert_eq!(back.len(), 1);
        assert_eq!(
            (back[0].segments.clone(), back[0].text.as_str()),
            (vec!["seg_1".to_string()], "Das war lange")
        );
    }

    #[test]
    fn a_change_across_segments_reports_them_together_and_several_changes_once() {
        let mut t = Tracker::default();
        t.add(segment("seg_1", &[("Das", &[]), ("ist", &[]), ("ein", &[])]), false);
        t.add(segment("seg_2", &[("lager", &[]), ("Satz.", &[])]), false);
        t.add(segment("seg_3", &[("Danke.", &[])]), false);
        // A text model corrected a range that reaches from one segment into the next.
        assert!(t.changed("ein lager Satz", "ein langer Satz.", None));
        // And a word of the first segment is changed before anything is reported.
        assert!(t.changed("Das", "Dies", None));
        let back = t.take();
        assert_eq!(back.len(), 1);
        assert_eq!(back[0].segments, vec!["seg_1".to_string(), "seg_2".to_string()]);
        assert_eq!(back[0].text, "Dies ist ein langer Satz.");
        // What was not touched is not reported, and words that stand nowhere change nothing.
        assert!(!t.changed("gibt es nicht", "x", None));
        assert!(t.take().is_empty());
    }
}
