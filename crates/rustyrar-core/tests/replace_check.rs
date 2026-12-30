//! A file that may be replaced is asked about once more, immediately before that happens.

use rustyrar_core::extract_out::{ConflictHandler, EntryMeta, Extractor, ReplaceCheck};
use rustyrar_core::{
    ArchiveFormat, CancelToken, ConflictChoice, OperationSummary, ProgressTracker, RustyRarError,
};
#[cfg(unix)]
use rustyrar_core::{ExtractOptions, ExtractTarget, extract_archive_checked};
use std::fs;
use std::io::Write;
#[cfg(unix)]
use std::panic::{AssertUnwindSafe, catch_unwind};
use std::path::{Path, PathBuf};
use std::sync::Mutex;
use std::sync::atomic::{AtomicBool, AtomicUsize, Ordering};
use tempfile::TempDir;

struct Fixture {
    _tmp: TempDir,
    parent: PathBuf,
    dest: PathBuf,
    tracker: ProgressTracker,
    cancel: CancelToken,
}

impl Fixture {
    /// The files in the destination have their own name as content.
    fn new(files: &[&str]) -> Self {
        let tmp = TempDir::new().unwrap();
        let parent = tmp.path().to_path_buf();
        let dest = parent.join("dest");
        fs::create_dir(&dest).unwrap();
        for name in files {
            fs::write(dest.join(name), format!("old {name}")).unwrap();
        }
        Self {
            _tmp: tmp,
            parent,
            dest,
            tracker: ProgressTracker::noop("extract"),
            cancel: CancelToken::new(),
        }
    }

    fn open<'a>(
        &'a self,
        overwrite: bool,
        ask: Option<ConflictHandler<'a>>,
        check: Option<ReplaceCheck<'a>>,
    ) -> Extractor<'a> {
        Extractor::new(&self.dest, overwrite, ask, &self.tracker, &self.cancel)
            .unwrap()
            .with_replace_check(check)
    }

    fn read(&self, name: &str) -> String {
        fs::read_to_string(self.dest.join(name)).unwrap()
    }

    /// Another file takes the name, as when an editor saves. It has another length than the ones
    /// before, which is all that shows it where files are identified by their path.
    fn swap(&self, name: &str) {
        let new = self.parent.join("saved");
        fs::write(&new, "the user's").unwrap();
        fs::rename(new, self.dest.join(name)).unwrap();
    }

    /// Every name in the destination, sorted. Also shows left-over temporary files.
    fn names(&self) -> Vec<String> {
        let mut names: Vec<String> = fs::read_dir(&self.dest)
            .unwrap()
            .map(|e| e.unwrap().file_name().into_string().unwrap())
            .collect();
        names.sort();
        names
    }
}

fn put(ex: &Extractor<'_>, name: &str, text: &str) {
    let mut out = ex.file(name, EntryMeta::default()).unwrap().unwrap();
    out.write_all(text.as_bytes()).unwrap();
    out.commit().unwrap();
}

fn done(ex: Extractor<'_>) -> OperationSummary {
    ex.finish(ArchiveFormat::Tar, 1).unwrap()
}

#[cfg(unix)]
fn skipped(summary: &OperationSummary) -> Vec<&str> {
    summary.skipped.iter().map(|s| s.path.as_str()).collect()
}

fn replace(_: &Path) -> ConflictChoice {
    ConflictChoice::Replace
}
/// What an entry can be. Links are not created on Windows.
const KINDS: &[&str] = if cfg!(unix) {
    &["file", "soft", "hard"]
} else {
    &["file"]
};

fn refuse(_: &Path) -> bool {
    false
}

// ---- Files ----

/// A single Replace, and Replace for all as the CLI has it.
#[test]
fn a_refused_file_is_kept_and_the_new_one_gets_a_number() {
    for (overwrite, ask) in [(false, Some(&replace as ConflictHandler<'_>)), (true, None)] {
        let fx = Fixture::new(&["a.txt", "b.txt"]);
        let asked = Mutex::new(Vec::new());
        let check = |p: &Path| {
            // The old file is still there, and the new one is complete.
            assert_eq!(
                fs::read_to_string(p).unwrap(),
                format!("old {}", p.file_name().unwrap().display())
            );
            asked.lock().unwrap().push(p.to_path_buf());
            p.ends_with("b.txt")
        };
        let ex = fx.open(overwrite, ask, Some(&check));
        let mut out = ex.file("a.txt", EntryMeta::default()).unwrap().unwrap();
        out.write_all(b"new").unwrap();
        assert!(
            asked.lock().unwrap().is_empty(),
            "asked when it is put in place, not before"
        );
        out.commit().unwrap();
        put(&ex, "b.txt", "new");
        put(&ex, "free.txt", "new");
        let summary = done(ex);
        assert_eq!(
            *asked.lock().unwrap(),
            [fx.dest.join("a.txt"), fx.dest.join("b.txt")]
        );
        assert_eq!(
            (fx.read("a.txt"), fx.read("a 2.txt")),
            ("old a.txt".into(), "new".into())
        );
        assert_eq!(fx.read("b.txt"), "new");
        assert_eq!(fx.names(), ["a 2.txt", "a.txt", "b.txt", "free.txt"]);
        // As for Keep Both.
        assert!(summary.skipped.is_empty());
        assert_eq!(summary.files_processed, 3);
    }
}

#[test]
fn a_taken_number_is_passed_over() {
    let fx = Fixture::new(&["a.txt", "a 2.txt"]);
    let ex = fx.open(true, None, Some(&refuse));
    put(&ex, "a.txt", "new");
    done(ex);
    assert_eq!(fx.read("a 2.txt"), "old a 2.txt");
    assert_eq!(fx.read("a 3.txt"), "new");
    assert_eq!(fx.names().len(), 3);
}

/// Also for Keep Both itself, which has the same rule.
#[test]
#[cfg(unix)]
fn a_name_too_long_for_a_number_is_skipped_and_reported() {
    let name = "n".repeat(255);
    let keep_both = |_: &Path| ConflictChoice::KeepBoth;
    let asks: [(ConflictHandler<'_>, Option<ReplaceCheck<'_>>); 2] =
        [(&replace, Some(&refuse)), (&keep_both, None)];
    for (ask, check) in asks {
        for kind in ["file", "soft", "hard"] {
            let fx = Fixture::new(&[&name]);
            let ex = fx.open(false, Some(ask), check);
            put(&ex, "t", "new");
            match kind {
                "file" => put(&ex, &name, "new"),
                "soft" => ex.symlink(&name, "t").unwrap(),
                _ => ex.hardlink(&name, "t").unwrap(),
            }
            let summary = done(ex);
            assert_eq!(skipped(&summary), [name.as_str()], "{kind}");
            assert_eq!(summary.files_processed, 1, "{kind}");
            assert_eq!(fx.read(&name), format!("old {name}"), "{kind}");
            assert_eq!(fx.names(), [name.as_str(), "t"], "{kind}");
        }
    }
}

#[test]
fn nobody_is_asked_without_a_replacement() {
    let fx = Fixture::new(&["skip", "both"]);
    let ask = |p: &Path| {
        if p.ends_with("skip") {
            ConflictChoice::Skip
        } else {
            ConflictChoice::KeepBoth
        }
    };
    let check = |p: &Path| -> bool { panic!("asked about {}", p.display()) };
    let ex = fx.open(false, Some(&ask), Some(&check));
    put(&ex, "free", "new");
    put(&ex, "both", "new");
    assert!(ex.file("skip", EntryMeta::default()).unwrap().is_none());
    done(ex);
    assert_eq!(fx.names(), ["both", "both 2", "free", "skip"]);
}

/// The file goes away while the caller is asked, so its name is free.
#[test]
fn a_file_removed_during_the_check_leaves_its_name() {
    let fx = Fixture::new(&["a"]);
    let asked = AtomicBool::new(false);
    let check = |p: &Path| {
        asked.store(true, Ordering::SeqCst);
        fs::remove_file(p).unwrap();
        true
    };
    let ex = fx.open(true, None, Some(&check));
    put(&ex, "a", "new");
    done(ex);
    assert!(asked.load(Ordering::SeqCst));
    assert_eq!(fx.read("a"), "new");
    assert_eq!(fx.names(), ["a"]);
}

/// A pause must not open a gap between the answer and the replacement.
#[test]
fn a_pause_does_not_separate_the_check_from_the_replacement() {
    let fx = Fixture::new(&["a"]);
    let check = |_: &Path| {
        fx.cancel.pause();
        true
    };
    let ex = fx.open(true, None, Some(&check));
    // Would never return.
    put(&ex, "a", "new");
    assert!(fx.cancel.is_paused());
    fx.cancel.resume();
    done(ex);
    assert_eq!(fx.read("a"), "new");
}

// ---- The same name twice ----

/// The first version can be in use already, so it is asked about too.
#[test]
fn an_entry_that_comes_twice_asks_before_it_replaces_the_first() {
    for allowed in [true, false] {
        let fx = Fixture::new(&[]);
        let asked = AtomicUsize::new(0);
        let check = |_: &Path| {
            asked.fetch_add(1, Ordering::SeqCst);
            allowed
        };
        let ex = fx.open(false, None, Some(&check));
        for text in ["one", "two", "three"] {
            put(&ex, "a", text);
        }
        let summary = done(ex);
        assert!(summary.skipped.is_empty());
        assert_eq!(asked.load(Ordering::SeqCst), 2);
        if allowed {
            assert_eq!(fx.names(), ["a"]);
            assert_eq!(fx.read("a"), "three");
        } else {
            assert_eq!(fx.names(), ["a", "a 2", "a 3"]);
            assert_eq!((fx.read("a"), fx.read("a 2")), ("one".into(), "two".into()));
            assert_eq!(fx.read("a 3"), "three");
        }
    }
}

// ---- A number that is also the name of an entry ----

/// Add an entry with the content `text`, as a file or as a link to a file with that name.
fn add(ex: &Extractor<'_>, kind: &str, name: &str, text: &str) {
    match kind {
        "file" => put(ex, name, text),
        "soft" => ex.symlink(name, text).unwrap(),
        _ => ex.hardlink(name, text).unwrap(),
    }
}

/// The new `a` gets the name `a 2`, and the archive has an entry with that name too.
#[test]
fn a_numbered_file_is_not_replaced_by_the_entry_with_that_name() {
    let both = |p: &Path| {
        if p.ends_with("a") {
            ConflictChoice::KeepBoth
        } else {
            ConflictChoice::Replace
        }
    };
    let refuse_a = |p: &Path| !p.ends_with("a");
    let ways: [(ConflictHandler<'_>, Option<ReplaceCheck<'_>>); 3] = [
        (&replace, Some(&refuse_a)),
        (&both, None),
        (&both, Some(&refuse_a)),
    ];
    for (way, (answer, check)) in ways.into_iter().enumerate() {
        for (first, second) in KINDS
            .iter()
            .flat_map(|a| KINDS.iter().map(move |b| (*a, *b)))
        {
            for reversed in [false, true] {
                let case = format!("{way}: {first}, {second}, reversed {reversed}");
                let fx = Fixture::new(&["a"]);
                let asked = Mutex::new(Vec::new());
                let ask = |p: &Path| {
                    asked.lock().unwrap().push(p.to_path_buf());
                    answer(p)
                };
                let ex = fx.open(false, Some(&ask), check);
                put(&ex, "one", "one");
                put(&ex, "two", "two");
                let mut entries = [(first, "a", "one"), (second, "a 2", "two")];
                if reversed {
                    entries.reverse();
                }
                for (kind, name, text) in entries {
                    add(&ex, kind, name, text);
                }
                let summary = done(ex);
                assert_eq!(*asked.lock().unwrap(), [fx.dest.join("a")], "{case}");
                assert!(summary.skipped.is_empty(), "{case}");
                assert_eq!(summary.files_processed, 4, "{case}");
                assert_eq!(fx.read("a"), "old a", "{case}");
                let names = fx.names();
                assert_eq!(names.len(), 5, "{case}: {names:?}");
                let mut new: Vec<_> = names[1..3].iter().map(|name| fx.read(name)).collect();
                new.sort();
                assert_eq!(new, ["one", "two"], "{case}: {names:?}");
            }
        }
    }
}

/// The number stays with its entry when that comes again.
#[test]
fn a_numbered_file_is_replaced_by_its_own_entry() {
    let both = |_: &Path| ConflictChoice::KeepBoth;
    let fx = Fixture::new(&["a"]);
    let ex = fx.open(false, Some(&both), None);
    put(&ex, "a", "one");
    put(&ex, "a", "two");
    put(&ex, "a 2", "other");
    done(ex);
    assert_eq!(
        (fx.read("a 2"), fx.read("a 2 2")),
        ("two".into(), "other".into())
    );
    assert_eq!(fx.names(), ["a", "a 2", "a 2 2"]);
}

// ---- Another file at the path ----

mod swapped {
    use super::*;

    fn allow(_: &Path) -> bool {
        true
    }

    /// Between the first answer and the end of the entry.
    #[test]
    fn a_file_swapped_in_during_the_write_is_kept() {
        let fx = Fixture::new(&["a.txt"]);
        let questions = AtomicUsize::new(0);
        let ask = |_: &Path| {
            questions.fetch_add(1, Ordering::SeqCst);
            ConflictChoice::Replace
        };
        let ex = fx.open(false, Some(&ask), Some(&allow));
        let mut out = ex.file("a.txt", EntryMeta::default()).unwrap().unwrap();
        out.write_all(b"new").unwrap();
        fx.swap("a.txt");
        out.commit().unwrap();
        done(ex);
        assert_eq!(questions.load(Ordering::SeqCst), 1);
        assert_eq!(
            (fx.read("a.txt"), fx.read("a 2.txt")),
            ("the user's".into(), "new".into())
        );
        assert_eq!(fx.names().len(), 2);
    }

    /// While the caller is asked, which is the last moment.
    #[test]
    fn a_file_swapped_in_during_the_check_is_kept() {
        for &kind in KINDS {
            let fx = Fixture::new(&["a"]);
            let asked = AtomicBool::new(false);
            let check = |_: &Path| {
                // Without this, a mistake would go on forever.
                assert!(
                    !asked.swap(true, Ordering::SeqCst),
                    "asked again after a swap"
                );
                fx.swap("a");
                true
            };
            let ex = fx.open(true, None, Some(&check));
            put(&ex, "t", "new");
            match kind {
                "file" => put(&ex, "a", "new"),
                "soft" => ex.symlink("a", "t").unwrap(),
                _ => ex.hardlink("a", "t").unwrap(),
            }
            done(ex);
            assert_eq!(
                (fx.read("a"), fx.read("a 2")),
                ("the user's".into(), "new".into()),
                "{kind}"
            );
            assert_eq!(fx.names(), ["a", "a 2", "t"], "{kind}");
        }
    }

    /// While the first question is open. It was about the other file.
    #[test]
    fn a_file_swapped_in_during_the_question_is_not_replaced_by_that_answer() {
        let fx = Fixture::new(&[]);
        let questions = AtomicUsize::new(0);
        let ask = |_: &Path| {
            if questions.fetch_add(1, Ordering::SeqCst) == 0 {
                fx.swap("a");
                return ConflictChoice::Replace;
            }
            ConflictChoice::KeepBoth
        };
        let ex = fx.open(false, Some(&ask), None);
        let mut out = ex.file("a", EntryMeta::default()).unwrap().unwrap();
        out.write_all(b"new").unwrap();
        // So the first question comes when the entry is put in place.
        fs::write(fx.dest.join("a"), "appeared").unwrap();
        out.commit().unwrap();
        done(ex);
        assert_eq!(questions.load(Ordering::SeqCst), 2);
        assert_eq!(
            (fx.read("a"), fx.read("a 2")),
            ("the user's".into(), "new".into())
        );
    }

    /// The user would be asked for as long as the file changes.
    #[test]
    fn a_file_that_keeps_changing_is_asked_about_twice() {
        let fx = Fixture::new(&["a"]);
        let questions = AtomicUsize::new(0);
        let ask = |_: &Path| {
            let count = questions.fetch_add(1, Ordering::SeqCst) + 1;
            assert!(count <= 2, "asked again and again");
            fs::write(fx.dest.join("a"), "change".repeat(count)).unwrap();
            ConflictChoice::Replace
        };
        let ex = fx.open(false, Some(&ask), None);
        put(&ex, "a", "new");
        let summary = done(ex);
        assert_eq!(questions.load(Ordering::SeqCst), 2);
        assert_eq!(
            (fx.read("a"), fx.read("a 2")),
            ("changechange".into(), "new".into())
        );
        assert!(summary.skipped.is_empty());
    }

    /// Nobody was asked about this file, and it is not the one from the archive.
    #[test]
    fn a_file_swapped_in_for_the_first_of_two_entries_is_a_conflict() {
        let fx = Fixture::new(&[]);
        let ex = fx.open(false, None, None);
        put(&ex, "a", "one");
        fx.swap("a");
        let res = ex.file("a", EntryMeta::default());
        assert!(matches!(res.err(), Some(RustyRarError::AlreadyExists(_))));
        drop(ex);
        assert_eq!(fx.read("a"), "the user's");

        // The user agreed to replace the file before that, but not this one.
        let fx = Fixture::new(&["a"]);
        let ex = fx.open(false, Some(&replace), Some(&allow));
        put(&ex, "a", "one");
        fx.swap("a");
        put(&ex, "a", "two");
        done(ex);
        assert_eq!(
            (fx.read("a"), fx.read("a 2")),
            ("the user's".into(), "two".into())
        );
        assert_eq!(fx.names().len(), 2);
    }

    /// The user edits the file without replacing it, so its inode is the same.
    #[test]
    fn a_file_changed_in_place_is_kept() {
        for twice in [false, true] {
            let fx = Fixture::new(&["a"]);
            let ex = fx.open(true, None, Some(&allow));
            if twice {
                put(&ex, "a", "one");
            }
            let mut out = ex.file("a", EntryMeta::default()).unwrap().unwrap();
            out.write_all(b"new").unwrap();
            fs::write(fx.dest.join("a"), "the user's").unwrap();
            out.commit().unwrap();
            done(ex);
            assert_eq!(
                (fx.read("a"), fx.read("a 2")),
                ("the user's".into(), "new".into())
            );
            assert_eq!(fx.names().len(), 2);
        }
    }

    /// Then it is no longer a file of the archive, so it is a conflict like any other.
    #[test]
    fn a_file_changed_in_place_is_a_conflict_by_default() {
        for next in ["a", "a/b"] {
            let fx = Fixture::new(&[]);
            let ex = fx.open(false, None, None);
            put(&ex, "a", "one");
            fs::write(fx.dest.join("a"), "the user's").unwrap();
            let res = ex.file(next, EntryMeta::default());
            assert!(
                matches!(res.err(), Some(RustyRarError::AlreadyExists(_))),
                "{next}"
            );
            drop(ex);
            assert_eq!(fx.read("a"), "the user's");
        }
    }

    /// Only the date tells the two apart here, apart from the inode.
    #[test]
    fn a_file_of_the_same_length_is_noticed_by_its_date() {
        let fx = Fixture::new(&["a"]);
        let ex = fx.open(true, None, Some(&allow));
        let mut out = ex.file("a", EntryMeta::default()).unwrap().unwrap();
        out.write_all(b"new").unwrap();
        fs::write(fx.dest.join("a"), "OLD A").unwrap();
        let date = std::time::UNIX_EPOCH + std::time::Duration::from_secs(1_000_000_000);
        let file = fs::File::options()
            .write(true)
            .open(fx.dest.join("a"))
            .unwrap();
        file.set_modified(date).unwrap();
        drop(file);
        out.commit().unwrap();
        done(ex);
        assert_eq!(
            (fx.read("a"), fx.read("a 2")),
            ("OLD A".into(), "new".into())
        );
    }

    /// The link would lead to a file that is not from the archive.
    #[cfg(unix)]
    #[test]
    fn a_hard_link_to_a_swapped_file_is_skipped_and_reported() {
        let fx = Fixture::new(&["h"]);
        let ex = fx.open(true, None, None);
        put(&ex, "t", "new");
        ex.hardlink("h", "t").unwrap();
        ex.hardlink("free", "t").unwrap();
        fx.swap("t");
        let summary = done(ex);
        assert_eq!(skipped(&summary), ["h", "free"]);
        assert!(
            summary.skipped[0].reason.contains("'t'"),
            "{:?}",
            summary.skipped
        );
        assert_eq!(
            (fx.read("h"), fx.read("t")),
            ("old h".into(), "the user's".into())
        );
        assert_eq!(fx.names(), ["h", "t"]);
        assert_eq!(summary.files_processed, 1);
    }
}

// ---- Links ----

#[cfg(unix)]
mod links {
    use super::*;
    use std::fs::Permissions;
    use std::os::unix::fs::PermissionsExt;

    /// Two links, then the large file that they lead to, then a small one.
    fn archive(fx: &Fixture) -> PathBuf {
        let path = fx.parent.join("t.tar");
        let mut tar = tar::Builder::new(fs::File::create(&path).unwrap());
        for (name, kind) in [
            ("b.tar", tar::EntryType::Symlink),
            ("c.tar", tar::EntryType::Link),
        ] {
            let mut header = tar::Header::new_gnu();
            header.set_size(0);
            header.set_entry_type(kind);
            tar.append_link(&mut header, name, "large").unwrap();
        }
        for (name, content) in [("large", vec![7; 4 << 20]), ("mark", b"new".to_vec())] {
            let mut header = tar::Header::new_gnu();
            header.set_size(content.len() as u64);
            header.set_mode(0o644);
            tar.append_data(&mut header, name, &content[..]).unwrap();
        }
        tar.finish().unwrap();
        path
    }

    fn options(fx: &Fixture, overwrite: bool) -> ExtractOptions {
        ExtractOptions {
            archive_path: archive(fx),
            target: ExtractTarget::Custom(fx.dest.clone()),
            password: None,
            selected_entries: Vec::new(),
            overwrite,
            name_encoding: Default::default(),
        }
    }

    /// The reproduced case: Replace for all, and the user queues the files that the links will
    /// replace when a large file is written. The entry after that one tells when.
    #[test]
    fn files_queued_after_the_answer_survive() {
        for (overwrite, ask) in [(false, Some(&replace as ConflictHandler<'_>)), (true, None)] {
            let fx = Fixture::new(&["b.tar", "c.tar", "mark"]);
            let opts = options(&fx, overwrite);
            let queued = AtomicBool::new(false);
            let check = |p: &Path| {
                if p.ends_with("mark") {
                    assert_eq!(fs::metadata(fx.dest.join("large")).unwrap().len(), 4 << 20);
                    queued.store(true, Ordering::SeqCst);
                    return true;
                }
                !queued.load(Ordering::SeqCst)
            };
            let summary =
                extract_archive_checked(&opts, 1, &fx.tracker, &fx.cancel, ask, Some(&check))
                    .unwrap();
            // Not with the content, which would be printed.
            for name in ["b.tar", "c.tar"] {
                assert!(fx.read(name) == format!("old {name}"), "{name} is lost");
            }
            assert_eq!(
                fs::read_link(fx.dest.join("b 2.tar")).unwrap(),
                Path::new("large")
            );
            assert_eq!(fs::read(fx.dest.join("c 2.tar")).unwrap().len(), 4 << 20);
            assert_eq!(
                fx.names(),
                ["b 2.tar", "b.tar", "c 2.tar", "c.tar", "large", "mark"]
            );
            assert!(summary.skipped.is_empty());
            assert_eq!(summary.files_processed, 4);
        }
    }

    /// The same for a single Replace, in the middle of the large file itself.
    #[test]
    fn a_file_queued_while_it_is_written_survives() {
        let fx = Fixture::new(&["large", "soft"]);
        let queued = AtomicBool::new(false);
        let check = |_: &Path| !queued.load(Ordering::SeqCst);
        let ex = fx.open(false, Some(&replace), Some(&check));
        ex.symlink("soft", "large").unwrap();
        let mut out = ex.file("large", EntryMeta::default()).unwrap().unwrap();
        out.write_all(&[7; 2 << 20]).unwrap();
        queued.store(true, Ordering::SeqCst);
        out.write_all(&[7; 2 << 20]).unwrap();
        out.commit().unwrap();
        done(ex);
        for name in ["large", "soft"] {
            assert!(fx.read(name) == format!("old {name}"), "{name} is lost");
        }
        assert_eq!(fs::read(fx.dest.join("large 2")).unwrap().len(), 4 << 20);
        assert_eq!(fx.names(), ["large", "large 2", "soft", "soft 2"]);
    }

    /// As it always was: the first answer stands.
    #[test]
    fn without_the_check_links_replace_what_was_agreed() {
        for (overwrite, ask) in [(false, Some(&replace as ConflictHandler<'_>)), (true, None)] {
            let fx = Fixture::new(&["b.tar", "c.tar", "mark"]);
            let opts = options(&fx, overwrite);
            extract_archive_checked(&opts, 1, &fx.tracker, &fx.cancel, ask, None).unwrap();
            assert_eq!(fx.names(), ["b.tar", "c.tar", "large", "mark"]);
            assert!(fx.dest.join("b.tar").is_symlink());
        }
    }

    #[test]
    fn links_pass_over_a_taken_number() {
        let fx = Fixture::new(&["b", "b 2", "c", "c 2"]);
        let ex = fx.open(true, None, Some(&refuse));
        put(&ex, "t", "new");
        ex.symlink("b", "t").unwrap();
        ex.hardlink("c", "t").unwrap();
        done(ex);
        assert_eq!(
            (fx.read("b 2"), fx.read("c 2")),
            ("old b 2".into(), "old c 2".into())
        );
        assert_eq!(
            (fx.read("b 3"), fx.read("c 3")),
            ("new".into(), "new".into())
        );
        assert_eq!(fx.names().len(), 7);
    }

    /// A refused link that turns out to lead outside is removed, and only that.
    #[test]
    fn a_refused_link_that_leads_out_leaves_the_old_file() {
        let fx = Fixture::new(&["y"]);
        let ex = fx.open(true, None, Some(&refuse));
        ex.symlink("y", "x/..").unwrap();
        ex.symlink("x", ".").unwrap();
        let summary = done(ex);
        assert_eq!(skipped(&summary), ["y"]);
        assert_eq!(fx.read("y"), "old y");
        assert_eq!(fx.names(), ["x", "y"]);
    }

    /// Everything goes back, also what was replaced before that.
    #[test]
    fn a_cancel_or_a_panic_in_the_check_undoes_everything() {
        for panics in [false, true] {
            for last in ["file", "hard", "soft"] {
                let fx = Fixture::new(&["first", "last"]);
                let check = |p: &Path| {
                    if p.ends_with("last") {
                        if panics {
                            panic!("expected by the test");
                        }
                        fx.cancel.cancel();
                    }
                    true
                };
                let ex = fx.open(true, None, Some(&check));
                put(&ex, "t", "new");
                if last != "file" {
                    ex.hardlink("first", "t").unwrap();
                }
                let res = catch_unwind(AssertUnwindSafe(|| {
                    match last {
                        "file" => {
                            let mut out = ex.file("last", EntryMeta::default())?.unwrap();
                            out.write_all(b"new")?;
                            out.commit()?;
                        }
                        "hard" => ex.hardlink("last", "t")?,
                        _ => ex.symlink("last", "t")?,
                    }
                    ex.finish(ArchiveFormat::Tar, 1)
                }));
                match res {
                    Ok(res) => assert!(!panics && matches!(res, Err(RustyRarError::Cancelled))),
                    Err(_) => assert!(panics),
                }
                assert_eq!(fx.names(), ["first", "last"], "{last}, panics {panics}");
                assert_eq!(
                    (fx.read("first"), fx.read("last")),
                    ("old first".into(), "old last".into())
                );
            }
        }
    }

    /// Only files of the user are worth a number and a word about it.
    #[test]
    fn a_replaced_file_of_the_archive_is_not_left_behind() {
        let fx = Fixture::new(&["z"]);
        let check = |p: &Path| {
            if p.ends_with("z") {
                fx.swap("a");
                fx.cancel.cancel();
            }
            true
        };
        let ex = fx.open(true, None, Some(&check));
        put(&ex, "a", "from the archive");
        ex.symlink("a", "t").unwrap();
        ex.symlink("z", "t").unwrap();
        let error = ex.finish(ArchiveFormat::Tar, 1).unwrap_err();
        assert!(matches!(error, RustyRarError::Cancelled), "{error}");
        assert_eq!(fx.names(), ["a", "z"]);
        assert_eq!(
            (fx.read("a"), fx.read("z")),
            ("the user's".into(), "old z".into())
        );
    }

    fn chmod(path: &Path, mode: u32) {
        fs::set_permissions(path, Permissions::from_mode(mode)).unwrap();
    }

    /// Replace `first` and then `z/last` by links, and call `act` when the second one is asked about.
    fn succeed(fx: &Fixture, first: &str, act: impl Fn() + Sync) -> OperationSummary {
        fs::create_dir(fx.dest.join("z")).unwrap();
        fs::write(fx.dest.join("z/last"), "old last").unwrap();
        let check = |p: &Path| {
            if p.ends_with("last") {
                act();
            }
            true
        };
        let ex = fx.open(true, None, Some(&check));
        ex.symlink(first, "t").unwrap();
        ex.symlink("z/last", "t").unwrap();
        let summary = done(ex);
        assert!(fx.dest.join("z/last").is_symlink());
        summary
    }

    /// The file was to be replaced, so it does not get a visible name, but it takes space.
    #[test]
    fn a_replaced_file_that_cannot_be_deleted_is_reported() {
        let fx = Fixture::new(&["b"]);
        let summary = succeed(&fx, "b", || chmod(&fx.dest, 0o555));
        chmod(&fx.dest, 0o755);
        let names = fx.names();
        assert_eq!(
            (names.len(), &names[1..]),
            (3, &["b".to_owned(), "z".to_owned()][..])
        );
        assert_eq!(fx.read(&names[0]), "old b");
        assert!(fx.dest.join("b").is_symlink());
        assert_eq!(skipped(&summary), ["b"]);
        let reason = &summary.skipped[0].reason;
        for part in ["b", &names[0]].map(|name| format!("'{}'", fx.dest.join(name).display())) {
            assert!(reason.contains(&part), "{reason}");
        }
        assert!(reason.contains("could not be deleted"), "{reason}");
    }

    /// Another program moves the folder away and leaves a link. The old file is still in the folder.
    #[test]
    fn a_replaced_file_in_a_folder_that_was_moved_is_reported() {
        let fx = Fixture::new(&[]);
        fs::create_dir(fx.dest.join("d")).unwrap();
        fs::write(fx.dest.join("d/b"), "old b").unwrap();
        let (moved, outside) = (fx.parent.join("moved"), fx.parent.join("outside"));
        fs::create_dir(&outside).unwrap();
        let summary = succeed(&fx, "d/b", || {
            fs::rename(fx.dest.join("d"), &moved).unwrap();
            std::os::unix::fs::symlink(&outside, fx.dest.join("d")).unwrap();
        });
        assert_eq!(skipped(&summary), ["d/b"]);
        assert!(
            summary.skipped[0].reason.contains("moved"),
            "{:?}",
            summary.skipped
        );
        assert_eq!(fs::read_dir(&outside).unwrap().count(), 0);
        assert_eq!(fs::read_dir(&moved).unwrap().count(), 2);
    }

    /// How the call ends after `b.tar` was replaced and before `c.tar` is.
    #[derive(Clone, Copy, Debug, PartialEq)]
    enum End {
        Fails,
        Cancelled,
        Panics,
    }

    /// Two symbolic links that replace files, and `act` when the second one is asked about.
    fn end_between(fx: &Fixture, end: End, act: impl Fn() + Sync) -> RustyRarError {
        let path = fx.parent.join("two.tar");
        let mut tar = tar::Builder::new(fs::File::create(&path).unwrap());
        for name in ["b.tar", "c.tar"] {
            let mut header = tar::Header::new_gnu();
            header.set_size(0);
            header.set_entry_type(tar::EntryType::Symlink);
            tar.append_link(&mut header, name, "t").unwrap();
        }
        tar.finish().unwrap();
        let opts = ExtractOptions {
            archive_path: path,
            ..options(fx, true)
        };
        let check = |p: &Path| {
            if p.ends_with("c.tar") {
                act();
                match end {
                    // It cannot be renamed any more.
                    End::Fails => {
                        fs::set_permissions(&fx.dest, Permissions::from_mode(0o555)).unwrap()
                    }
                    End::Cancelled => fx.cancel.cancel(),
                    End::Panics => panic!("a secret of the test"),
                }
            }
            true
        };
        extract_archive_checked(&opts, 1, &fx.tracker, &fx.cancel, None, Some(&check)).unwrap_err()
    }

    fn assert_kind(error: &RustyRarError, end: End) {
        let text = error.to_string();
        assert!(!text.contains("secret"), "{text}");
        let start = match end {
            End::Fails => "I/O error: ",
            End::Cancelled => "operation cancelled by user",
            End::Panics => "something went wrong",
        };
        assert!(text.starts_with(start), "{end:?}: {text}");
    }

    /// The destination cannot be written to any more, so the old file has to stay where it is.
    #[test]
    fn a_file_that_cannot_go_back_is_named_with_its_place() {
        for end in [End::Fails, End::Cancelled, End::Panics] {
            let fx = Fixture::new(&["b.tar", "c.tar"]);
            let close = || fs::set_permissions(&fx.dest, Permissions::from_mode(0o555)).unwrap();
            let error = end_between(&fx, end, close);
            fs::set_permissions(&fx.dest, Permissions::from_mode(0o755)).unwrap();
            assert_kind(&error, end);
            let names = fx.names();
            // The new link for `c.tar` could not be removed either.
            let is_old =
                |name: &&String| name.starts_with(".rustyrar-") && !fx.dest.join(name).is_symlink();
            let hidden = names.iter().find(is_old).unwrap();
            assert_eq!(fx.read(hidden), "old b.tar");
            let text = error.to_string();
            for name in ["b.tar", hidden] {
                let path = format!("'{}'", fx.dest.join(name).display());
                assert!(text.contains(&path), "{end:?}: {text}");
            }
            assert!(!text.contains("c.tar"), "{text}");
        }
    }

    /// The name is taken by another file, so the old one gets a number, and nothing is hidden.
    #[test]
    fn a_file_whose_name_is_taken_goes_back_under_a_number() {
        for end in [End::Cancelled, End::Panics] {
            let fx = Fixture::new(&["b.tar", "b 2.tar", "c.tar"]);
            let error = end_between(&fx, end, || fx.swap("b.tar"));
            assert_kind(&error, end);
            assert_eq!(fx.names(), ["b 2.tar", "b 3.tar", "b.tar", "c.tar"]);
            assert_eq!(
                (fx.read("b.tar"), fx.read("b 3.tar")),
                ("the user's".into(), "old b.tar".into())
            );
            let text = error.to_string();
            for name in ["b.tar", "b 3.tar"] {
                let path = format!("'{}'", fx.dest.join(name).display());
                assert!(text.contains(&path), "{end:?}: {text}");
            }
        }
    }
}
