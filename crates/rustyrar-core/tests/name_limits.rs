//! Archives that are small, but whose names would fill the memory once they are unpacked.

use rustyrar_core::{
    ArchiveListing, CancelToken, ExtractOptions, ExtractTarget, ProgressTracker, RustyRarError,
    extract_archive_with, extract_entry_to, list_archive, preview_entry, test_archive,
};
use std::fs;
use std::io::Write;
use std::path::{Path, PathBuf};
use tar::EntryType;
use tempfile::TempDir;

/// The longest path or link target.
const LONGEST: usize = 64 << 10;

fn entry(name: &[u8], kind: EntryType, data: &[u8]) -> Vec<u8> {
    let mut out = header(name, kind, data.len() as u64);
    out.extend(data);
    out.resize(out.len().next_multiple_of(512), 0);
    out
}

fn header(name: &[u8], kind: EntryType, size: u64) -> Vec<u8> {
    let mut header = tar::Header::new_ustar();
    header.as_old_mut().name[..name.len()].copy_from_slice(name);
    header.set_entry_type(kind);
    header.set_size(size);
    header.set_mode(0o644);
    header.set_mtime(1_000_000_000);
    header.set_cksum();
    header.as_bytes().to_vec()
}

/// How a TAR tells what does not fit in a header.
#[derive(Debug, Clone, Copy)]
enum Form {
    Gnu,
    Pax,
}

/// An entry with this path, or a link to this target.
fn long(form: Form, text: &[u8], is_link: bool) -> Vec<u8> {
    let (kind, key) = if is_link {
        (EntryType::GNULongLink, "linkpath")
    } else {
        (EntryType::GNULongName, "path")
    };
    let mut out = match form {
        Form::Gnu => entry(b"././@LongLink", kind, &[text, &[0]].concat()),
        Form::Pax => {
            let rest = key.len() + text.len() + 3;
            let len = (rest + 1..)
                .find(|len| len.to_string().len() + rest == *len)
                .unwrap();
            let record = [format!("{len} {key}=").as_bytes(), text, b"\n"].concat();
            entry(b"PaxHeader/x", EntryType::XHeader, &record)
        }
    };
    if is_link {
        let mut link = tar::Header::new_ustar();
        link.set_path("link").unwrap();
        link.set_entry_type(EntryType::Symlink);
        link.set_link_name("cut").unwrap();
        link.set_mode(0o777);
        link.set_size(0);
        link.set_cksum();
        out.extend(link.as_bytes());
    } else {
        out.extend(entry(b"cut", EntryType::Regular, b"data"));
    }
    out
}

/// Gives each part of a file to what it gets.
type Parts<'a> = &'a dyn Fn(&mut dyn FnMut(&[u8]));

/// All forms of a TAR with these parts, one after the other so that they need no memory.
fn each_tar(parts: Parts<'_>, work: &dyn Fn(&TempDir, &Path)) {
    let suffixes: &[&str] = if cfg!(target_os = "macos") {
        &["tar", "tar.gz", "tar.zst", "tar.bz2", "tar.xz"]
    } else {
        &["tar", "tar.gz", "tar.zst"]
    };
    for suffix in suffixes {
        let tmp = TempDir::new().unwrap();
        let path = tmp.path().join(format!("t.{suffix}"));
        let file = fs::File::create(&path).unwrap();
        let write = |out: &mut dyn Write| {
            parts(&mut |part| out.write_all(part).unwrap());
            out.write_all(&[0; 1024]).unwrap();
        };
        match *suffix {
            "tar" => write(&mut std::io::BufWriter::new(file)),
            "tar.gz" => {
                let mut gz = flate2::write::GzEncoder::new(file, flate2::Compression::fast());
                write(&mut gz);
                gz.finish().unwrap();
            }
            "tar.zst" => {
                let mut zst = zstd::Encoder::new(file, 1).unwrap();
                write(&mut zst);
                zst.finish().unwrap();
            }
            _ => {
                // The tools of macOS take the TAR as one stream.
                let option = if *suffix == "tar.bz2" { "-cjf" } else { "-cJf" };
                fs::create_dir(tmp.path().join("plain")).unwrap();
                write(&mut fs::File::create(tmp.path().join("plain/data")).unwrap());
                let mut tar = std::process::Command::new("/usr/bin/tar");
                tar.args(["--format", "raw", option]).arg(&path).arg("-C");
                assert!(
                    tar.arg(tmp.path().join("plain"))
                        .arg("data")
                        .status()
                        .unwrap()
                        .success()
                );
                fs::remove_file(tmp.path().join("plain/data")).unwrap();
            }
        }
        work(&tmp, &path);
    }
}

fn list(archive: &Path) -> Result<ArchiveListing, RustyRarError> {
    list_archive(archive, None)
}

/// What each way to read an archive says.
fn results(tmp: &TempDir, archive: &Path) -> [(&'static str, Result<(), RustyRarError>); 5] {
    let (tracker, cancel) = (ProgressTracker::noop("work"), CancelToken::new());
    let dest = tmp.path().join("dest");
    let options = ExtractOptions {
        archive_path: archive.to_owned(),
        target: ExtractTarget::Custom(dest.clone()),
        password: None,
        selected_entries: vec!["last".to_owned()],
        overwrite: true,
        name_encoding: Default::default(),
    };
    [
        ("list", list(archive).map(|_| ())),
        (
            "test",
            test_archive(archive, None, &tracker, &cancel).map(|_| ()),
        ),
        (
            "extract",
            extract_archive_with(&options, 0, &tracker, &cancel, None).map(|_| ()),
        ),
        (
            "extract one",
            extract_entry_to(archive, "last", None, &dest, &tracker, &cancel).map(|_| ()),
        ),
        ("preview", preview_entry(archive, "last", None).map(|_| ())),
    ]
}

fn assert_refused(case: &str, tmp: &TempDir, archive: &Path, text: &str) {
    for (way, result) in results(tmp, archive) {
        let case = format!("{case}: {}: {way}", archive.display());
        let error = result.err().unwrap_or_else(|| panic!("{case}: works"));
        assert!(
            matches!(error, RustyRarError::UnsupportedFormat(_)),
            "{case}: {error:?}"
        );
        assert!(error.to_string().contains(text), "{case}: {error}");
    }
    assert!(!tmp.path().join("dest").exists(), "{case}");
}

/// The `last` entry can be extracted alone. So this shows that the others are looked at too.
fn last(write: &mut dyn FnMut(&[u8])) {
    write(&entry(b"last", EntryType::Regular, b"last"));
}

#[test]
fn one_name_in_a_tar_has_a_limit() {
    for form in [Form::Gnu, Form::Pax] {
        for is_link in [false, true] {
            // Folders with short names, so that only the whole path is long.
            let text = |len: usize| "abcdefg/".repeat(len / 8 + 1).into_bytes()[..len].to_vec();
            let case = format!("{form:?}, link: {is_link}");
            let fits = |write: &mut dyn FnMut(&[u8])| {
                write(&long(form, &text(LONGEST - 1), is_link));
                last(write);
            };
            each_tar(&fits, &|_, archive| {
                let listing = list(archive).unwrap_or_else(|e| panic!("{case}: {e}"));
                assert_eq!(listing.entries.len(), 2, "{case}");
                let first = &listing.entries[0];
                let name = if is_link {
                    first.link_target.as_ref().unwrap()
                } else {
                    &first.path
                };
                assert_eq!(name.len(), LONGEST - 1, "{case}");
            });
            let too_long = |write: &mut dyn FnMut(&[u8])| {
                write(&long(form, &text(LONGEST + 1), is_link));
                last(write);
            };
            each_tar(&too_long, &|tmp, archive| {
                assert_refused(&case, tmp, archive, "more than 64 KB")
            });
        }
    }
}

fn assert_not_listed(archive: &Path, text: &str) {
    let error = list(archive)
        .err()
        .unwrap_or_else(|| panic!("{}: works", archive.display()));
    assert!(
        matches!(error, RustyRarError::UnsupportedFormat(_)),
        "{}: {error:?}",
        archive.display()
    );
    assert!(
        error.to_string().contains(text),
        "{}: {error}",
        archive.display()
    );
}

/// A listing keeps all names in memory. The other ways to read a TAR keep none, so they work.
#[test]
fn all_names_in_a_listing_of_a_tar_have_a_limit() {
    const TEXT: &str = "128 MB of names";
    let many = |is_link: bool| {
        move |write: &mut dyn FnMut(&[u8])| {
            let part = long(Form::Gnu, &[b'n'; 60_000], is_link);
            (0..2300).for_each(|_| write(&part));
            last(write);
        }
    };
    // Every way to read an archive goes through the same place, so all of them are tried only once
    // for each library.
    each_tar(&many(false), &|tmp, archive| {
        assert_not_listed(archive, TEXT);
        if archive
            .extension()
            .is_some_and(|suffix| suffix == "zst" || suffix == "xz")
        {
            for (way, result) in results(tmp, archive).into_iter().skip(1) {
                result.unwrap_or_else(|e| panic!("{}: {way}: {e}", archive.display()));
            }
            assert_eq!(fs::read(tmp.path().join("dest/last")).unwrap(), b"last");
        }
    });
    each_tar(&many(true), &|_, archive| assert_not_listed(archive, TEXT));
}

/// The size in the header is enough. If the content were read, the file would end too early.
#[test]
fn a_long_header_is_refused_before_it_is_read() {
    let kinds = [
        EntryType::GNULongName,
        EntryType::GNULongLink,
        EntryType::XHeader,
        EntryType::XGlobalHeader,
    ];
    for kind in kinds {
        let tmp = TempDir::new().unwrap();
        let archive = tmp.path().join("t.tar");
        let data = [
            entry(b"first", EntryType::Regular, b"data"),
            header(b"x", kind, 1 << 40),
        ]
        .concat();
        fs::write(&archive, [&data[..], &[b'n'; 2000]].concat()).unwrap();
        let is_pax = matches!(kind, EntryType::XHeader | EntryType::XGlobalHeader);
        let text = if is_pax {
            "header of 1048576 MB"
        } else {
            "more than 64 KB"
        };
        assert_refused(&format!("{kind:?}"), &tmp, &archive, text);
    }
}

/// Entries before and after those with long names, holes, and data that is not read.
#[test]
fn the_place_of_the_next_header_is_always_found() {
    let mut sparse = tar::Header::new_gnu();
    sparse.set_path("sparse").unwrap();
    sparse.set_entry_type(EntryType::GNUSparse);
    sparse.set_mode(0o644);
    // 30 parts of 512 bytes, each after a hole. Four are in the header, the others in two more.
    let field = |number: u64| format!("{number:011o}\0").into_bytes();
    let parts: Vec<u8> = (0..30u64)
        .flat_map(|i| [field(1024 * i + 512), field(512)].concat())
        .collect();
    sparse.set_size(30 * 512);
    let bytes = sparse.as_mut_bytes();
    bytes[386..386 + 96].copy_from_slice(&parts[..96]);
    bytes[482] = 1;
    bytes[483..495].copy_from_slice(&field(30 * 1024));
    sparse.set_cksum();
    let more = |parts: &[u8], is_last: bool| {
        let mut block = parts.to_vec();
        block.resize(504, 0);
        block.push(u8::from(!is_last));
        block.resize(512, 0);
        block
    };
    let sparse = [
        sparse.as_bytes().to_vec(),
        more(&parts[96..96 + 504], false),
        more(&parts[96 + 504..], true),
        // Data that looks like a header that is too long.
        header(b"x", EntryType::GNULongName, 1 << 40).repeat(30),
    ]
    .concat();
    let trap = header(b"x", EntryType::GNULongName, 1 << 40).repeat(3);
    let sized = {
        // The size is in the PAX header, and the one in the entry is wrong.
        let record = format!("13 size={}\n", trap.len());
        assert_eq!(record.len(), 13);
        let mut out = entry(b"PaxHeader/x", EntryType::XHeader, record.as_bytes());
        out.extend(header(b"sized", EntryType::Regular, 0));
        out.extend(&trap);
        out
    };
    let parts = |write: &mut dyn FnMut(&[u8])| {
        write(&entry(
            b"pax_global_header",
            EntryType::XGlobalHeader,
            b"12 comment=\n",
        ));
        write(&entry(b"file", EntryType::Regular, &trap[..1000]));
        write(&sparse);
        write(&sized);
        write(&long(Form::Gnu, b"long", false));
        write(&long(Form::Pax, b"target", true));
        last(write);
    };
    each_tar(&parts, &|tmp, archive| {
        let listing = list(archive).unwrap();
        let entries: Vec<_> = listing
            .entries
            .iter()
            .map(|e| (e.path.as_str(), e.size))
            .collect();
        let sizes = [
            ("file", 1000),
            ("sparse", 30 * 1024),
            ("sized", 1536),
            ("long", 4),
            ("link", 0),
            ("last", 4),
        ];
        assert_eq!(entries, sizes, "{}", archive.display());
        for (way, result) in results(tmp, archive) {
            result.unwrap_or_else(|e| panic!("{}: {way}: {e}", archive.display()));
        }
    });
}

/// The list of files of a 7Z is compressed as a whole. The limit for all names is tested in `formats`,
/// as an archive with so many takes minutes to make.
#[test]
fn one_name_in_a_7z_has_a_limit() {
    let sevenz = |len: usize| -> (TempDir, PathBuf) {
        let tmp = TempDir::new().unwrap();
        let archive = tmp.path().join("t.7z");
        let mut writer = sevenz_rust2::ArchiveWriter::create(&archive).unwrap();
        let folder = sevenz_rust2::ArchiveEntry::new_directory(&"n".repeat(len));
        writer.push_archive_entry(folder, None::<&[u8]>).unwrap();
        let last = sevenz_rust2::ArchiveEntry::new_file("last");
        writer.push_archive_entry(last, Some(&b"last"[..])).unwrap();
        writer.finish().unwrap();
        (tmp, archive)
    };
    let (_tmp, archive) = sevenz(LONGEST);
    assert_eq!(list(&archive).unwrap().entries.len(), 2);
    let (tmp, archive) = sevenz(LONGEST + 1);
    assert_refused("7z", &tmp, &archive, "more than 64 KB");
}

/// A record of a PAX header.
fn pax_record(key: &str, value: &[u8]) -> Vec<u8> {
    let rest = key.len() + value.len() + 3;
    let len = (rest + 1..)
        .find(|len| len.to_string().len() + rest == *len)
        .unwrap();
    [format!("{len} {key}=").as_bytes(), value, b"\n"].concat()
}

/// A header of 3 MB, for the next entry or for the whole archive: a file with nothing but a hole,
/// which has very many parts.
fn long_header(kind: EntryType) -> Vec<u8> {
    let parts = 3 << 18;
    let map = "0,0,".repeat(parts);
    let records = [
        pax_record("GNU.sparse.size", b"0"),
        pax_record("GNU.sparse.numblocks", parts.to_string().as_bytes()),
        pax_record("GNU.sparse.map", &map.as_bytes()[..map.len() - 1]),
    ];
    entry(b"PaxHeader/x", kind, &records.concat())
}

/// `tar` of macOS stores a resource fork twice in the header of its file, once as text. Nothing
/// here reads it, so it does not count, and it is not kept.
#[test]
fn long_attributes_in_headers_have_no_limit_together() {
    let fork: Vec<u8> = (0..1_000_000u32).map(|i| (i % 251) as u8).collect();
    let text = "QUJD".repeat(fork.len() / 3);
    let tmp = TempDir::new().unwrap();
    let archive = tmp.path().join("t.tar.zst");
    let mut packer = zstd::Encoder::new(fs::File::create(&archive).unwrap(), 1).unwrap();
    for i in 0..80 {
        let records = [
            pax_record("mtime", b"1700000000.5"),
            pax_record("LIBARCHIVE.xattr.com.apple.ResourceFork", text.as_bytes()),
            pax_record(
                "path",
                format!("fonts/a long name for the font {i}").as_bytes(),
            ),
            pax_record("SCHILY.xattr.com.apple.ResourceFork", &fork),
        ];
        packer
            .write_all(&entry(
                b"PaxHeader/font",
                EntryType::XHeader,
                &records.concat(),
            ))
            .unwrap();
        packer
            .write_all(&entry(b"font", EntryType::Regular, b"data"))
            .unwrap();
    }
    packer
        .write_all(&entry(b"last", EntryType::Regular, b"last"))
        .unwrap();
    packer.write_all(&[0; 1024]).unwrap();
    packer.finish().unwrap();
    let listing = list(&archive).unwrap();
    assert_eq!(listing.entries.len(), 81);
    assert_eq!(
        listing.entries[79].path,
        "fonts/a long name for the font 79"
    );
    for (way, result) in results(&tmp, &archive) {
        result.unwrap_or_else(|e| panic!("{way}: {e}"));
    }
    assert_eq!(fs::read(tmp.path().join("dest/last")).unwrap(), b"last");
}

/// One header alone still has a limit: 128 MB as it is stored, and 32 MB of what is read from it.
#[test]
fn one_header_of_a_tar_has_a_limit() {
    for (key, len, text) in [
        ("a", 129usize << 20, "header of 129 MB"),
        ("GNU.sparse.map", 33 << 20, "header of 33 MB"),
    ] {
        let tmp = TempDir::new().unwrap();
        let archive = tmp.path().join("t.tar.zst");
        let mut packer = zstd::Encoder::new(fs::File::create(&archive).unwrap(), 1).unwrap();
        packer
            .write_all(&entry(
                b"PaxHeader/x",
                EntryType::XHeader,
                &pax_record(key, &vec![b'0'; len]),
            ))
            .unwrap();
        packer
            .write_all(&entry(b"file", EntryType::Regular, b"data"))
            .unwrap();
        last(&mut |part| packer.write_all(part).unwrap());
        packer.write_all(&[0; 1024]).unwrap();
        packer.finish().unwrap();
        assert_refused(key, &tmp, &archive, text);
    }
}

/// What is read into memory piece by piece stays there after it is freed, on macOS. So all long
/// headers of a run have a limit, whatever is done with the archive.
#[test]
fn all_long_headers_of_a_tar_have_a_limit() {
    let build = |count: usize, kind: EntryType| -> (TempDir, PathBuf) {
        let header = long_header(kind);
        let tmp = TempDir::new().unwrap();
        let archive = tmp.path().join("t.tar.zst");
        let mut packer = zstd::Encoder::new(fs::File::create(&archive).unwrap(), 1).unwrap();
        for i in 0..count {
            packer.write_all(&header).unwrap();
            packer
                .write_all(&entry(
                    format!("file {i}").as_bytes(),
                    EntryType::Regular,
                    b"",
                ))
                .unwrap();
        }
        packer
            .write_all(&entry(b"last", EntryType::Regular, b"last"))
            .unwrap();
        packer.write_all(&[0; 1024]).unwrap();
        packer.finish().unwrap();
        (tmp, archive)
    };
    // Those for the whole archive are not read into memory.
    for (count, kind) in [(40, EntryType::XHeader), (45, EntryType::XGlobalHeader)] {
        let (tmp, archive) = build(count, kind);
        for (way, result) in results(&tmp, &archive) {
            result.unwrap_or_else(|e| panic!("{kind:?}: {way}: {e}"));
        }
    }
    let (tmp, archive) = build(45, EntryType::XHeader);
    assert_refused("long headers", &tmp, &archive, "more than 128 MB");
}

/// Tapes and some programs fill up the end.
#[test]
fn a_tar_can_have_much_after_its_end() {
    let tmp = TempDir::new().unwrap();
    let archive = tmp.path().join("t.tar");
    fs::write(&archive, entry(b"file", EntryType::Regular, b"data")).unwrap();
    fs::File::options()
        .write(true)
        .open(&archive)
        .unwrap()
        .set_len(40 << 20)
        .unwrap();
    assert_eq!(list(&archive).unwrap().entries.len(), 1);
    let summary = test_archive(
        &archive,
        None,
        &ProgressTracker::noop("test"),
        &CancelToken::new(),
    );
    assert_eq!(summary.unwrap().files_tested, 1);
}

/// The old form of a sparse file has a list of any length after its header.
#[test]
fn the_list_of_a_sparse_file_has_a_limit() {
    let mut sparse = tar::Header::new_gnu();
    sparse.set_path("sparse").unwrap();
    sparse.set_entry_type(EntryType::GNUSparse);
    sparse.set_size(0);
    // These say that the list goes on in the next block.
    sparse.as_mut_bytes()[482] = 1;
    sparse.set_cksum();
    let mut block = [0; 512];
    block[504] = 1;
    let data = [sparse.as_bytes().to_vec(), block.repeat(33 << 11)].concat();
    let tmp = TempDir::new().unwrap();
    let archive = tmp.path().join("t.tar");
    fs::write(&archive, data).unwrap();
    assert_refused(
        "sparse",
        &tmp,
        &archive,
        "sparse file of more than 1048576 parts",
    );
}
