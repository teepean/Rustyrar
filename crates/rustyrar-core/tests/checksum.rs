//! Checksums of files on the disk.
#![cfg(unix)]

use rustyrar_core::{
    CancelToken, ChecksumKind, FileChecksums, ProgressEvent, ProgressTracker, RustyRarError,
    checksum_files,
};
use std::fs::{self, File};
use std::io::Write;
use std::os::unix::fs::{PermissionsExt, symlink};
use std::os::unix::net::UnixListener;
use std::path::{Path, PathBuf};
use std::process::Command;
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Arc, Mutex, mpsc};
use std::time::{Duration, Instant};
use tempfile::TempDir;

const ALL: [ChecksumKind; 5] = [
    ChecksumKind::Crc32,
    ChecksumKind::Md5,
    ChecksumKind::Sha1,
    ChecksumKind::Sha256,
    ChecksumKind::Sha512,
];

struct Fixture(TempDir);

impl Fixture {
    fn new() -> Self {
        Self(TempDir::new().unwrap())
    }

    fn path(&self, name: &str) -> PathBuf {
        self.0.path().join(name)
    }

    fn write(&self, name: &str, content: &[u8]) -> PathBuf {
        let path = self.path(name);
        fs::create_dir_all(path.parent().unwrap()).unwrap();
        fs::write(&path, content).unwrap();
        path
    }

    fn pipe(&self, name: &str) -> PathBuf {
        let path = self.path(name);
        assert!(
            Command::new("mkfifo")
                .arg(&path)
                .status()
                .unwrap()
                .success()
        );
        path
    }
}

/// Fails if it takes long, as when it waits for a pipe.
fn sums_with(
    paths: &[PathBuf],
    kinds: &[ChecksumKind],
    tracker: ProgressTracker,
    cancel: &CancelToken,
) -> Result<Vec<FileChecksums>, RustyRarError> {
    let (done, result) = mpsc::channel();
    let (paths, kinds, cancel) = (paths.to_vec(), kinds.to_vec(), cancel.clone());
    std::thread::spawn(move || {
        let _ = done.send(checksum_files(&paths, &kinds, &tracker, &cancel));
    });
    result
        .recv_timeout(Duration::from_secs(60))
        .expect("it hangs or has panicked")
}

fn sums(paths: &[PathBuf]) -> Result<Vec<FileChecksums>, RustyRarError> {
    sums_with(
        paths,
        &[ChecksumKind::Crc32],
        ProgressTracker::noop("checksum"),
        &CancelToken::new(),
    )
}

fn listed(paths: &[PathBuf]) -> Vec<PathBuf> {
    sums(paths)
        .unwrap()
        .into_iter()
        .map(|file| file.path)
        .collect()
}

fn assert_error_names(paths: &[PathBuf], name: &Path, text: &str) {
    let error = sums(paths).unwrap_err().to_string();
    assert!(
        error.contains(name.to_str().unwrap()) && error.contains(text),
        "{error}"
    );
}

#[test]
fn known_values() {
    let fx = Fixture::new();
    let abc = fx.write("abc", b"abc");
    let shasum = Command::new("shasum")
        .args(["-a", "512"])
        .arg(&abc)
        .output()
        .unwrap();
    let shasum = String::from_utf8(shasum.stdout).unwrap();
    let sha512 = shasum.split(' ').next().unwrap();
    assert_eq!(sha512.len(), 128);
    let expected = [
        "352441C2",
        "900150983cd24fb0d6963f7d28e17f72",
        "a9993e364706816aba3e25717850c26c9cd0d89d",
        "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad",
        sha512,
    ];
    let expected: Vec<_> = ALL.into_iter().zip(expected.map(str::to_owned)).collect();
    let tracker = || ProgressTracker::noop("checksum");
    let paths = [abc.clone()];
    let result = sums_with(&paths, &ALL, tracker(), &CancelToken::new()).unwrap();
    assert_eq!(
        result,
        [FileChecksums {
            path: abc,
            size: 3,
            values: expected.clone()
        }]
    );

    // In the order that was asked for.
    let kinds = [ALL[3], ALL[0]];
    let result = sums_with(&paths, &kinds, tracker(), &CancelToken::new()).unwrap();
    assert_eq!(result[0].values, [expected[3].clone(), expected[0].clone()]);

    let empty = sums(&[fx.write("empty", b"")]).unwrap();
    assert_eq!(
        (empty[0].size, empty[0].values[0].1.as_str()),
        (0, "00000000")
    );
}

#[test]
fn a_file_of_several_blocks_is_read_completely() {
    let fx = Fixture::new();
    let data: Vec<u8> = (0..5_000_011u32)
        .map(|i| (i.wrapping_mul(2_654_435_761) >> 13) as u8)
        .collect();
    let file = fx.write("big", &data);
    let shasum = Command::new("shasum")
        .args(["-a", "256"])
        .arg(&file)
        .output()
        .unwrap();
    let shasum = String::from_utf8(shasum.stdout).unwrap();
    let kinds = [ChecksumKind::Sha256, ChecksumKind::Crc32];
    let tracker = ProgressTracker::noop("checksum");
    let result = sums_with(&[file], &kinds, tracker, &CancelToken::new()).unwrap();
    assert_eq!(result[0].size, data.len() as u64);
    assert_eq!(result[0].values[0].1, shasum[..64]);
    assert_eq!(
        result[0].values[1].1,
        format!("{:08X}", crc32fast::hash(&data))
    );
}

#[test]
fn kinds_are_named_in_snake_case() {
    let names = serde_json::to_string(&ALL).unwrap();
    assert_eq!(names, r#"["crc32","md5","sha1","sha256","sha512"]"#);
}

#[test]
fn folder_lists_every_file() {
    let fx = Fixture::new();
    for name in [
        "d/b",
        "d/a.txt",
        "d/a/z",
        "d/a/ä *[1]",
        "d/.hidden",
        "d/c/empty",
        "first",
    ] {
        fx.write(name, name.as_bytes());
    }
    fs::create_dir(fx.path("d/nothing")).unwrap();
    fs::hard_link(fx.path("d/b"), fx.path("d/same")).unwrap();
    symlink("b", fx.path("d/link")).unwrap();
    symlink("a", fx.path("d/folder link")).unwrap();
    symlink("missing", fx.path("d/broken link")).unwrap();
    fx.pipe("d/pipe");
    let _socket = UnixListener::bind(fx.path("d/socket")).unwrap();

    let expected = [
        "z",
        "d/.hidden",
        "d/a/z",
        "d/a/ä *[1]",
        "d/a.txt",
        "d/b",
        "d/c/empty",
        "d/same",
        "first",
    ];
    let z = fx.write("z", b"");
    let result = listed(&[z, fx.path("d"), fx.path("first")]);
    assert_eq!(result, expected.map(|name| fx.path(name)));
    assert_eq!(sums(&[fx.path("d/nothing")]).unwrap(), []);
}

#[test]
fn a_link_is_followed_only_as_an_input_and_to_a_file() {
    let fx = Fixture::new();
    fx.write("d/a", b"abc");
    for (link, target) in [
        ("to a", "d/a"),
        ("to d", "d"),
        ("broken", "missing"),
        ("to p", "pipe"),
    ] {
        symlink(target, fx.path(link)).unwrap();
    }
    fx.pipe("pipe");
    let result = sums(&[fx.path("to a")]).unwrap();
    assert_eq!((&result[0].path, result[0].size), (&fx.path("to a"), 3));
    assert_eq!(result[0].values[0].1, "352441C2");
    for link in ["to d", "to d/", "to d//"] {
        assert_error_names(&[fx.path(link)], &fx.path(link), "link to a folder");
    }
    // A real folder may end with a slash.
    assert_eq!(listed(&[fx.path("d/")]), [fx.path("d/a")]);
    assert_error_names(&[fx.path("broken")], &fx.path("broken"), "cannot read");
    assert_error_names(&[fx.path("to p")], &fx.path("to p"), "not a regular file");
}

#[test]
fn special_files_as_inputs_are_an_error() {
    let fx = Fixture::new();
    let a = fx.write("a", b"abc");
    let _socket = UnixListener::bind(fx.path("socket")).unwrap();
    for path in [
        fx.pipe("pipe"),
        fx.path("socket"),
        PathBuf::from("/dev/null"),
    ] {
        assert_error_names(&[a.clone(), path.clone()], &path, "not a regular file");
    }
}

#[test]
fn a_file_chosen_twice_is_listed_once() {
    let fx = Fixture::new();
    let a = fx.write("d/a", b"abc");
    let b = fx.write("d/b", b"abc");
    symlink("d/a", fx.path("link")).unwrap();
    let dotted = fx.path("d/../d/./a");
    assert_eq!(
        listed(&[b.clone(), a.clone(), b.clone(), dotted.clone()]),
        [b.clone(), a.clone()]
    );
    assert_eq!(
        listed(&[b.clone(), fx.path("d"), fx.path("d")]),
        [b.clone(), a.clone()]
    );
    assert_eq!(
        listed(&[fx.path("link"), fx.path("d")]),
        [fx.path("link"), b]
    );
    assert_eq!(listed(&[dotted.clone(), a]), [dotted]);
}

#[test]
fn what_cannot_be_read_is_named() {
    let fx = Fixture::new();
    let a = fx.write("a", b"abc");
    let secret = fx.write("d/secret", b"abc");
    let closed = fx.path("closed");
    fs::create_dir(&closed).unwrap();
    for path in [&secret, &closed] {
        fs::set_permissions(path, fs::Permissions::from_mode(0o000)).unwrap();
    }
    assert_error_names(&[a.clone(), fx.path("d")], &secret, "cannot read");
    assert_error_names(&[a.clone(), closed.clone()], &closed, "cannot read");
    assert_error_names(&[a, fx.path("missing")], &fx.path("missing"), "cannot read");
    fs::set_permissions(&closed, fs::Permissions::from_mode(0o755)).unwrap();
}

/// Calls `act` once, when some of the first file was read.
fn act_while_reading(act: impl Fn() + Send + Sync + 'static) -> ProgressTracker {
    let acted = AtomicU64::new(0);
    ProgressTracker::new("checksum", 0, 0, move |event: ProgressEvent| {
        if event.bytes_done > 0 && event.files_done == 0 && acted.swap(1, Ordering::SeqCst) == 0 {
            act();
        }
    })
}

const LARGE: usize = 64 << 20;

/// A file with a hole takes no space.
fn large(fx: &Fixture) -> PathBuf {
    let path = fx.path("large");
    File::create(&path).unwrap().set_len(LARGE as u64).unwrap();
    path
}

#[test]
fn a_file_that_changes_its_size_is_named() {
    let grow = |path: &Path| {
        File::options()
            .append(true)
            .open(path)
            .unwrap()
            .write_all(b"more")
            .unwrap();
    };
    let shrink = |path: &Path| {
        File::options()
            .write(true)
            .open(path)
            .unwrap()
            .set_len(10)
            .unwrap();
    };
    for change in [grow, shrink] as [fn(&Path); 2] {
        let fx = Fixture::new();
        let path = large(&fx);
        let changed = path.clone();
        let tracker = act_while_reading(move || change(&changed));
        let result = sums_with(
            std::slice::from_ref(&path),
            &ALL,
            tracker,
            &CancelToken::new(),
        );
        let error = result.unwrap_err().to_string();
        assert!(error.contains(path.to_str().unwrap()), "{error}");
        assert!(error.contains("while it was being read"), "{error}");
    }
}

#[test]
fn cancel_and_pause_react_quickly() {
    let fx = Fixture::new();
    let path = large(&fx);

    let cancel = CancelToken::new();
    let cancelled = Arc::new(Mutex::new(None));
    let (token, at) = (cancel.clone(), cancelled.clone());
    let tracker = act_while_reading(move || {
        *at.lock().unwrap() = Some(Instant::now());
        token.cancel();
    });
    let result = sums_with(std::slice::from_ref(&path), &ALL, tracker, &cancel);
    assert!(
        matches!(result, Err(RustyRarError::Cancelled)),
        "{result:?}"
    );
    let waited = cancelled.lock().unwrap().unwrap().elapsed();
    assert!(waited < Duration::from_secs(1), "{waited:?}");

    // Paused before it starts: nothing is read until it goes on.
    let cancel = CancelToken::new();
    cancel.pause();
    let read = Arc::new(AtomicU64::new(0));
    let seen = read.clone();
    let tracker = ProgressTracker::new("checksum", 0, 0, move |event| {
        seen.store(event.bytes_done, Ordering::SeqCst);
    });
    let small = fx.write("small", b"abc");
    let token = cancel.clone();
    let job = std::thread::spawn(move || sums_with(&[small], &ALL, tracker, &token));
    std::thread::sleep(Duration::from_millis(300));
    assert!(!job.is_finished());
    assert_eq!(read.load(Ordering::SeqCst), 0);
    cancel.resume();
    assert_eq!(job.join().unwrap().unwrap().len(), 1);
    assert_eq!(read.load(Ordering::SeqCst), 3);
}

#[test]
fn progress_counts_bytes_and_files() {
    let fx = Fixture::new();
    fx.write("d/a", &[1; 3_000_000]);
    fx.write("d/b", b"abc");
    let last = Arc::new(Mutex::new(None));
    let seen = last.clone();
    let tracker = ProgressTracker::new("checksum", 0, 0, move |event: ProgressEvent| {
        *seen.lock().unwrap() = Some(event);
    });
    sums_with(&[fx.path("d")], &ALL, tracker, &CancelToken::new()).unwrap();
    let event = last.lock().unwrap().take().unwrap();
    assert_eq!((event.files_done, event.files_total), (2, 2));
    assert_eq!(
        (event.bytes_done, event.bytes_total),
        (3_000_003, 3_000_003)
    );
    assert!(
        event.current_file.ends_with("d/b"),
        "{}",
        event.current_file
    );
}
