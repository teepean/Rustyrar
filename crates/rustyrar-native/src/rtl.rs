//! Right-to-left display for Persian and Arabic text.
//!
//! egui draws glyphs one by one, left to right, and has no Arabic letter joining.
//! This module turns logical text into the order egui must draw:
//! 1. each Arabic letter gets its isolated, final, initial or medial form;
//! 2. strong right-to-left and left-to-right runs are put in visual order.
//!
//! Text without Arabic letters is returned unchanged. Text that already holds
//! presentation forms is returned unchanged too, so the step can run twice.

use std::borrow::Cow;

/// True when `c` is an Arabic-script letter or digit.
fn is_arabic(c: char) -> bool {
    matches!(
        c as u32,
        0x0600..=0x06FF | 0x0750..=0x077F | 0x08A0..=0x08FF | 0xFB50..=0xFDFF | 0xFE70..=0xFEFF
    )
}

fn is_presentation_form(c: char) -> bool {
    matches!(c as u32, 0xFB50..=0xFDFF | 0xFE70..=0xFEFF)
}

/// Forms of a letter: isolated, final, initial, medial.
/// A letter that does not join the next letter only uses the first two.
fn forms(c: char) -> Option<(char, char, char, char)> {
    Some(match c {
        '\u{0622}' => ('\u{FE81}', '\u{FE82}', '\u{FE82}', '\u{FE82}'), // آ
        '\u{0623}' => ('\u{FE83}', '\u{FE84}', '\u{FE84}', '\u{FE84}'), // أ
        '\u{0624}' => ('\u{FE85}', '\u{FE86}', '\u{FE86}', '\u{FE86}'), // ؤ
        '\u{0625}' => ('\u{FE87}', '\u{FE88}', '\u{FE88}', '\u{FE88}'), // إ
        '\u{0626}' => ('\u{FE89}', '\u{FE8A}', '\u{FE8B}', '\u{FE8C}'), // ئ
        '\u{0627}' => ('\u{FE8D}', '\u{FE8E}', '\u{FE8E}', '\u{FE8E}'), // ا
        '\u{0628}' => ('\u{FE8F}', '\u{FE90}', '\u{FE91}', '\u{FE92}'), // ب
        '\u{0629}' => ('\u{FE93}', '\u{FE94}', '\u{FE94}', '\u{FE94}'), // ة
        '\u{062A}' => ('\u{FE95}', '\u{FE96}', '\u{FE97}', '\u{FE98}'), // ت
        '\u{062B}' => ('\u{FE99}', '\u{FE9A}', '\u{FE9B}', '\u{FE9C}'), // ث
        '\u{062C}' => ('\u{FE9D}', '\u{FE9E}', '\u{FE9F}', '\u{FEA0}'), // ج
        '\u{062D}' => ('\u{FEA1}', '\u{FEA2}', '\u{FEA3}', '\u{FEA4}'), // ح
        '\u{062E}' => ('\u{FEA5}', '\u{FEA6}', '\u{FEA7}', '\u{FEA8}'), // خ
        '\u{062F}' => ('\u{FEA9}', '\u{FEAA}', '\u{FEAA}', '\u{FEAA}'), // د
        '\u{0630}' => ('\u{FEAB}', '\u{FEAC}', '\u{FEAC}', '\u{FEAC}'), // ذ
        '\u{0631}' => ('\u{FEAD}', '\u{FEAE}', '\u{FEAE}', '\u{FEAE}'), // ر
        '\u{0632}' => ('\u{FEAF}', '\u{FEB0}', '\u{FEB0}', '\u{FEB0}'), // ز
        '\u{0633}' => ('\u{FEB1}', '\u{FEB2}', '\u{FEB3}', '\u{FEB4}'), // س
        '\u{0634}' => ('\u{FEB5}', '\u{FEB6}', '\u{FEB7}', '\u{FEB8}'), // ش
        '\u{0635}' => ('\u{FEB9}', '\u{FEBA}', '\u{FEBB}', '\u{FEBC}'), // ص
        '\u{0636}' => ('\u{FEBD}', '\u{FEBE}', '\u{FEBF}', '\u{FEC0}'), // ض
        '\u{0637}' => ('\u{FEC1}', '\u{FEC2}', '\u{FEC3}', '\u{FEC4}'), // ط
        '\u{0638}' => ('\u{FEC5}', '\u{FEC6}', '\u{FEC7}', '\u{FEC8}'), // ظ
        '\u{0639}' => ('\u{FEC9}', '\u{FECA}', '\u{FECB}', '\u{FECC}'), // ع
        '\u{063A}' => ('\u{FECD}', '\u{FECE}', '\u{FECF}', '\u{FED0}'), // غ
        '\u{0641}' => ('\u{FED1}', '\u{FED2}', '\u{FED3}', '\u{FED4}'), // ف
        '\u{0642}' => ('\u{FED5}', '\u{FED6}', '\u{FED7}', '\u{FED8}'), // ق
        '\u{0643}' => ('\u{FED9}', '\u{FEDA}', '\u{FEDB}', '\u{FEDC}'), // ك
        '\u{0644}' => ('\u{FEDD}', '\u{FEDE}', '\u{FEDF}', '\u{FEE0}'), // ل
        '\u{0645}' => ('\u{FEE1}', '\u{FEE2}', '\u{FEE3}', '\u{FEE4}'), // م
        '\u{0646}' => ('\u{FEE5}', '\u{FEE6}', '\u{FEE7}', '\u{FEE8}'), // ن
        '\u{0647}' => ('\u{FEE9}', '\u{FEEA}', '\u{FEEB}', '\u{FEEC}'), // ه
        '\u{0648}' => ('\u{FEED}', '\u{FEEE}', '\u{FEEE}', '\u{FEEE}'), // و
        '\u{0649}' => ('\u{FEEF}', '\u{FEF0}', '\u{FEF0}', '\u{FEF0}'), // ى
        '\u{064A}' => ('\u{FEF1}', '\u{FEF2}', '\u{FEF3}', '\u{FEF4}'), // ي
        '\u{067E}' => ('\u{FB56}', '\u{FB57}', '\u{FB58}', '\u{FB59}'), // پ
        '\u{0686}' => ('\u{FB7A}', '\u{FB7B}', '\u{FB7C}', '\u{FB7D}'), // چ
        '\u{0698}' => ('\u{FB8A}', '\u{FB8B}', '\u{FB8B}', '\u{FB8B}'), // ژ
        '\u{06A9}' => ('\u{FB8E}', '\u{FB8F}', '\u{FB90}', '\u{FB91}'), // ک
        '\u{06AF}' => ('\u{FB92}', '\u{FB93}', '\u{FB94}', '\u{FB95}'), // گ
        '\u{06CC}' => ('\u{FBFC}', '\u{FBFD}', '\u{FBFE}', '\u{FBFF}'), // ی
        _ => return None,
    })
}

/// True when the letter takes a medial or initial form, so it joins the next letter.
fn joins_next(c: char) -> bool {
    matches!(
        c,
        '\u{0626}'
            | '\u{0628}'
            | '\u{062A}'
            | '\u{062B}'
            | '\u{062C}'
            | '\u{062D}'
            | '\u{062E}'
            | '\u{0633}'
            | '\u{0634}'
            | '\u{0635}'
            | '\u{0636}'
            | '\u{0637}'
            | '\u{0638}'
            | '\u{0639}'
            | '\u{063A}'
            | '\u{0641}'
            | '\u{0642}'
            | '\u{0643}'
            | '\u{0644}'
            | '\u{0645}'
            | '\u{0646}'
            | '\u{0647}'
            | '\u{064A}'
            | '\u{067E}'
            | '\u{0686}'
            | '\u{06A9}'
            | '\u{06AF}'
            | '\u{06CC}'
    )
}

/// The lam-alef ligature: isolated and final forms.
fn lam_alef(next: char) -> Option<(char, char)> {
    Some(match next {
        '\u{0622}' => ('\u{FEF5}', '\u{FEF6}'), // لآ
        '\u{0623}' => ('\u{FEF7}', '\u{FEF8}'), // لأ
        '\u{0625}' => ('\u{FEF9}', '\u{FEFA}'), // لإ
        '\u{0627}' => ('\u{FEFB}', '\u{FEFC}'), // لا
        _ => return None,
    })
}

/// Replaces each Arabic letter with its joined presentation form.
fn join_letters(chars: &[char]) -> Vec<char> {
    let mut out = Vec::with_capacity(chars.len());
    let mut i = 0;
    while i < chars.len() {
        let c = chars[i];
        let connects_prev = i > 0 && joins_next(chars[i - 1]);
        if c == '\u{0644}' && i + 1 < chars.len() {
            if let Some((iso, fin)) = lam_alef(chars[i + 1]) {
                out.push(if connects_prev { fin } else { iso });
                i += 2;
                continue;
            }
        }
        if let Some((iso, fin, ini, med)) = forms(c) {
            if joins_next(c) {
                let connects_next = i + 1 < chars.len() && forms(chars[i + 1]).is_some();
                out.push(match (connects_prev, connects_next) {
                    (true, true) => med,
                    (true, false) => fin,
                    (false, true) => ini,
                    (false, false) => iso,
                });
            } else {
                out.push(if connects_prev { fin } else { iso });
            }
        } else {
            out.push(c);
        }
        i += 1;
    }
    out
}

/// Direction of one character: 1 = right-to-left letter, 2 = left-to-right
/// letter or digit, 0 = neutral (space, punctuation).
fn direction(c: char) -> u8 {
    if is_arabic(c) && !matches!(c as u32, 0x06F0..=0x06F9 | 0x0660..=0x0669) {
        1
    } else if c.is_alphanumeric() {
        2
    } else {
        0
    }
}

/// Puts the joined letters in visual order for a right-to-left paragraph.
fn visual_order(shaped: &[char]) -> Vec<char> {
    let n = shaped.len();
    let raw: Vec<u8> = shaped.iter().map(|&c| direction(c)).collect();
    // Neutrals take the direction of the text around them; else the paragraph
    // direction, which is right-to-left here.
    let mut levels = raw.clone();
    for i in 0..n {
        if raw[i] != 0 {
            continue;
        }
        let left = raw[..i].iter().rev().find(|&&d| d != 0).copied();
        let right = raw[i + 1..].iter().find(|&&d| d != 0).copied();
        levels[i] = match (left, right) {
            (Some(2), Some(2)) => 2,
            _ => 1,
        };
    }
    // Runs of the same direction. For a right-to-left paragraph the runs come
    // out from the last to the first, and each right-to-left run is reversed.
    let mut runs: Vec<(u8, Vec<char>)> = Vec::new();
    for i in 0..n {
        match runs.last_mut() {
            Some((level, chars)) if *level == levels[i] => chars.push(shaped[i]),
            _ => runs.push((levels[i], vec![shaped[i]])),
        }
    }
    let mut out = Vec::with_capacity(n);
    for (level, mut chars) in runs.into_iter().rev() {
        if level == 1 {
            chars.reverse();
        }
        out.extend(chars);
    }
    out
}

/// Text ready for egui. Non-Arabic text is borrowed unchanged.
pub fn display(text: &str) -> Cow<'_, str> {
    if !text.chars().any(is_arabic) || text.chars().any(is_presentation_form) {
        return Cow::Borrowed(text);
    }
    let chars: Vec<char> = text.chars().collect();
    let shaped = join_letters(&chars);
    Cow::Owned(visual_order(&shaped).into_iter().collect())
}

#[cfg(test)]
mod tests {
    use super::*;

    fn shown(text: &str) -> String {
        display(text).into_owned()
    }

    #[test]
    fn plain_text_is_unchanged() {
        assert_eq!(shown("Hello 123"), "Hello 123");
        assert_eq!(shown(""), "");
        assert_eq!(display("Hello"), "Hello");
    }

    #[test]
    fn persian_letters_join_and_run_right_to_left() {
        // سلام: س initial, then the lam-alef ligature, then isolated م. Drawn right to left.
        let expected = "\u{FEE1}\u{FEFC}\u{FEB3}";
        assert_eq!(shown("سلام"), expected);
    }

    #[test]
    fn right_joining_letters_keep_final_form() {
        // در: د and ر do not join the next letter. Visual: ر then د.
        assert_eq!(shown("در"), "\u{FEAD}\u{FEA9}");
        // ژ is right-joining too: final form only after a connected letter.
        assert_eq!(shown("پژ"), "\u{FB8B}\u{FB58}");
    }

    #[test]
    fn lam_alef_uses_the_ligature() {
        // HلA: isolated lam-alef when the previous letter does not connect.
        assert_eq!(shown("لا"), "\u{FEFB}");
        // بلا: ب initial, then the final lam-alef ligature.
        assert_eq!(shown("بلا"), "\u{FEFC}\u{FE91}");
    }

    #[test]
    fn latin_and_digits_stay_left_to_right_inside_persian() {
        // "A سلام": visual order is reversed "سلام", a space, then "A" at the right.
        assert_eq!(shown("A سلام"), "\u{FEE1}\u{FEFC}\u{FEB3} A");
    }

    #[test]
    fn shaping_runs_only_once() {
        let once = shown("سلام");
        assert_eq!(shown(&once), once);
    }

    #[test]
    fn persian_digits_stay_in_order() {
        assert_eq!(shown("۱۲۳"), "۱۲۳");
    }
}
