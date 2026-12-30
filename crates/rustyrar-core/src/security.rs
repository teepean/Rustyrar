use std::borrow::Cow;
use std::path::{Component, Path};

use crate::RustyRarError;

/// Check an untrusted archive entry path and return it as a clean path below the destination.
///
/// Zip-Slip protection, together with `Extractor`, which looks for links on the disk: the
/// rules of `normalize_archive_entry_path` hold, and the path must not be empty.
///
/// Names of Windows devices are not unsafe: `Extractor` skips them where they are not files.
pub(crate) fn clean_entry_path(raw_entry_path: &str) -> Result<String, RustyRarError> {
    let rel = normalize_archive_entry_path(raw_entry_path)?;
    if rel.is_empty() {
        return Err(RustyRarError::UnsafePath {
            entry: raw_entry_path.to_owned(),
            reason: "empty entry path".to_owned(),
        });
    }
    Ok(rel)
}

/// Normalize an archive entry path into clean forward-slash relative segments.
/// Rejects path traversal (`..`), absolute paths, drive letters (on Windows any `:`), and NUL bytes.
///
/// Listing, testing, preview and extraction all use this, so they agree on what is unsafe.
pub fn normalize_archive_entry_path(raw: &str) -> Result<String, RustyRarError> {
    normalize_for(raw, cfg!(windows))
}

/// `windows` is a parameter so that the Windows rule can be tested on every system.
fn normalize_for(raw: &str, windows: bool) -> Result<String, RustyRarError> {
    if raw.contains('\0') {
        return Err(RustyRarError::UnsafePath {
            entry: raw.to_owned(),
            reason: "contains NUL byte".to_owned(),
        });
    }

    let slash_norm = raw.replace('\\', "/");
    let trimmed = slash_norm.trim_end_matches('/');

    // Reject explicit Windows drive prefixes like "C:" or UNC "//server/share" even on Linux hosts.
    if slash_norm.starts_with('/')
        || slash_norm.starts_with("//")
        || (slash_norm.as_bytes().get(1) == Some(&b':')
            && slash_norm
                .as_bytes()
                .first()
                .is_some_and(u8::is_ascii_alphabetic))
    {
        return Err(RustyRarError::UnsafePath {
            entry: raw.to_owned(),
            reason: "absolute or drive-qualified path is forbidden".to_owned(),
        });
    }

    let mut clean_parts: Vec<&str> = Vec::new();
    for comp in Path::new(trimmed).components() {
        match comp {
            Component::Normal(seg) => {
                let s = seg.to_str().ok_or_else(|| RustyRarError::UnsafePath {
                    entry: raw.to_owned(),
                    reason: "non-UTF-8 path segment".to_owned(),
                })?;
                if s == ".." {
                    return Err(RustyRarError::UnsafePath {
                        entry: raw.to_owned(),
                        reason: "parent directory traversal ('..') is forbidden".to_owned(),
                    });
                }
                if !s.is_empty() && s != "." {
                    clean_parts.push(s);
                }
            }
            Component::CurDir => {}
            Component::ParentDir => {
                return Err(RustyRarError::UnsafePath {
                    entry: raw.to_owned(),
                    reason: "parent directory traversal ('..') is forbidden".to_owned(),
                });
            }
            Component::RootDir | Component::Prefix(_) => {
                return Err(RustyRarError::UnsafePath {
                    entry: raw.to_owned(),
                    reason: "root or prefix component is forbidden".to_owned(),
                });
            }
        }
    }

    // Double-check split segments directly in case platform Path::components treated backslashes differently.
    for raw_seg in trimmed.split('/') {
        if raw_seg == ".." {
            return Err(RustyRarError::UnsafePath {
                entry: raw.to_owned(),
                reason: "parent directory traversal ('..') is forbidden".to_owned(),
            });
        }
        // Joining a part like `C:evil.txt` replaces the whole path on Windows, wherever it is in
        // the name. `file.txt:stream` would write to an alternate data stream, and
        // `a.exe:Zone.Identifier` replace the Mark of the Web of `a.exe`.
        if windows && raw_seg.contains(':') {
            return Err(RustyRarError::UnsafePath {
                entry: raw.to_owned(),
                reason: format!("':' in '{raw_seg}' is forbidden on Windows"),
            });
        }
    }

    Ok(clean_parts.join("/"))
}

/// Marks that change the direction of the text after them (embeddings, overrides and isolates).
/// They are invisible: `invoice\u{202E}fdp.exe` is shown as `invoiceexe.pdf`. The plain marks
/// U+200E, U+200F and U+061C occur in normal Arabic and Hebrew names and cannot do this.
fn is_direction_control(c: char) -> bool {
    matches!(c, '\u{202A}'..='\u{202E}' | '\u{2066}'..='\u{2069}')
}

/// Whether a file name can look like another one because of hidden direction marks.
pub fn has_hidden_direction(name: &str) -> bool {
    name.contains(is_direction_control)
}

/// The name with every hidden direction mark written out, for example `[U+202E]`.
/// Only for display: the entry keeps its real name.
pub fn visible_name(name: &str) -> Cow<'_, str> {
    if !has_hidden_direction(name) {
        return Cow::Borrowed(name);
    }
    let mut out = String::with_capacity(name.len() + 8);
    for c in name.chars() {
        if is_direction_control(c) {
            out.push_str(&format!("[U+{:04X}]", c as u32));
        } else {
            out.push(c);
        }
    }
    Cow::Owned(out)
}

/// Whether Windows keeps this name for a device, whatever comes after a `.`.
pub(crate) fn is_windows_reserved_name(segment: &str) -> bool {
    // Windows ignores spaces at the end.
    let stem = segment.split('.').next().unwrap_or(segment).trim_end_matches(' ');
    let upper = stem.to_ascii_uppercase();
    if matches!(upper.as_str(), "CON" | "PRN" | "AUX" | "NUL" | "CONIN$" | "CONOUT$") {
        return true;
    }
    let number = upper.strip_prefix("COM").or_else(|| upper.strip_prefix("LPT"));
    let mut number = number.unwrap_or_default().chars();
    // Windows takes these small digits for the others.
    matches!((number.next(), number.next()), (Some('1'..='9' | '¹' | '²' | '³'), None))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn hidden_direction_marks_are_written_out() {
        assert!(has_hidden_direction("invoice\u{202E}fdp.exe"));
        assert_eq!(visible_name("invoice\u{202E}fdp.exe"), "invoice[U+202E]fdp.exe");
        assert_eq!(visible_name("a\u{2066}b\u{2069}.txt"), "a[U+2066]b[U+2069].txt");
        for plain in ["報告.pdf", "تقرير\u{200F}.pdf", "\u{200E}שלום.txt", "👩\u{200D}💻.png"] {
            assert!(!has_hidden_direction(plain), "{plain}");
            assert_eq!(visible_name(plain), plain);
        }
    }

    #[test]
    fn rejects_zip_slip_variants() {
        let bad_cases = [
            "../evil.txt",
            "a/../../evil.txt",
            "..\\..\\Windows\\System32\\cmd.exe",
            "/etc/passwd",
            "C:\\Users\\victim\\bad.txt",
            "D:relative_drive.txt",
            "//server/share/file.txt",
            "foo\0bar.txt",
        ];
        for bad in bad_cases {
            let res = clean_entry_path(bad);
            assert!(res.is_err(), "expected Zip-Slip rejection for '{bad}'");
        }
    }

    /// On Windows, `C:evil.txt` anywhere in a name replaces the whole path when it is joined.
    #[test]
    fn colon_in_any_segment_is_unsafe_on_windows_only() {
        for name in ["ab:c", "a/C:evil.txt", "./C:/evil.txt", "a\\C:evil.txt", "a/file.txt:stream", "a.exe:Zone.Identifier", "docs/a.exe::$DATA"] {
            let res = normalize_for(name, true);
            assert!(matches!(res, Err(RustyRarError::UnsafePath { .. })), "'{name}' on Windows");
            assert!(normalize_for(name, false).is_ok(), "'{name}' elsewhere");
        }
        assert_eq!(normalize_for("a/plain.txt", true).unwrap(), "a/plain.txt");
    }

    #[test]
    fn names_of_windows_devices_are_known_but_not_unsafe() {
        for name in ["CON", "nul.txt", "aux.c", "Prn.tar.gz", "com1", "LPT9.x", "COM²", "nul .x", "conin$"] {
            assert!(is_windows_reserved_name(name), "{name}");
            assert_eq!(clean_entry_path(&format!("d/{name}")).unwrap(), format!("d/{name}"));
        }
        for name in ["console", "com", "com0", "com10", "lpt", "a.con", "auxiliary", "nul-", "", "²"] {
            assert!(!is_windows_reserved_name(name), "{name}");
        }
    }

    #[test]
    fn accepts_safe_nested_paths() {
        let clean = |raw| clean_entry_path(raw).unwrap();
        assert_eq!(clean("./crates/core/src/lib.rs"), "crates/core/src/lib.rs");
        assert_eq!(clean("docs\\readme.md"), "docs/readme.md");
    }
}
