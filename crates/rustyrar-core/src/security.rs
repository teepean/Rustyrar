use std::path::{Component, Path};

use crate::RustyRarError;

/// Check an untrusted archive entry path and return it as a clean path below the destination.
///
/// Zip-Slip protection, together with `Extractor`, which looks for links on the disk:
/// - Rejects NUL bytes, drive prefixes (`C:\`; on Windows any `:`), UNC prefixes (`\\host\share`), root `/`, and `..`.
/// - Normalizes Windows and POSIX separators (`\` -> `/`).
/// - Rejects Windows reserved device names (`CON`, `NUL`, `COM1`, etc.).
pub(crate) fn clean_entry_path(raw_entry_path: &str) -> Result<String, RustyRarError> {
    clean_entry_path_for(raw_entry_path, cfg!(windows))
}

/// `windows` is a parameter so that the Windows rule can be tested on every system.
fn clean_entry_path_for(raw_entry_path: &str, windows: bool) -> Result<String, RustyRarError> {
    let rel = normalize_archive_entry_path(raw_entry_path)?;
    if rel.is_empty() {
        return Err(RustyRarError::UnsafePath {
            entry: raw_entry_path.to_owned(),
            reason: "empty entry path".to_owned(),
        });
    }

    for segment in rel.split('/') {
        // Joining a part like `C:evil.txt` replaces the whole path on Windows, wherever it is in
        // the name. `file.txt:stream` would write to an alternate data stream.
        if windows && segment.contains(':') {
            return Err(RustyRarError::UnsafePath {
                entry: raw_entry_path.to_owned(),
                reason: format!("':' in '{segment}' is forbidden on Windows"),
            });
        }
        if is_windows_reserved_name(segment) {
            return Err(RustyRarError::UnsafePath {
                entry: raw_entry_path.to_owned(),
                reason: format!("reserved Windows device name '{segment}'"),
            });
        }
    }
    Ok(rel)
}

/// Normalize an archive entry path into clean forward-slash relative segments.
/// Rejects path traversal (`..`), absolute paths, drive letters, and NUL bytes.
pub fn normalize_archive_entry_path(raw: &str) -> Result<String, RustyRarError> {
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
    }

    Ok(clean_parts.join("/"))
}

fn is_windows_reserved_name(segment: &str) -> bool {
    let stem = segment.split('.').next().unwrap_or(segment);
    let upper = stem.to_ascii_uppercase();
    matches!(
        upper.as_str(),
        "CON"
            | "PRN"
            | "AUX"
            | "NUL"
            | "COM1"
            | "COM2"
            | "COM3"
            | "COM4"
            | "COM5"
            | "COM6"
            | "COM7"
            | "COM8"
            | "COM9"
            | "LPT1"
            | "LPT2"
            | "LPT3"
            | "LPT4"
            | "LPT5"
            | "LPT6"
            | "LPT7"
            | "LPT8"
            | "LPT9"
    )
}

#[cfg(test)]
mod tests {
    use super::*;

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
            "dir/CON.txt",
            "nul",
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
        for name in ["a/C:evil.txt", "./C:/evil.txt", "a\\C:evil.txt", "a/file.txt:stream"] {
            let res = clean_entry_path_for(name, true);
            assert!(matches!(res, Err(RustyRarError::UnsafePath { .. })), "'{name}' on Windows");
            assert!(clean_entry_path_for(name, false).is_ok(), "'{name}' elsewhere");
        }
        assert_eq!(clean_entry_path_for("a/plain.txt", true).unwrap(), "a/plain.txt");
    }

    #[test]
    fn accepts_safe_nested_paths() {
        let clean = |raw| clean_entry_path(raw).unwrap();
        assert_eq!(clean("./crates/core/src/lib.rs"), "crates/core/src/lib.rs");
        assert_eq!(clean("docs\\readme.md"), "docs/readme.md");
    }
}
