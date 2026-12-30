//! What is packed comes back: folders, files and links, also after more is added to the archive.
#![cfg(unix)]

use rustyrar_core::{
    ArchiveFormat, CancelToken, CompressionLevel, CreateOptions, ExtractOptions, ExtractTarget,
    OperationSummary, ProgressTracker, RustyRarError, add_entries_to_archive, create_archive,
    extract_archive,
};
use std::collections::BTreeMap;
use std::fs;
use std::os::unix::fs::symlink;
use std::path::{Path, PathBuf};
use tempfile::TempDir;

const FORMATS: [ArchiveFormat; 4] = [
    ArchiveFormat::Zip,
    ArchiveFormat::SevenZ,
    ArchiveFormat::Tar,
    ArchiveFormat::TarGz,
];

struct Fixture {
    tmp: TempDir,
}

impl Fixture {
    /// The folder `src` with files, a folder and a link to a file.
    fn new() -> Self {
        let fx = Self {
            tmp: TempDir::new().unwrap(),
        };
        fx.write("src/a.txt", "first");
        fx.write("src/sub/b.txt", "second");
        symlink("a.txt", fx.path("src/to-file")).unwrap();
        fx
    }

    fn path(&self, name: &str) -> PathBuf {
        self.tmp.path().join(name)
    }

    fn write(&self, name: &str, text: &str) {
        let path = self.path(name);
        fs::create_dir_all(path.parent().unwrap()).unwrap();
        fs::write(path, text).unwrap();
    }

    fn pack(&self, format: ArchiveFormat, input: &str) -> Result<PathBuf, RustyRarError> {
        let output = self.path(&format!("t.{}", format.extension()));
        let opts = CreateOptions {
            inputs: vec![self.path(input)],
            output_path: output.clone(),
            format,
            level: CompressionLevel::Fast,
            ..Default::default()
        };
        let summary = create_archive(&opts, &ProgressTracker::noop("t"), &CancelToken::new())?;
        assert!(summary.skipped.is_empty(), "{:?}", summary.skipped);
        Ok(output)
    }

    fn add(&self, archive: &Path, input: &str) -> Result<OperationSummary, RustyRarError> {
        add_entries_to_archive(
            archive,
            &[self.path(input)],
            CompressionLevel::Fast,
            &ProgressTracker::noop("t"),
            &CancelToken::new(),
        )
    }

    /// Extract into the folder `name` and return what is there.
    fn extract(&self, archive: &Path, name: &str) -> BTreeMap<String, String> {
        let opts = ExtractOptions {
            archive_path: archive.to_path_buf(),
            target: ExtractTarget::Custom(self.path(name)),
            password: None,
            selected_entries: Vec::new(),
            overwrite: false,
            name_encoding: Default::default(),
        };
        let tracker = ProgressTracker::noop("t");
        let summary = extract_archive(&opts, 2, &tracker, &CancelToken::new()).unwrap();
        assert!(summary.skipped.is_empty(), "{:?}", summary.skipped);
        tree(&self.path(name))
    }
}

/// Everything in `dir`, with the content of the files and the targets of the links.
fn tree(dir: &Path) -> BTreeMap<String, String> {
    let entries = walkdir::WalkDir::new(dir).min_depth(1);
    let found = entries.into_iter().map(|entry| {
        let entry = entry.unwrap();
        let path = entry.path();
        let what = if entry.path_is_symlink() {
            format!("-> {}", fs::read_link(path).unwrap().display())
        } else if entry.file_type().is_dir() {
            "folder".to_owned()
        } else {
            fs::read_to_string(path).unwrap()
        };
        (path.strip_prefix(dir).unwrap().display().to_string(), what)
    });
    found.collect()
}

fn expected(entries: &[(&str, &str)]) -> BTreeMap<String, String> {
    let owned = entries.iter().map(|(name, what)| (name.to_string(), what.to_string()));
    owned.collect()
}

/// Add links to a folder and to nothing.
fn with_all_links() -> Fixture {
    let fx = Fixture::new();
    symlink("sub", fx.path("src/to-folder")).unwrap();
    symlink("gone", fx.path("src/to-nothing")).unwrap();
    fx
}

const PACKED: [(&str, &str); 7] = [
    ("src", "folder"),
    ("src/a.txt", "first"),
    ("src/sub", "folder"),
    ("src/sub/b.txt", "second"),
    ("src/to-file", "-> a.txt"),
    ("src/to-folder", "-> sub"),
    ("src/to-nothing", "-> gone"),
];

#[test]
fn a_folder_comes_back_with_its_links() {
    for format in FORMATS {
        let fx = with_all_links();
        let archive = fx.pack(format, "src").unwrap();
        assert_eq!(fx.extract(&archive, "out"), expected(&PACKED), "{format:?}");
        // A link itself is the input.
        for (name, target) in [("to-folder", "-> sub"), ("to-nothing", "-> gone")] {
            let archive = fx.pack(format, &format!("src/{name}")).unwrap();
            let found = fx.extract(&archive, name);
            assert_eq!(found, expected(&[(name, target)]), "{format:?}");
        }
    }
}

#[test]
fn adding_keeps_what_is_there() {
    for format in [ArchiveFormat::Zip, ArchiveFormat::SevenZ] {
        let fx = with_all_links();
        let archive = fx.pack(format, "src").unwrap();
        fx.write("more/c.txt", "third");
        symlink("c.txt", fx.path("more/to-c")).unwrap();
        symlink("../src", fx.path("more/to-src")).unwrap();
        fx.add(&archive, "more").unwrap();
        // A folder that is there gets the new file.
        fx.write("other/src/d.txt", "fourth");
        fx.add(&archive, "other/src").unwrap();
        let mut all = expected(&PACKED);
        all.extend(expected(&[
            ("more", "folder"),
            ("more/c.txt", "third"),
            ("more/to-c", "-> c.txt"),
            ("more/to-src", "-> ../src"),
            ("src/d.txt", "fourth"),
        ]));
        assert_eq!(fx.extract(&archive, "out"), all, "{format:?}");
    }
}

#[test]
fn adding_a_file_that_is_there_changes_nothing() {
    for format in [ArchiveFormat::Zip, ArchiveFormat::SevenZ] {
        let fx = Fixture::new();
        let archive = fx.pack(format, "src").unwrap();
        let before = fs::read(&archive).unwrap();
        fx.write("other/src/a.txt", "another");
        let message = fx.add(&archive, "other/src").unwrap_err().to_string();
        assert!(message.contains("'src/a.txt'"), "{format:?}: {message}");
        assert!(!message.contains("rustyrar-add"), "{format:?}: {message}");
        assert_eq!(fs::read(&archive).unwrap(), before, "{format:?}");
    }
}
