//! Text services supply NFC input, grapheme clusters, folded letters and
//! tokenizer boundaries. Keep the code and trimming decisions portable.
use crate::operation_codes::{
    OperationCodeTable, HANGUL_FIRST, HANGUL_LAST, HAN_FIRST, HAN_LAST, KANA_FIRST, KANA_LAST,
};
use std::ops::Range;

pub(super) fn han(c: char) -> bool {
    (HAN_FIRST..=HAN_LAST).contains(&(c as u32))
}

pub(super) fn kana(c: char) -> bool {
    (KANA_FIRST..=KANA_LAST).contains(&(c as u32))
}

pub(super) fn cjk(c: char) -> bool {
    han(c) || kana(c) || (HANGUL_FIRST..=HANGUL_LAST).contains(&(c as u32))
}

pub fn codename(nfc: &str) -> String {
    let is_han = |c: char| han(c) || ('\u{f900}'..='\u{faff}').contains(&c);
    let is_kana = |c: char| kana(c) || ('\u{31f0}'..='\u{31ff}').contains(&c);
    let is_hangul = |c: char| {
        (HANGUL_FIRST..=HANGUL_LAST).contains(&(c as u32))
            || matches!(c, '\u{1100}'..='\u{11ff}' | '\u{3130}'..='\u{318f}')
    };
    if nfc.chars().any(is_kana) {
        let kept: String = nfc
            .chars()
            .filter(|&c| is_kana(c) || is_han(c))
            .take(10)
            .collect();
        // Once the last kana is truncated, only the two-Han rule remains.
        if kept.chars().any(is_kana) {
            kept
        } else {
            kept.chars().take(2).collect()
        }
    } else if nfc.chars().any(is_hangul) {
        nfc.chars().filter(|&c| is_hangul(c)).take(10).collect()
    } else if nfc.chars().any(is_han) {
        nfc.chars().filter(|&c| is_han(c)).take(2).collect()
    } else {
        nfc.chars()
            .filter(char::is_ascii_alphanumeric)
            .take(14)
            .collect()
    }
}

/// The scalar limit is never allowed to split a user-visible character.
pub fn sanitized(clusters: &[&str], limit: usize) -> String {
    let mut result = String::new();
    let mut remaining = limit;
    for &cluster in clusters {
        if cluster.chars().any(char::is_control) || (result.is_empty() && cluster.trim().is_empty())
        {
            continue;
        }
        let Some(left) = remaining.checked_sub(cluster.chars().count()) else {
            break;
        };
        result.push_str(cluster);
        remaining = left;
    }
    result.truncate(result.trim_end().len());
    result
}

pub(super) fn valid(text: &str, limit: usize) -> bool {
    !text.is_empty()
        && text.trim() == text
        && text.chars().count() <= limit
        && !text.chars().any(char::is_control)
}

/// MapOperationCode.make. CJK tokenizer ranges are UTF-8 byte ranges in
/// the title, supplied in order. Only consecutive Latin/digit runs join.
pub fn assignment_code(
    title: &str,
    table: &OperationCodeTable,
    tokens: &[Range<usize>],
    fold: impl Fn(char) -> Option<u8>,
) -> [u8; 2] {
    let initial = |c: char| {
        let letter = if cjk(c) {
            table.table_initial(c as u32)
        } else if c.is_ascii() {
            Some(c.to_ascii_uppercase() as u8)
        } else {
            fold(c)
        };
        letter.filter(u8::is_ascii_uppercase)
    };
    let mut result = [b'X'; 2];
    if !title.chars().any(cjk) {
        let letters = title
            .split_whitespace()
            .filter_map(|word| word.chars().next().and_then(initial));
        for (slot, letter) in result.iter_mut().zip(letters) {
            *slot = letter;
        }
        return result;
    }
    let mut words: Vec<Range<usize>> = Vec::new();
    let mut join_at = None;
    for token in tokens {
        let Some(text) = title.get(token.clone()) else {
            continue;
        };
        let mut chars = text.char_indices().peekable();
        while let Some((start, c)) = chars.next() {
            let east = cjk(c);
            while chars.peek().is_some_and(|(_, c)| cjk(*c) == east) {
                chars.next();
            }
            let end = chars.peek().map_or(text.len(), |(i, _)| *i);
            let part = &text[start..end];
            let range = token.start + start..token.start + end;
            let joins = !east && part.chars().all(char::is_alphanumeric);
            if joins && join_at == Some(range.start) {
                if let Some(last) = words.last_mut() {
                    last.end = range.end;
                }
            } else if part.chars().any(char::is_alphanumeric) {
                words.push(range.clone());
            }
            join_at = joins.then_some(range.end);
        }
    }
    if words.len() < 2 {
        let text = words.first().map_or(title, |r| &title[r.clone()]);
        for (slot, letter) in result.iter_mut().zip(text.chars().filter_map(initial)) {
            *slot = letter;
        }
    } else {
        let letters = words
            .iter()
            .take(2)
            .filter_map(|r| title[r.clone()].chars().find_map(initial));
        for (slot, letter) in result.iter_mut().zip(letters) {
            *slot = letter;
        }
    }
    result
}
