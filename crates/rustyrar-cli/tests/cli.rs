//! The command-line tool: its 7Z settings, and what it says about skipped entries.
#![cfg(unix)]

use std::fs;
use std::os::unix::fs::symlink;
use std::path::Path;
use std::process::{Command, Output};
use tempfile::TempDir;

fn run(dir: &Path, args: &[&str]) -> Output {
    Command::new(env!("CARGO_BIN_EXE_rustyrar")).args(args).current_dir(dir).output().unwrap()
}

/// The error output of a command that has to succeed.
fn stderr(dir: &Path, args: &[&str]) -> String {
    let out = run(dir, args);
    assert!(out.status.success(), "{args:?}: {out:?}");
    String::from_utf8(out.stderr).unwrap()
}

#[test]
fn skipped_entries_are_printed() {
    let tmp = TempDir::new().unwrap();
    let dir = tmp.path();
    fs::create_dir(dir.join("src")).unwrap();
    fs::write(dir.join("src/a"), "a").unwrap();
    symlink("../../secret", dir.join("src/outside")).unwrap();
    let made = Command::new("mkfifo").arg(dir.join("src/pipe")).status().unwrap();
    assert!(made.success());

    let printed = stderr(dir, &["create", "t.7z", "src"]);
    assert!(printed.contains("\nnote: src/pipe: not a regular file\n"), "{printed}");
    let printed = stderr(dir, &["extract", "t.7z", "-o", "out"]);
    assert!(printed.contains("\nnote: src/outside: "), "{printed}");
}

#[test]
fn settings_for_7z_are_used() {
    let tmp = TempDir::new().unwrap();
    let dir = tmp.path();
    fs::write(dir.join("name.txt"), "text ".repeat(1000)).unwrap();
    let settings = ["--dictionary", "1M", "--word", "64", "--solid-block", "0"];
    let create = ["create", "t.7z", "name.txt", "--level", "ultra", "-p", "pw"];
    stderr(dir, &[&create[..], &settings, &["--no-encrypt-names"]].concat());
    let listed = String::from_utf8(run(dir, &["list", "t.7z"]).stdout).unwrap();
    assert!(listed.contains("name.txt"), "{listed}");
    stderr(dir, &create);
    assert!(!run(dir, &["list", "t.7z"]).status.success());

    for (args, name) in [
        (["create", "u.7z", "name.txt", "--dictionary", "1"], "dictionary size"),
        (["create", "u.7z", "name.txt", "--dictionary", "8G"], "dictionary size"),
        (["create", "u.7z", "name.txt", "--word", "500"], "word size"),
        (["create", "u.zip", "name.txt", "--word", "64"], "only for 7z"),
    ] {
        let out = run(dir, &args);
        let printed = String::from_utf8(out.stderr).unwrap();
        assert!(!out.status.success() && printed.contains(name), "{args:?}: {printed}");
    }
}

#[test]
fn settings_that_store_ignores_are_reported() {
    let tmp = TempDir::new().unwrap();
    let dir = tmp.path();
    fs::write(dir.join("a"), "a").unwrap();
    let create = ["create", "t.7z", "a", "--level", "store"];
    let printed = stderr(dir, &[&create[..], &["--word", "64"]].concat());
    assert!(printed.contains("note: --word has no effect with --level store\n"), "{printed}");
    let both = ["--dictionary", "1M", "--word", "64"];
    let printed = stderr(dir, &[&create[..], &both].concat());
    assert!(printed.contains("note: --dictionary and --word have no effect with"), "{printed}");
    let printed = stderr(dir, &[&create[..], &["--solid-block", "1M"]].concat());
    assert!(!printed.contains("note: "), "{printed}");
}

#[test]
fn the_help_names_every_format_to_extract() {
    let tmp = TempDir::new().unwrap();
    let out = run(tmp.path(), &["extract", "--help"]);
    let help = String::from_utf8(out.stdout).unwrap();
    for format in [
        ".zip", ".rar", ".7z", ".tar", ".tar.gz", ".tar.zst", ".gz", ".zst", ".bz2", ".xz",
        ".tar.bz2", ".tar.xz", ".iso", ".cab", ".lha", ".lzh",
    ] {
        let is_named = [",", ")"].iter().any(|end| help.contains(&format!(" {format}{end}")));
        assert!(is_named || help.contains(&format!("({format},")), "{format}: {help}");
    }
}

/// A TAR with empty files.
fn tar_of(names: &[&str]) -> Vec<u8> {
    let mut tar = Vec::new();
    for name in names {
        let mut header = [0; 512];
        header[..name.len()].copy_from_slice(name.as_bytes());
        header[100..107].copy_from_slice(b"0000644");
        header[124..135].copy_from_slice(b"00000000000");
        header[136..147].copy_from_slice(b"00000000000");
        header[148..156].fill(b' ');
        header[156] = b'0';
        header[257..265].copy_from_slice(b"ustar\x0000");
        let sum: u32 = header.iter().map(|b| u32::from(*b)).sum();
        header[148..155].copy_from_slice(format!("{sum:06o}\0").as_bytes());
        tar.extend(header);
    }
    tar.resize(tar.len() + 1024, 0);
    tar
}

#[test]
fn a_list_tells_how_many_entries_are_left_out() {
    let tmp = TempDir::new().unwrap();
    let dir = tmp.path();
    for (names, note) in [
        (&["ok"][..], ""),
        (&["ok", "../a"], "note: 1 entry with an unsafe path is not listed\n"),
        (&["ok", "../a", "/b"], "note: 2 entries with unsafe paths are not listed\n"),
    ] {
        fs::write(dir.join("t.tar"), tar_of(names)).unwrap();
        for args in [&["list", "t.tar"][..], &["list", "t.tar", "--json"]] {
            let out = run(dir, args);
            assert!(out.status.success(), "{out:?}");
            assert_eq!(String::from_utf8(out.stderr).unwrap(), note);
            let printed = String::from_utf8(out.stdout).unwrap();
            assert!(printed.contains("ok") && !printed.contains("note: "), "{printed}");
        }
    }
}
