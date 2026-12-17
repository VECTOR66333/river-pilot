//! Detect a periodic tail in assistant output, independent of model and chunk boundaries.

use crate::{item::Item, responses::StreamEvent};

// Six copies of a paragraph, or a much longer run of a short phrase. Sample
// every 512 normalized bytes, not every token. Keep at most 16 KiB per call.
const COPIES: usize = 6;
const MIN_RUN: usize = 1536;
const MAX_PERIOD: usize = 2048;
const STRIDE: usize = 512;
const WINDOW: usize = COPIES * MAX_PERIOD;
const CAPACITY: usize = 16 * 1024;

#[derive(Default)]
pub(crate) struct Repetition {
    tail: Vec<u8>,
    // Providers can interleave multiple messages before echoing their snapshots.
    streamed: Vec<(String, usize)>,
    deltas_only: bool,
    pub(crate) detected: bool,
}

impl Repetition {
    pub(crate) fn observe(&mut self, event: &StreamEvent) {
        match event {
            StreamEvent::TextDelta { item_id, delta } => self.delta(item_id, delta),
            StreamEvent::ItemDone(item @ Item::Message(message))
                if !self.deltas_only
                    && let Some(mut parts) = item.assistant_parts() =>
            {
                // The final snapshot normally echoes the deltas. Check only
                // the suffix for providers that omit some or all deltas.
                let id = message.id.as_deref().unwrap_or_default();
                let mut skip = self
                    .streamed
                    .iter()
                    .position(|(key, _)| key == id)
                    .map_or(0, |index| self.streamed.swap_remove(index).1);
                self.detected = parts.any(|part| {
                    let suffix = part.get(skip..).unwrap_or_default();
                    skip = skip.saturating_sub(part.len());
                    self.push(suffix)
                });
            }
            StreamEvent::Retry { discard: true, .. } => *self = Self::default(),
            StreamEvent::ItemDone(Item::FunctionCall(_)) => self.tail.clear(),
            _ => {}
        }
    }

    fn delta(&mut self, id: &str, text: &str) {
        if !self.deltas_only {
            if let Some((_, bytes)) = self.streamed.iter_mut().find(|(key, _)| key == id) {
                *bytes += text.len();
            } else if self.streamed.len() < 32 && id.len() <= 1024 {
                self.streamed.push((id.to_owned(), text.len()));
            } else {
                // Bound metadata even on malformed streams with no item ends.
                // Don't mistake their final snapshots for new text.
                self.deltas_only = true;
            }
        }
        self.detected = self.push(text);
    }

    fn push(&mut self, text: &str) -> bool {
        for mut byte in text.bytes() {
            if byte.is_ascii_whitespace() {
                byte = b' ';
                if self.tail.last() == Some(&byte) {
                    continue;
                }
            }
            if self.tail.len() == CAPACITY {
                self.tail.copy_within(CAPACITY - WINDOW.., 0);
                self.tail.truncate(WINDOW);
            }
            self.tail.push(byte);
            let n = self.tail.len();
            if n >= MIN_RUN && n.is_multiple_of(STRIDE) && self.repeating() {
                return true;
            }
        }
        false
    }

    fn repeating(&self) -> bool {
        let n = self.tail.len();
        // Most offsets fail on the last eight bytes. Confirm the entire run
        // byte for byte, including any partial copy at the sampling boundary.
        let limit = MAX_PERIOD.min(n / COPIES);
        let end = &self.tail[n - 8..];
        let candidates = self.tail[n - 8 - limit..n - 1].windows(8).rev();
        for (period, candidate) in (1..).zip(candidates) {
            if candidate != end {
                continue;
            }
            let run = &self.tail[n - MIN_RUN.max(period * COPIES)..];
            if run[period..] == run[..run.len() - period] {
                // Markdown rules, indentation and punctuation alone aren't prose.
                return run[..period]
                    .iter()
                    .any(|b| !b.is_ascii() || b.is_ascii_alphanumeric());
            }
        }
        false
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn catches_a_loop_after_a_prefix_even_inside_one_delta() {
        let phrase = "进度报告：確認してください。 Dernière étape terminée. ";
        let text = format!("Introduction. {}End.", phrase.repeat(40));
        assert!(Repetition::default().push(&text));
        let mut detector = Repetition::default();
        assert!(
            text.chars()
                .any(|c| detector.push(c.encode_utf8(&mut [0; 4])))
        );
    }

    #[test]
    fn checks_long_periods_across_buffer_rollover_and_whitespace_changes() {
        let mut detector = Repetition::default();
        let paragraph = (0..256).map(|n| format!("{n:07} ")).collect::<String>();
        assert_eq!(paragraph.len(), MAX_PERIOD);
        for i in 0..2000 {
            assert!(!detector.push(&format!("unique line {i}\n")));
        }
        for _ in 0..COPIES - 1 {
            assert!(!detector.push(&paragraph));
        }
        assert!(detector.push(&paragraph.replace(' ', "\n  ").repeat(2)));
        assert!(detector.tail.capacity() <= CAPACITY);
    }

    #[test]
    fn allows_formatting_short_quotes_and_similar_but_changing_code() {
        let mut detector = Repetition::default();
        assert!(!detector.push(&"|---|---|\n".repeat(3000)));
        assert!(!detector.push(&"A short refrain. ".repeat(8)));
        for i in 0..2000 {
            assert!(!detector.push(&format!("    let row_{i} = calculate(input, offset);\n")));
        }
        detector.tail.clear();
        assert!(!detector.push(&"abc ".repeat(MIN_RUN / 4 - 1)));
        assert!(detector.push("abc "));
    }
}
