use rustyrar_core::extract_out::{ConflictHandler, EntryMeta, Extractor};
use rustyrar_core::{
    ArchiveFormat, CancelToken, ConflictChoice, ExtractOptions, ExtractTarget, OperationSummary,
    ProgressTracker, RustyRarError, extract_archive_with,
};
use std::fs;
use std::io::Write;
use std::path::{Path, PathBuf};
use std::sync::Mutex;
use std::time::Duration;
#[cfg(unix)]
use std::time::SystemTime;
use tempfile::TempDir;

/// A destination folder inside a private parent, so an escape can be seen and does no harm.
struct Fixture {
    _tmp: TempDir,
    parent: PathBuf,
    dest: PathBuf,
    tracker: ProgressTracker,
    cancel: CancelToken,
}

impl Fixture {
    fn new() -> Self {
        let tmp = TempDir::new().unwrap();
        let parent = tmp.path().to_path_buf();
        let dest = parent.join("dest");
        fs::create_dir(&dest).unwrap();
        Self {
            _tmp: tmp,
            parent,
            dest,
            tracker: ProgressTracker::noop("extract"),
            cancel: CancelToken::new(),
        }
    }

    fn open<'a>(&'a self, overwrite: bool, ask: Option<ConflictHandler<'a>>) -> Extractor<'a> {
        Extractor::new(&self.dest, overwrite, ask, &self.tracker, &self.cancel).unwrap()
    }

    fn read(&self, name: &str) -> String {
        fs::read_to_string(self.dest.join(name)).unwrap()
    }

    /// Every name directly inside the destination, sorted. Also shows left-over temporary files.
    fn names(&self) -> Vec<String> {
        let mut names: Vec<String> = fs::read_dir(&self.dest)
            .unwrap()
            .map(|e| e.unwrap().file_name().into_string().unwrap())
            .collect();
        names.sort();
        names
    }
}

fn try_put(ex: &Extractor<'_>, name: &str, text: &str) -> Result<bool, RustyRarError> {
    let Some(mut out) = ex.file(name, EntryMeta::default())? else {
        return Ok(false);
    };
    out.write_all(text.as_bytes())?;
    out.commit()?;
    Ok(true)
}

fn put(ex: &Extractor<'_>, name: &str, text: &str) {
    assert!(try_put(ex, name, text).unwrap(), "'{name}' was skipped");
}

fn done(ex: Extractor<'_>) -> OperationSummary {
    ex.finish(ArchiveFormat::Tar, 1).unwrap()
}

fn skipped(summary: &OperationSummary) -> Vec<&str> {
    summary.skipped.iter().map(|s| s.path.as_str()).collect()
}

fn keep_both(_: &Path) -> ConflictChoice {
    ConflictChoice::KeepBoth
}
fn replace(_: &Path) -> ConflictChoice {
    ConflictChoice::Replace
}
fn skip(_: &Path) -> ConflictChoice {
    ConflictChoice::Skip
}

// ---- Files that already exist ----

#[test]
fn keep_both_numbers_the_new_file() {
    let fx = Fixture::new();
    fs::write(fx.dest.join("a.txt"), "old").unwrap();
    let ex = fx.open(false, Some(&keep_both));
    put(&ex, "a.txt", "new");
    let summary = done(ex);
    assert_eq!(fx.read("a.txt"), "old");
    assert_eq!(fx.read("a 2.txt"), "new");
    assert_eq!(summary.files_processed, 1);
    assert_eq!(summary.output_path, fx.dest);
    assert!(summary.skipped.is_empty());
}

#[test]
fn keep_both_uses_the_next_free_number() {
    let fx = Fixture::new();
    for name in ["a.txt", "a 2.txt", "noext"] {
        fs::write(fx.dest.join(name), "old").unwrap();
    }
    let ex = fx.open(false, Some(&keep_both));
    put(&ex, "a.txt", "new");
    put(&ex, "noext", "new");
    done(ex);
    assert_eq!(fx.read("a 2.txt"), "old");
    assert_eq!(fx.read("a 3.txt"), "new");
    assert_eq!(fx.read("noext 2"), "new");
}

#[test]
fn skip_leaves_the_old_file() {
    let fx = Fixture::new();
    fs::write(fx.dest.join("a.txt"), "old").unwrap();
    let ex = fx.open(true, Some(&skip));
    assert!(!try_put(&ex, "a.txt", "new").unwrap());
    let summary = done(ex);
    assert_eq!(fx.read("a.txt"), "old");
    assert_eq!(fx.names(), ["a.txt"]);
    assert_eq!(skipped(&summary), ["a.txt"]);
}

#[test]
fn replace_and_overwrite_put_the_new_file_in_place() {
    let ask: ConflictHandler = &replace;
    for (overwrite, handler) in [(false, Some(ask)), (true, None)] {
        let fx = Fixture::new();
        fs::write(fx.dest.join("a.txt"), "old").unwrap();
        let ex = fx.open(overwrite, handler);
        put(&ex, "a.txt", "new");
        done(ex);
        assert_eq!(fx.read("a.txt"), "new");
        assert_eq!(fx.names(), ["a.txt"]);
    }
}

#[test]
fn no_handler_and_no_overwrite_is_already_exists() {
    let fx = Fixture::new();
    fs::write(fx.dest.join("a.txt"), "old").unwrap();
    let ex = fx.open(false, None);
    let res = try_put(&ex, "a.txt", "new");
    assert!(matches!(res, Err(RustyRarError::AlreadyExists(_))));
    assert_eq!(fx.read("a.txt"), "old");
}

#[test]
fn dropped_file_leaves_old_content() {
    let fx = Fixture::new();
    fs::write(fx.dest.join("a.txt"), "old").unwrap();
    let ex = fx.open(true, None);
    let mut out = ex.file("a.txt", EntryMeta::default()).unwrap().unwrap();
    out.write_all(b"half").unwrap();
    drop(out);
    assert_eq!(fx.read("a.txt"), "old");
    assert_eq!(fx.names(), ["a.txt"]);
}

#[test]
fn a_file_that_appears_during_the_write_is_a_conflict() {
    let fx = Fixture::new();
    let ex = fx.open(false, None);
    let mut out = ex.file("a.txt", EntryMeta::default()).unwrap().unwrap();
    out.write_all(b"new").unwrap();
    fs::write(fx.dest.join("a.txt"), "someone else").unwrap();
    assert!(matches!(out.commit(), Err(RustyRarError::AlreadyExists(_))));
    assert_eq!(fx.read("a.txt"), "someone else");
    assert_eq!(fx.names(), ["a.txt"]);
}

#[test]
fn a_folder_is_never_replaced_by_a_file() {
    let fx = Fixture::new();
    fs::create_dir(fx.dest.join("x")).unwrap();
    fs::write(fx.dest.join("x/keep.txt"), "old").unwrap();
    let ex = fx.open(true, None);
    put(&ex, "x", "file");
    done(ex);
    assert_eq!(fx.read("x/keep.txt"), "old");
    assert_eq!(fx.read("x 2"), "file");
}

#[test]
fn a_file_in_the_way_of_a_folder_is_kept_and_reported() {
    let fx = Fixture::new();
    fs::write(fx.dest.join("x"), "old").unwrap();
    let ex = fx.open(true, None);
    ex.dir("x", EntryMeta::default()).unwrap();
    assert!(!try_put(&ex, "x/f.txt", "new").unwrap());
    let summary = done(ex);
    assert_eq!(fx.read("x"), "old");
    assert_eq!(skipped(&summary), ["x", "x/f.txt"]);

    let ex = fx.open(false, None);
    let res = ex.dir("x", EntryMeta::default());
    assert!(matches!(res, Err(RustyRarError::AlreadyExists(_))));
}

// ---- Several entries for one file ----

#[test]
fn the_same_name_twice_keeps_the_last_one() {
    let ask: ConflictHandler = &|p| panic!("asked about {}", p.display());
    for (overwrite, handler) in [(false, None), (true, None), (false, Some(ask))] {
        let fx = Fixture::new();
        let ex = fx.open(overwrite, handler);
        put(&ex, "a.txt", "first");
        put(&ex, "./a.txt", "second");
        done(ex);
        assert_eq!(fx.read("a.txt"), "second");
        assert_eq!(fx.names(), ["a.txt"]);
    }
}

#[test]
fn the_same_name_twice_asks_once() {
    let fx = Fixture::new();
    fs::write(fx.dest.join("a.txt"), "old").unwrap();
    fs::write(fx.dest.join("s.txt"), "old").unwrap();
    let asked = Mutex::new(Vec::new());
    let ask = |p: &Path| {
        asked.lock().unwrap().push(p.to_path_buf());
        if p.ends_with("s.txt") {
            ConflictChoice::Skip
        } else {
            ConflictChoice::KeepBoth
        }
    };
    let ex = fx.open(false, Some(&ask));
    put(&ex, "a.txt", "first");
    put(&ex, "a.txt", "second");
    assert!(!try_put(&ex, "s.txt", "first").unwrap());
    assert!(!try_put(&ex, "s.txt", "second").unwrap());
    let summary = done(ex);
    assert_eq!(fx.read("a.txt"), "old");
    assert_eq!(fx.read("a 2.txt"), "second");
    assert_eq!(fx.names(), ["a 2.txt", "a.txt", "s.txt"]);
    assert_eq!(skipped(&summary), ["s.txt"]);
    assert_eq!(
        *asked.lock().unwrap(),
        [fx.dest.join("a.txt"), fx.dest.join("s.txt")]
    );
}

#[test]
fn the_last_entry_wins_even_when_it_is_written_first() {
    let fx = Fixture::new();
    let ex = fx.open(false, None);
    let mut first = ex.file("a.txt", EntryMeta::default()).unwrap().unwrap();
    let mut second = ex.file("a.txt", EntryMeta::default()).unwrap().unwrap();
    second.write_all(b"second").unwrap();
    second.commit().unwrap();
    first.write_all(b"first").unwrap();
    first.commit().unwrap();
    assert_eq!(done(ex).files_processed, 1, "only written files count");
    assert_eq!(fx.read("a.txt"), "second");
    assert_eq!(fx.names(), ["a.txt"]);
}

/// Two different names that clean up to the same path, on every system.
#[test]
fn different_names_for_one_path_are_a_conflict() {
    let fx = Fixture::new();
    let ex = fx.open(true, None);
    put(&ex, "d/a.txt", "one");
    put(&ex, "d\\a.txt", "two");
    done(ex);
    assert_eq!(fx.read("d/a.txt"), "one");
    assert_eq!(fx.read("d/a 2.txt"), "two");

    // Without permission to overwrite, a file of the archive itself is no reason to fail either.
    let fx = Fixture::new();
    let ex = fx.open(false, None);
    put(&ex, "d/a.txt", "one");
    put(&ex, "d\\a.txt", "two");
    let summary = done(ex);
    assert_eq!(fx.read("d/a.txt"), "one");
    assert_eq!(fx.read("d/a 2.txt"), "two");
    assert_eq!(skipped(&summary), ["d/a.txt"]);
}

/// Nobody can be asked, and the destination was empty.
#[cfg(target_os = "macos")]
#[test]
fn names_that_a_mac_does_not_tell_apart_are_kept_and_reported() {
    for overwrite in [false, true] {
        let fx = Fixture::new();
        let ex = fx.open(overwrite, None);
        for name in ["A.txt", "a.txt", "a.TXT", "a 2.txt"] {
            put(&ex, name, name);
        }
        let summary = done(ex);
        assert_eq!(fx.read("A.txt"), "A.txt");
        assert_eq!(fx.read("a 2.txt"), "a.txt");
        assert_eq!(fx.read("a 3.TXT"), "a.TXT");
        assert_eq!(fx.read("a 2 2.txt"), "a 2.txt");
        assert_eq!(skipped(&summary), ["a.txt", "a.TXT", "a 2.txt"]);
        let reasons: Vec<_> = summary.skipped.iter().map(|s| s.reason.as_str()).collect();
        for (reason, now) in reasons
            .iter()
            .zip(["'a 2.txt'", "'a 3.TXT'", "'a 2 2.txt'"])
        {
            assert!(reason.contains(now), "{reason}");
        }

        // A file of the user is still a reason to fail.
        let fx = Fixture::new();
        fs::write(fx.dest.join("A.txt"), "the user's").unwrap();
        if !overwrite {
            let res = try_put(&fx.open(false, None), "a.txt", "new");
            assert!(matches!(res, Err(RustyRarError::AlreadyExists(_))));
        }
    }
}

/// A folder cannot get a number, so what is in it is left out, and that is told.
#[cfg(target_os = "macos")]
#[test]
fn a_file_and_a_folder_that_a_mac_does_not_tell_apart_are_no_error() {
    let fx = Fixture::new();
    let ex = fx.open(false, None);
    put(&ex, "A", "file");
    assert!(!try_put(&ex, "a/b", "inside").unwrap());
    put(&ex, "D/x", "inside");
    put(&ex, "d", "file");
    let summary = done(ex);
    assert_eq!(
        (fx.read("A"), fx.read("d 2")),
        ("file".to_owned(), "file".to_owned())
    );
    assert_eq!(skipped(&summary), ["a/b", "d"]);
}

#[test]
fn a_replaced_entry_no_longer_owns_the_file() {
    let fx = Fixture::new();
    let asked = Mutex::new(0);
    let ask = |_: &Path| {
        *asked.lock().unwrap() += 1;
        ConflictChoice::Replace
    };
    let ex = fx.open(false, Some(&ask));
    put(&ex, "d/a.txt", "one");
    put(&ex, "d\\a.txt", "two");
    put(&ex, "d/a.txt", "three");
    done(ex);
    assert_eq!(*asked.lock().unwrap(), 2);
    assert_eq!(fx.read("d/a.txt"), "three");
}

#[cfg(target_os = "macos")]
#[test]
fn names_differing_only_by_case_conflict() {
    let fx = Fixture::new();
    let ex = fx.open(false, Some(&keep_both));
    put(&ex, "A.txt", "upper");
    put(&ex, "a.txt", "lower");
    done(ex);
    assert_eq!(fx.read("A.txt"), "upper");
    assert_eq!(fx.read("a 2.txt"), "lower");
    assert_eq!(fx.names().len(), 2);
}

#[cfg(target_os = "macos")]
#[test]
fn names_differing_only_by_case_or_accents_are_never_lost() {
    for (one, two, kept) in [
        ("A.txt", "a.txt", "a 2.txt"),
        ("\u{e9}.txt", "e\u{301}.txt", "e\u{301} 2.txt"),
        ("Dir/f.txt", "dir/f.txt", "dir/f 2.txt"),
    ] {
        for overwrite in [false, true] {
            let fx = Fixture::new();
            let ex = fx.open(overwrite, None);
            put(&ex, one, "one");
            put(&ex, two, "two");
            assert_eq!(skipped(&done(ex)), [two]);
            assert_eq!(fx.read(one), "one");
            assert_eq!(fx.read(kept), "two");
        }
    }
}

/// Both are open at once, as in a parallel ZIP extraction, over a file that existed before.
#[cfg(target_os = "macos")]
#[test]
fn case_conflict_is_found_between_files_written_at_the_same_time() {
    for existed in [false, true] {
        let fx = Fixture::new();
        if existed {
            fs::write(fx.dest.join("a.txt"), "old").unwrap();
        }
        let ex = fx.open(true, None);
        let mut one = ex.file("A.txt", EntryMeta::default()).unwrap().unwrap();
        let mut two = ex.file("a.txt", EntryMeta::default()).unwrap().unwrap();
        one.write_all(b"one").unwrap();
        two.write_all(b"two").unwrap();
        one.commit().unwrap();
        two.commit().unwrap();
        done(ex);
        assert_eq!(fx.read("A.txt"), "one");
        assert_eq!(fx.read("a 2.txt"), "two");
        assert_eq!(fx.names().len(), 2);
    }
}

#[test]
fn many_threads_share_one_extractor() {
    let fx = Fixture::new();
    let ex = fx.open(false, None);
    std::thread::scope(|scope| {
        for t in 0..8 {
            let ex = &ex;
            scope.spawn(move || {
                for i in 0..25 {
                    put(ex, &format!("shared/deep/{i}/{t}.txt"), &format!("{t}-{i}"));
                }
            });
        }
    });
    assert_eq!(done(ex).files_processed, 200);
    assert_eq!(fx.read("shared/deep/24/7.txt"), "7-24");
}

// ---- Unsafe names, progress, pause and cancel ----

#[test]
fn unsafe_names_are_errors() {
    let fx = Fixture::new();
    let ex = fx.open(true, None);
    for bad in ["../evil", "/etc/evil", "a/../../evil", "C:\\evil", ""] {
        let meta = EntryMeta::default();
        let is_unsafe = |e| matches!(e, RustyRarError::UnsafePath { .. });
        assert!(
            ex.file(bad, meta).err().is_some_and(is_unsafe),
            "file '{bad}'"
        );
        assert!(
            ex.dir(bad, meta).err().is_some_and(is_unsafe),
            "dir '{bad}'"
        );
        assert!(
            ex.symlink(bad, "t").err().is_some_and(is_unsafe),
            "symlink '{bad}'"
        );
        assert!(
            ex.hardlink(bad, "t").err().is_some_and(is_unsafe),
            "hardlink '{bad}'"
        );
    }
    assert!(!fx.parent.join("evil").exists());
}

#[cfg(windows)]
#[test]
fn a_drive_prefix_in_a_later_segment_is_an_error() {
    let fx = Fixture::new();
    let ex = fx.open(true, None);
    let meta = EntryMeta::default();
    for bad in ["a/C:evil.txt", "./C:/evil.txt", "a/file.txt:stream"] {
        let is_unsafe = |e| matches!(e, RustyRarError::UnsafePath { .. });
        assert!(
            ex.file(bad, meta).err().is_some_and(is_unsafe),
            "file '{bad}'"
        );
        assert!(
            ex.dir(bad, meta).err().is_some_and(is_unsafe),
            "dir '{bad}'"
        );
        assert!(
            ex.symlink(bad, "t").err().is_some_and(is_unsafe),
            "symlink '{bad}'"
        );
        assert!(
            ex.hardlink(bad, "t").err().is_some_and(is_unsafe),
            "hardlink '{bad}'"
        );
    }
    // Links are never created on Windows, so a target with a drive prefix is only reported.
    ex.symlink("s", "a/C:evil.txt").unwrap();
    ex.hardlink("h", "a/C:evil.txt").unwrap();
    assert_eq!(skipped(&done(ex)), ["s", "h"]);
    assert!(fx.names().is_empty());
}

#[test]
fn writing_reports_progress_and_stops_on_cancel() {
    let fx = Fixture::new();
    fs::write(fx.dest.join("a.txt"), "old").unwrap();
    let ex = fx.open(true, None);
    let mut out = ex.file("a.txt", EntryMeta::default()).unwrap().unwrap();
    out.write_all(b"12345").unwrap();
    let now = fx.tracker.snapshot();
    assert_eq!((now.bytes_done, now.files_done), (5, 0));
    assert_eq!(now.current_file, "a.txt");

    fx.cancel.cancel();
    assert!(out.write_all(b"more").is_err());
    assert!(matches!(out.commit(), Err(RustyRarError::Cancelled)));
    assert!(matches!(
        ex.finish(ArchiveFormat::Tar, 1),
        Err(RustyRarError::Cancelled)
    ));
    assert_eq!(fx.read("a.txt"), "old");
    assert_eq!(fx.names(), ["a.txt"]);
}

#[test]
fn writing_waits_while_paused() {
    let fx = Fixture::new();
    let ex = fx.open(true, None);
    let mut out = ex.file("a.txt", EntryMeta::default()).unwrap().unwrap();
    fx.cancel.pause();
    std::thread::scope(|scope| {
        let writer = scope.spawn(move || {
            out.write_all(b"data").unwrap();
            out.commit().unwrap();
        });
        std::thread::sleep(Duration::from_millis(100));
        assert_eq!(fx.tracker.snapshot().bytes_done, 0);
        fx.cancel.resume();
        writer.join().unwrap();
    });
    assert_eq!(fx.read("a.txt"), "data");
}

// ---- The entry point ----

#[test]
fn extract_archive_with_asks_before_it_replaces() {
    let fx = Fixture::new();
    let archive = fx.parent.join("t.tar");
    let mut tar = tar::Builder::new(fs::File::create(&archive).unwrap());
    let mut header = tar::Header::new_gnu();
    header.set_size(3);
    tar.append_data(&mut header, "a.txt", &b"new"[..]).unwrap();
    tar.finish().unwrap();
    fs::write(fx.dest.join("a.txt"), "old").unwrap();

    let opts = ExtractOptions {
        archive_path: archive,
        target: ExtractTarget::Custom(fx.dest.clone()),
        password: None,
        selected_entries: Vec::new(),
        overwrite: true,
        name_encoding: Default::default(),
    };
    let summary = extract_archive_with(&opts, 1, &fx.tracker, &fx.cancel, Some(&skip)).unwrap();
    assert_eq!(skipped(&summary), ["a.txt"]);
    assert_eq!(fx.read("a.txt"), "old");
    extract_archive_with(&opts, 1, &fx.tracker, &fx.cancel, None).unwrap();
    assert_eq!(fx.read("a.txt"), "new");
}

// ---- Permissions, dates and links ----

#[cfg(windows)]
#[test]
fn links_are_reported_on_windows() {
    let fx = Fixture::new();
    let ex = fx.open(true, None);
    put(&ex, "f", "x");
    ex.symlink("s", "f").unwrap();
    ex.hardlink("h", "f").unwrap();
    assert_eq!(skipped(&done(ex)), ["s", "h"]);
    assert_eq!(fx.names(), ["f"]);
}

#[cfg(unix)]
mod unix {
    use super::*;
    use std::os::unix::fs::{MetadataExt, PermissionsExt, symlink};

    fn mode(path: &Path) -> u32 {
        fs::symlink_metadata(path).unwrap().mode() & 0o7777
    }

    fn meta(mode: u32, secs: u64) -> EntryMeta {
        EntryMeta {
            mode: Some(mode),
            modified: Some(SystemTime::UNIX_EPOCH + Duration::from_secs(secs)),
        }
    }

    fn is_link(path: &Path) -> bool {
        fs::symlink_metadata(path).is_ok_and(|m| m.is_symlink())
    }

    fn put_with(ex: &Extractor<'_>, name: &str, meta: EntryMeta) {
        let mut out = ex.file(name, meta).unwrap().unwrap();
        out.write_all(b"data").unwrap();
        out.commit().unwrap();
    }

    /// `:` has no special meaning here, in names and in link targets.
    #[test]
    fn names_with_a_colon_are_extracted() {
        let fx = Fixture::new();
        let ex = fx.open(false, None);
        put(&ex, "a/C:evil.txt", "one");
        put(&ex, "./C:/evil.txt", "two");
        ex.symlink("s", "a/C:evil.txt").unwrap();
        ex.hardlink("h", "a/C:evil.txt").unwrap();
        let summary = done(ex);
        assert!(summary.skipped.is_empty());
        assert_eq!(fx.read("a/C:evil.txt"), "one");
        assert_eq!(fx.read("C:/evil.txt"), "two");
        assert_eq!((fx.read("s"), fx.read("h")), ("one".into(), "one".into()));
        assert_eq!(fx.names(), ["C:", "a", "h", "s"]);
    }

    #[test]
    fn special_bits_are_not_restored() {
        let fx = Fixture::new();
        let ex = fx.open(false, None);
        put_with(&ex, "run", meta(0o4755, 1_577_836_800));
        ex.dir("d", meta(0o7750, 1_577_836_800)).unwrap();
        done(ex);
        assert_eq!(mode(&fx.dest.join("run")), 0o755);
        assert_eq!(
            fs::metadata(fx.dest.join("run")).unwrap().mtime(),
            1_577_836_800
        );
        assert_eq!(mode(&fx.dest.join("d")), 0o750);
    }

    #[test]
    fn a_file_without_a_mode_gets_the_normal_one() {
        let fx = Fixture::new();
        fs::write(fx.parent.join("normal"), "").unwrap();
        let ex = fx.open(false, None);
        put(&ex, "a", "x");
        done(ex);
        assert_eq!(mode(&fx.dest.join("a")), mode(&fx.parent.join("normal")));
    }

    #[test]
    fn folder_modes_and_dates_are_set_last() {
        let fx = Fixture::new();
        let ex = fx.open(false, None);
        ex.dir("ro", meta(0o555, 1_000_000_000)).unwrap();
        ex.dir("ro/in", meta(0o555, 1_100_000_000)).unwrap();
        put(&ex, "ro/in/f", "x");
        ex.symlink("ro/in/link", "f").unwrap();
        done(ex);
        for (name, secs) in [("ro", 1_000_000_000), ("ro/in", 1_100_000_000)] {
            let path = fx.dest.join(name);
            assert_eq!(mode(&path), 0o555);
            assert_eq!(fs::metadata(&path).unwrap().mtime(), secs);
        }
        assert_eq!(fx.read("ro/in/link"), "x");
        // Let the temporary folder be deleted.
        for name in ["ro", "ro/in"] {
            fs::set_permissions(fx.dest.join(name), fs::Permissions::from_mode(0o755)).unwrap();
        }
    }

    #[test]
    fn a_folder_is_reported_by_its_entry_name() {
        let fx = Fixture::new();
        let ex = fx.open(false, None);
        ex.dir("d/in/", meta(0o755, 0)).unwrap();
        // A folder that cannot be opened, so its details cannot be set.
        fs::set_permissions(fx.dest.join("d/in"), fs::Permissions::from_mode(0o000)).unwrap();
        let summary = done(ex);
        assert_eq!(skipped(&summary), ["d/in"]);
        fs::set_permissions(fx.dest.join("d/in"), fs::Permissions::from_mode(0o755)).unwrap();
    }

    /// One folder is reached through an old link and the one inside it directly. The destination
    /// is itself a link to a deeper place, so resolved paths have more parts than others.
    #[test]
    fn folders_reached_through_links_are_also_closed_last() {
        let fx = Fixture::new();
        let deep = fx.parent.join("1/2/3/4/deep");
        fs::create_dir_all(deep.join("real")).unwrap();
        symlink("real", deep.join("link")).unwrap();
        let dest = fx.parent.join("short");
        symlink(&deep, &dest).unwrap();
        let ex = Extractor::new(&dest, false, None, &fx.tracker, &fx.cancel).unwrap();
        ex.dir("link/closed", meta(0o600, 1_000_000_000)).unwrap();
        ex.dir("real/closed/in", meta(0o700, 1_000_000_000))
            .unwrap();
        let summary = done(ex);
        let closed = deep.join("real/closed");
        assert_eq!(mode(&closed), 0o600);
        fs::set_permissions(&closed, fs::Permissions::from_mode(0o755)).unwrap();
        assert!(summary.skipped.is_empty(), "{:?}", summary.skipped);
        assert_eq!(mode(&closed.join("in")), 0o700);
    }

    #[test]
    fn an_existing_folder_keeps_its_mode_and_date() {
        let fx = Fixture::new();
        let dir = fx.dest.join("d");
        fs::create_dir(&dir).unwrap();
        fs::set_permissions(&dir, fs::Permissions::from_mode(0o700)).unwrap();
        let before = fs::metadata(&dir).unwrap().mtime();
        let ex = fx.open(true, None);
        ex.dir("d", meta(0o777, 1_000_000_000)).unwrap();
        done(ex);
        assert_eq!(mode(&dir), 0o700);
        assert_eq!(fs::metadata(&dir).unwrap().mtime(), before);
    }

    #[test]
    fn contained_symlink_is_created() {
        let fx = Fixture::new();
        let ex = fx.open(false, None);
        ex.symlink("d/up", "../run.sh").unwrap();
        ex.symlink("dangling", "not-there").unwrap();
        put(&ex, "run.sh", "x");
        assert!(
            !is_link(&fx.dest.join("d/up")),
            "links must wait for finish"
        );
        let summary = done(ex);
        assert_eq!(
            fs::read_link(fx.dest.join("d/up")).unwrap(),
            Path::new("../run.sh")
        );
        assert_eq!(fx.read("d/up"), "x");
        assert!(is_link(&fx.dest.join("dangling")));
        assert!(summary.skipped.is_empty());
        assert_eq!(summary.files_processed, 3);
    }

    #[test]
    fn escaping_symlink_is_skipped_and_reported() {
        let fx = Fixture::new();
        let ex = fx.open(true, None);
        let targets = ["../../etc/passwd", "/etc/passwd", "..", "d/../../x", ""];
        for (i, target) in targets.iter().enumerate() {
            ex.symlink(&format!("l{i}"), target).unwrap();
        }
        let summary = done(ex);
        assert_eq!(skipped(&summary), ["l0", "l1", "l2", "l3", "l4"]);
        assert!(fx.names().is_empty());
    }

    #[test]
    fn link_escaping_through_another_link_is_removed() {
        // In both orders, and also when the end of the path does not exist yet.
        for (links, bad) in [
            ([("x", "."), ("y", "x/..")], "y"),
            ([("y", "x/.."), ("x", ".")], "y"),
            ([("x", "."), ("y", "x/../not-there")], "y"),
            ([("y", "x/../not-there"), ("x", ".")], "y"),
        ] {
            let fx = Fixture::new();
            let ex = fx.open(false, None);
            for (name, target) in links {
                ex.symlink(name, target).unwrap();
            }
            let summary = done(ex);
            assert_eq!(skipped(&summary), [bad], "{links:?}");
            assert_eq!(fx.names(), ["x"], "{links:?}");
        }
    }

    #[test]
    fn a_removed_link_gives_the_old_file_back() {
        let fx = Fixture::new();
        fs::write(fx.dest.join("y"), "old").unwrap();
        let ex = fx.open(true, None);
        ex.symlink("y", "x/..").unwrap();
        ex.symlink("x", ".").unwrap();
        let summary = done(ex);
        assert_eq!(skipped(&summary), ["y"]);
        assert_eq!(fx.read("y"), "old");
        assert_eq!(fx.names(), ["x", "y"]);
    }

    #[test]
    fn no_unsafe_link_stays_when_finish_fails() {
        let fx = Fixture::new();
        fs::write(fx.dest.join("y"), "old").unwrap();
        let ask = |p: &Path| {
            if p.ends_with("z") {
                fx.cancel.cancel();
            }
            ConflictChoice::Replace
        };
        let ex = fx.open(false, Some(&ask));
        ex.symlink("y", "x/..").unwrap();
        ex.symlink("x", ".").unwrap();
        ex.symlink("z", "x").unwrap();
        fs::write(fx.dest.join("z"), "appeared").unwrap();
        let res = ex.finish(ArchiveFormat::Tar, 1);
        assert!(matches!(res, Err(RustyRarError::Cancelled)));
        assert_eq!(fx.read("y"), "old");
        assert_eq!(fx.names(), ["y", "z"]);
    }

    /// `P` takes the place of `p` and is then removed, which brings `p` back.
    #[cfg(target_os = "macos")]
    #[test]
    fn a_link_is_checked_again_when_the_one_that_replaced_it_is_removed() {
        let fx = Fixture::new();
        let ex = fx.open(false, Some(&replace));
        put(&ex, "t", "target");
        ex.symlink("p", "t").unwrap();
        ex.symlink("P", "x/..").unwrap();
        ex.symlink("x", ".").unwrap();
        let summary = done(ex);
        assert_eq!(skipped(&summary), ["P"]);
        assert_eq!(fs::read_link(fx.dest.join("p")).unwrap(), Path::new("t"));
        assert_eq!(fx.names().len(), 3);

        // The one that comes back can be unsafe too.
        let fx = Fixture::new();
        let ex = fx.open(false, Some(&replace));
        ex.symlink("p", "x/../t").unwrap();
        ex.symlink("P", "x/..").unwrap();
        ex.symlink("x", ".").unwrap();
        let summary = done(ex);
        assert_eq!(skipped(&summary), ["P", "p"]);
        assert_eq!(fx.names(), ["x"]);
    }

    #[test]
    fn link_loops_are_removed() {
        let fx = Fixture::new();
        let ex = fx.open(false, None);
        ex.symlink("a", "b").unwrap();
        ex.symlink("b", "a").unwrap();
        let summary = done(ex);
        let mut reported = skipped(&summary);
        reported.sort();
        assert_eq!(reported, ["a", "b"]);
        assert!(fx.names().is_empty());
    }

    #[test]
    fn file_below_an_archive_symlink_is_not_written_through_it() {
        for link_first in [true, false] {
            let fx = Fixture::new();
            let ex = fx.open(false, None);
            ex.dir("real", EntryMeta::default()).unwrap();
            if link_first {
                ex.symlink("link", "real").unwrap();
            }
            put(&ex, "link/f.txt", "x");
            if !link_first {
                ex.symlink("link", "real").unwrap();
            }
            let summary = done(ex);
            assert_eq!(skipped(&summary), ["link"]);
            assert!(!is_link(&fx.dest.join("link")));
            assert_eq!(fx.read("link/f.txt"), "x");
            assert!(!fx.dest.join("real/f.txt").exists());
        }
    }

    #[test]
    fn a_link_replaces_an_earlier_file_and_a_later_file_replaces_a_link() {
        let fx = Fixture::new();
        let ex = fx.open(false, None);
        put(&ex, "t", "target");
        put(&ex, "a", "file");
        ex.symlink("a", "t").unwrap();
        ex.symlink("b", "t").unwrap();
        put(&ex, "b", "file");
        ex.symlink("c", "a").unwrap();
        ex.symlink("c", "t").unwrap();
        let summary = done(ex);
        assert!(is_link(&fx.dest.join("a")));
        assert_eq!(fx.read("b"), "file");
        assert_eq!(fs::read_link(fx.dest.join("c")).unwrap(), Path::new("t"));
        assert!(summary.skipped.is_empty());
        assert_eq!(fx.names(), ["a", "b", "c", "t"]);
    }

    #[test]
    fn an_existing_symlink_is_replaced_not_followed() {
        let fx = Fixture::new();
        fs::write(fx.parent.join("outside"), "safe").unwrap();
        for name in ["file", "link"] {
            symlink(fx.parent.join("outside"), fx.dest.join(name)).unwrap();
        }
        let ex = fx.open(false, None);
        let res = try_put(&ex, "file", "new");
        assert!(matches!(res, Err(RustyRarError::AlreadyExists(_))));
        drop(ex);

        let ex = fx.open(true, None);
        put_with(&ex, "file", meta(0o600, 1_000_000_000));
        ex.symlink("link", "file").unwrap();
        done(ex);
        assert!(!is_link(&fx.dest.join("file")));
        assert_eq!(
            fs::read_link(fx.dest.join("link")).unwrap(),
            Path::new("file")
        );
        assert_eq!(
            fs::read_to_string(fx.parent.join("outside")).unwrap(),
            "safe"
        );
        assert_eq!(mode(&fx.parent.join("outside")) & 0o600, 0o600);
    }

    #[test]
    fn an_existing_folder_link_out_of_the_destination_is_an_error() {
        let fx = Fixture::new();
        let outside = fx.parent.join("outside");
        fs::create_dir(&outside).unwrap();
        symlink(&outside, fx.dest.join("d")).unwrap();
        let ex = fx.open(true, None);
        for name in ["d/f", "d/new/f"] {
            let res = try_put(&ex, name, "x");
            assert!(
                matches!(res, Err(RustyRarError::UnsafePath { .. })),
                "{name}"
            );
        }
        assert!(ex.dir("d", meta(0o777, 0)).is_err());
        assert_eq!(fs::read_dir(&outside).unwrap().count(), 0);
    }

    /// `p` is an old link inside the destination. The archive points it somewhere else, then adds
    /// a link below it: that one must land where `p` led when the entry was read.
    #[test]
    fn links_are_not_created_through_a_replaced_link() {
        let fx = Fixture::new();
        fs::create_dir(fx.dest.join("one")).unwrap();
        fs::create_dir(fx.dest.join("two")).unwrap();
        symlink("one", fx.dest.join("p")).unwrap();
        let ex = fx.open(true, None);
        ex.symlink("p", "two").unwrap();
        ex.symlink("p/x", "y").unwrap();
        done(ex);
        assert!(is_link(&fx.dest.join("one/x")));
        assert!(!is_link(&fx.dest.join("two/x")));
    }

    #[test]
    fn hardlink_shares_the_extracted_file() {
        let fx = Fixture::new();
        fs::write(fx.dest.join("t"), "old").unwrap();
        let ex = fx.open(false, Some(&keep_both));
        ex.hardlink("before", "t").unwrap();
        put(&ex, "t", "new");
        ex.hardlink("d/after", "./t").unwrap();
        ex.hardlink("t", "t").unwrap();
        let summary = done(ex);
        // The link follows the archive's file to its new name, not the old file on disk.
        assert_eq!(fx.read("before"), "new");
        assert_eq!(fx.read("d/after"), "new");
        assert_eq!(fx.read("t 2"), "new");
        assert_eq!(fx.read("t"), "old");
        let ino = |n: &str| fs::metadata(fx.dest.join(n)).unwrap().ino();
        assert_eq!(ino("before"), ino("t 2"));
        assert_eq!(fx.names(), ["before", "d", "t", "t 2"]);
        assert!(summary.skipped.is_empty());
    }

    #[test]
    fn hardlink_to_anything_but_an_extracted_file_is_reported() {
        let fx = Fixture::new();
        fs::write(fx.parent.join("secret"), "s").unwrap();
        fs::write(fx.dest.join("mine"), "m").unwrap();
        symlink("../secret", fx.dest.join("way-out")).unwrap();
        let ex = fx.open(true, None);
        let secret = fx.parent.join("secret");
        ex.dir("dir", EntryMeta::default()).unwrap();
        ex.symlink("s", "mine").unwrap();
        let targets = [
            "../secret",
            secret.to_str().unwrap(),
            "way-out",
            "mine",
            "none",
            "dir",
            "s",
        ];
        for (i, target) in targets.iter().enumerate() {
            ex.hardlink(&format!("h{i}"), target).unwrap();
        }
        let summary = done(ex);
        let mut reported = skipped(&summary);
        reported.sort();
        assert_eq!(reported, ["h0", "h1", "h2", "h3", "h4", "h5", "h6"]);
        assert_eq!(fx.names(), ["dir", "mine", "s", "way-out"]);
    }

    #[test]
    fn conflict_choices_apply_to_links() {
        let fx = Fixture::new();
        for name in ["s", "h", "gone"] {
            fs::write(fx.dest.join(name), "old").unwrap();
        }
        let ask = |p: &Path| {
            if p.ends_with("gone") {
                ConflictChoice::Skip
            } else {
                ConflictChoice::KeepBoth
            }
        };
        let ex = fx.open(false, Some(&ask));
        put(&ex, "t", "new");
        ex.symlink("s", "t").unwrap();
        ex.hardlink("h", "t").unwrap();
        ex.symlink("gone", "t").unwrap();
        let summary = done(ex);
        assert_eq!(fx.names(), ["gone", "h", "h 2", "s", "s 2", "t"]);
        assert_eq!((fx.read("s"), fx.read("h")), ("old".into(), "old".into()));
        assert_eq!(skipped(&summary), ["gone"]);

        let ex = fx.open(false, None);
        assert!(matches!(
            ex.symlink("s", "t"),
            Err(RustyRarError::AlreadyExists(_))
        ));
    }

    #[cfg(target_os = "macos")]
    #[test]
    fn a_link_differing_only_by_case_from_a_file_keeps_both() {
        let fx = Fixture::new();
        let ex = fx.open(true, None);
        ex.symlink("L", "t").unwrap();
        put(&ex, "l", "file");
        ex.dir("real", EntryMeta::default()).unwrap();
        put(&ex, "real/x", "x");
        ex.symlink("Real", "l").unwrap();
        let summary = done(ex);
        assert_eq!(fx.read("l"), "file");
        assert!(is_link(&fx.dest.join("L 2")));
        assert_eq!(fx.read("real/x"), "x");
        assert_eq!(skipped(&summary), ["Real", "L"]);
    }
}
