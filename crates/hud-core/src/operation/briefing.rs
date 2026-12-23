//! MapOperationBriefingText and MapOperationBriefingTimeline. The UI
//! supplies localized words, grapheme segmentation and shaped widths.
use super::text::{cjk, han, kana};

#[derive(Debug, Clone, Copy)]
pub struct Words<'a> {
    pub operation: &'a str,
    pub codename: &'a str,
    pub title: &'a str,
    pub chinese: bool,
    pub redacted: bool,
}

#[derive(Debug, Clone, PartialEq)]
pub struct TitleLine {
    pub text: String,
    pub size: f64,
    pub latin: bool,
    pub x: f64,
    pub y: f64,
}

fn halves(items: &[&str], separator: &str) -> Option<(String, String)> {
    if items.len() < 2 {
        return None;
    }
    let (a, b) = items.split_at(items.len().div_ceil(2));
    Some((a.join(separator), b.join(separator)))
}

/// Redaction receives the localized replacement in codename. It never
/// splits a name or falls back to the unredacted title.
pub fn title_lines(
    words: Words<'_>,
    clusters: impl for<'a> Fn(&'a str) -> Vec<&'a str>,
) -> Vec<TitleLine> {
    let name = words.codename.trim();
    let han_only = |text: &str| text.chars().any(han) && !text.chars().any(kana);
    let split = if words.redacted {
        None
    } else if han_only(name) {
        halves(&clusters(name), "")
    } else if name.is_empty() && words.chinese {
        let title = words.title.trim().to_uppercase();
        halves(&title.split_whitespace().collect::<Vec<_>>(), " ").or_else(|| {
            if han_only(&title) {
                halves(&clusters(&title), "")
            } else {
                None
            }
        })
    } else {
        None
    };
    let side = split.is_some();
    let (left, right) = split.unwrap_or_else(|| {
        let second = if name.is_empty() && !words.redacted {
            words.title.split_whitespace().next().unwrap_or("")
        } else {
            name
        };
        (words.operation.to_owned(), second.to_uppercase())
    });
    let line = |text: String, width: f64| {
        let latin = !text.chars().any(cjk);
        let count = clusters(&text).len().max(1) as f64;
        let size = if latin {
            (width / (count * 0.55).max(1.0)).min(130.0)
        } else {
            (width / count).min(190.0)
        };
        TitleLine {
            text,
            size,
            latin,
            x: 425.0,
            y: 400.0,
        }
    };
    let mut a = line(left, if side { 380.0 } else { 700.0 });
    let mut b = line(right, if side { 380.0 } else { 640.0 });
    if side {
        let size = a.size.min(b.size);
        a.size = size;
        b.size = size;
        a.x -= 215.0;
        b.x += 215.0;
        a.y += size * 0.36;
        b.y = a.y;
    } else {
        a.y -= b.size * 0.12 + 10.0;
        b.y += b.size * (1.0 - 0.12) + 10.0;
    }
    [a, b].into_iter().filter(|l| !l.text.is_empty()).collect()
}

fn particle(word: &str) -> bool {
    matches!(
        word,
        "を" | "の"
            | "に"
            | "は"
            | "が"
            | "へ"
            | "と"
            | "で"
            | "も"
            | "や"
            | "から"
            | "まで"
            | "より"
            | "する"
            | "します"
            | "した"
            | "して"
            | "です"
            | "ます"
            | "은"
            | "는"
            | "이"
            | "가"
            | "을"
            | "를"
            | "의"
            | "에"
            | "에서"
            | "로"
            | "으로"
            | "와"
            | "과"
            | "도"
            | "만"
            | "하다"
            | "합니다"
    )
}

/// Boundaries are (grapheme offset, following token). Prefer a space near
/// the middle, otherwise a word boundary that does not strand a particle.
pub fn wrap(clusters: &[&str], width_em: f64, boundaries: &[(usize, &str)]) -> Vec<String> {
    if width_em >= 8.5 {
        let distance = |&i: &usize| (2 * i).abs_diff(clusters.len());
        let space = (1..clusters.len())
            .filter(|&i| clusters[i] == " ")
            .min_by_key(distance);
        let cut = space.or_else(|| {
            boundaries
                .iter()
                .filter(|&&(i, word)| i > 0 && i < clusters.len() && !particle(word))
                .map(|&(i, _)| i)
                .min_by_key(distance)
        });
        if let Some(i) = cut {
            let next = i + usize::from(space.is_some());
            return vec![clusters[..i].concat(), clusters[next..].concat()];
        }
    }
    vec![clusters.concat()]
}

pub fn tag(clusters: &[&str], redacted: bool) -> Option<String> {
    if redacted {
        None
    } else if clusters.len() > 18 {
        Some(clusters[..17].concat() + "…")
    } else {
        Some(clusters.concat())
    }
}

pub fn timer_width(time: &str) -> f64 {
    time.chars()
        .map(|c| if c == ':' { 0.6 * 0.45 } else { 0.6 })
        .sum()
}

pub const OPENING: f64 = 2.7;
pub const SHOT: f64 = 2.3;

#[derive(Debug, Clone, PartialEq)]
pub struct Timing {
    pub end: f64,
    pub overview: f64,
    pub title_visible: bool,
    /// After the opening, (shot index, raw glide fraction); the native
    /// camera keeps easing and drifting past the end of the glide.
    pub glide: Option<(usize, f64)>,
    pub tile_reveal: f32,
    pub sites: Vec<Option<f32>>,
}

/// A site for each of the operation's checklist items.
pub fn timing(t: f64, count: usize) -> Option<Timing> {
    if !t.is_finite() || count > super::MAX_ITEMS {
        return None;
    }
    let overview = OPENING + count as f64 * SHOT;
    let glide = (t >= OPENING).then(|| {
        let i = (((t - OPENING) / SHOT) as usize).min(count);
        let duration = if i < count { 0.8 } else { 0.7 };
        (i, (t - OPENING - i as f64 * SHOT) / duration)
    });
    let sites = (0..count)
        .map(|i| {
            let start = OPENING + i as f64 * SHOT + 0.6;
            (t >= start).then(|| ((t - start) / 0.75).min(1.0) as f32)
        })
        .collect();
    Some(Timing {
        end: overview + 2.0,
        overview,
        title_visible: t <= OPENING,
        glide,
        tile_reveal: ((t - 0.15) / 1.5).clamp(0.0, 1.0) as f32,
        sites,
    })
}
