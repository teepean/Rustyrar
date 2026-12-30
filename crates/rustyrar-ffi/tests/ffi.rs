//! The C functions, called as the app does.
#![cfg(unix)]

use rustyrar_ffi::{
    rr_call, rr_call_checked, rr_job, rr_job_cancel, rr_job_free, rr_job_new, rr_job_set_paused,
    rr_string_free,
};
use serde_json::{Value, json};
use std::ffi::{CStr, CString, c_char, c_void};
use std::fs;
use std::os::unix::fs::PermissionsExt;
use std::path::{Path, PathBuf};
use std::ptr;
use std::sync::Mutex;
use std::thread;
use std::time::{Duration, Instant};
use tempfile::TempDir;

// ---- Calling ----

struct Job(*mut rr_job);

// The functions for a job may be called from any thread.
unsafe impl Send for Job {}
unsafe impl Sync for Job {}

impl Job {
    fn new() -> Self {
        Self(rr_job_new())
    }

    fn cancel(&self) {
        unsafe { rr_job_cancel(self.0) }
    }

    fn set_paused(&self, paused: bool) {
        unsafe { rr_job_set_paused(self.0, paused) }
    }
}

impl Drop for Job {
    fn drop(&mut self) {
        unsafe { rr_job_free(self.0) }
    }
}

type Callback<'a, T, R> = Box<dyn Fn(&T) -> R + Sync + 'a>;

/// What the callbacks do. A pointer to this is their context.
#[derive(Default)]
struct Watcher<'a> {
    events: Mutex<Vec<Value>>,
    questions: Mutex<Vec<PathBuf>>,
    on_event: Option<Callback<'a, Value, ()>>,
    on_question: Option<Callback<'a, Path, i32>>,
    /// With this, the call is `rr_call_checked`.
    on_replace: Option<Callback<'a, Path, bool>>,
}

unsafe extern "C" fn progress(ctx: *mut c_void, event: *const c_char) {
    let watcher = unsafe { &*ctx.cast::<Watcher<'_>>() };
    let event = serde_json::from_str(unsafe { CStr::from_ptr(event) }.to_str().unwrap()).unwrap();
    if let Some(act) = &watcher.on_event {
        act(&event);
    }
    watcher.events.lock().unwrap().push(event);
}

unsafe extern "C" fn conflict(ctx: *mut c_void, path: *const c_char) -> i32 {
    let watcher = unsafe { &*ctx.cast::<Watcher<'_>>() };
    let path = PathBuf::from(unsafe { CStr::from_ptr(path) }.to_str().unwrap());
    watcher.questions.lock().unwrap().push(path.clone());
    watcher.on_question.as_ref().unwrap()(&path)
}

unsafe extern "C" fn may_replace(ctx: *mut c_void, path: *const c_char) -> bool {
    let watcher = unsafe { &*ctx.cast::<Watcher<'_>>() };
    let path = PathBuf::from(unsafe { CStr::from_ptr(path) }.to_str().unwrap());
    watcher.on_replace.as_ref().unwrap()(&path)
}

fn call_text(op: &str, request: &str, job: Option<&Job>, watcher: Option<&Watcher<'_>>) -> Value {
    let (op, request) = (CString::new(op).unwrap(), CString::new(request).unwrap());
    let job = job.map_or(ptr::null_mut(), |job| job.0);
    let ctx = watcher.map_or(ptr::null_mut(), |w| {
        ptr::from_ref(w).cast_mut().cast::<c_void>()
    });
    let asks = watcher.is_some_and(|w| w.on_question.is_some());
    let (op, request) = (op.as_ptr(), request.as_ptr());
    let on_progress = watcher.map(|_| progress as _);
    let on_conflict = asks.then_some(conflict as _);
    unsafe {
        take(if watcher.is_some_and(|w| w.on_replace.is_some()) {
            rr_call_checked(
                op,
                request,
                job,
                on_progress,
                on_conflict,
                Some(may_replace),
                ctx,
            )
        } else {
            rr_call(op, request, job, on_progress, on_conflict, ctx)
        })
    }
}

unsafe fn take(reply: *mut c_char) -> Value {
    assert!(!reply.is_null());
    let value = serde_json::from_slice(unsafe { CStr::from_ptr(reply) }.to_bytes()).unwrap();
    unsafe { rr_string_free(reply) };
    value
}

fn call(op: &str, request: Value) -> Value {
    call_text(op, &request.to_string(), None, None)
}

#[track_caller]
fn ok(reply: Value) -> Value {
    assert!(reply.get("ok").is_some(), "{reply}");
    reply["ok"].clone()
}

#[track_caller]
fn assert_code(reply: &Value, code: &str) {
    assert_eq!(reply["error"]["code"], code, "{reply}");
    assert!(!reply["error"]["message"].as_str().unwrap().is_empty());
}

// ---- Files ----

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

    /// An archive of the inputs. Its names can be read without the password.
    fn pack(
        &self,
        name: &str,
        format: &str,
        inputs: &[PathBuf],
        password: Option<&str>,
    ) -> PathBuf {
        let mut request = create(inputs, &self.path(name), format);
        request["password"] = json!(password);
        let mut advanced = ok(call(
            "sevenz_defaults",
            json!({"level": "store", "totalBytes": 0}),
        ));
        advanced["encryptNames"] = json!(false);
        request["advanced"] = advanced;
        ok(call("create", request))["outputPath"]
            .as_str()
            .unwrap()
            .into()
    }

    /// The names in the folder `out`, also of temporary files.
    fn out(&self) -> Vec<String> {
        let Ok(entries) = fs::read_dir(self.path("out")) else {
            return Vec::new();
        };
        let mut names: Vec<_> = entries
            .map(|e| e.unwrap().file_name().into_string().unwrap())
            .collect();
        names.sort();
        names
    }

    fn extract(&self, archive: &Path) -> Value {
        json!({
            "archivePath": archive,
            "target": {"mode": "custom", "path": self.path("out")},
            "selectedEntries": [],
            "overwrite": false,
        })
    }
}

fn create(inputs: &[PathBuf], output: &Path, format: &str) -> Value {
    json!({
        "inputs": inputs, "outputPath": output, "format": format, "level": "store", "threads": 0,
    })
}

const LARGE: usize = 64 << 20;

/// A file with a hole takes no space.
fn large(fx: &Fixture) -> PathBuf {
    let path = fx.path("large");
    fs::File::create(&path)
        .unwrap()
        .set_len(LARGE as u64)
        .unwrap();
    path
}

fn number(value: &Value, field: &str) -> f64 {
    value[field].as_f64().unwrap()
}

// ---- Operations ----

#[test]
fn list_round_trip() {
    let fx = Fixture::new();
    let inputs = [
        fx.write("ä 1.txt", b"some data"),
        fx.write("d/b", b"b").with_file_name(""),
    ];
    let archive = fx.pack("t.zip", "zip", &inputs, None);
    // Fields that are not known are ignored.
    let listing = ok(call(
        "list",
        json!({"path": archive, "password": null, "new": [1]}),
    ));
    assert_eq!(listing["archivePath"], json!(archive));
    assert_eq!(
        (&listing["format"], &listing["entryCount"]),
        (&json!("zip"), &json!(2))
    );
    let names: Vec<_> = listing["entries"]
        .as_array()
        .unwrap()
        .iter()
        .map(|e| e["path"].as_str().unwrap())
        .collect();
    assert_eq!(names, ["ä 1.txt", "d", "d/b"]);
    assert_eq!(listing["entries"][0]["size"], 9);
    assert!(listing.get("zipBombRatio").is_none());
}

#[test]
fn every_operation_replies() {
    let fx = Fixture::new();
    let input = fx.write("a.txt", b"abc");
    let watcher = Watcher::default();
    let work = |op: &str, request: Value| {
        watcher.events.lock().unwrap().clear();
        let result = ok(call_text(op, &request.to_string(), None, Some(&watcher)));
        let events = watcher.events.lock().unwrap();
        (result, events.last().cloned())
    };
    let last = |event: Option<Value>| {
        let event = event.expect("there is always a last event");
        assert_eq!(
            (number(&event, "percent"), &event["filesDone"]),
            (100.0, &json!(1)),
            "{event}"
        );
        event["operation"].as_str().unwrap().to_owned()
    };

    let archive = fx.path("t.7z");
    let (summary, event) = work(
        "create",
        create(std::slice::from_ref(&input), &archive, "seven_z"),
    );
    assert_eq!(
        (&summary["outputPath"], &summary["filesProcessed"]),
        (&json!(archive), &json!(1))
    );
    assert_eq!(last(event), "create");

    let (summary, event) = work("test", json!({"path": archive}));
    assert_eq!(
        (&summary["ok"], &summary["bytesVerified"]),
        (&json!(true), &json!(3))
    );
    assert_eq!(summary["skipped"], json!([]));
    // This one has no totals.
    assert_eq!(event.unwrap()["filesDone"], 1);

    let (summary, event) = work("extract", fx.extract(&archive));
    assert_eq!(
        (&summary["outputPath"], &summary["skipped"]),
        (&json!(fx.path("out")), &json!([]))
    );
    assert_eq!(last(event), "extract");
    assert_eq!(fs::read(fx.path("out/a.txt")).unwrap(), b"abc");

    let request = json!({"path": archive, "entry": "a.txt", "dir": fx.path("out")});
    let (entry, event) = work("extract_entry", request);
    assert_eq!(
        entry,
        json!({"path": fx.path("out/a 2.txt"), "skipped": []})
    );
    assert_eq!(last(event), "extract_entry");

    let (sums, event) = work(
        "checksum",
        json!({"paths": [input], "kinds": ["crc32", "md5"]}),
    );
    let values = json!([
        ["crc32", "352441C2"],
        ["md5", "900150983cd24fb0d6963f7d28e17f72"]
    ]);
    assert_eq!(sums, json!([{"path": input, "size": 3, "values": values}]));
    assert_eq!(last(event), "checksum");

    let (defaults, event) = work(
        "sevenz_defaults",
        json!({"level": "ultra", "totalBytes": 1 << 20}),
    );
    assert_eq!(
        (&defaults["wordSize"], &defaults["dictionarySize"]),
        (&json!(273), &json!(1 << 20))
    );
    assert_eq!(event, None);

    let request = json!({"path": "/x/a.tar.gz", "target": {"mode": "to_folder"}});
    assert_eq!(work("destination", request).0, json!({"path": "/x/a"}));
    let request = json!({"path": "/x/a.zip", "target": {"mode": "here"}});
    assert_eq!(work("destination", request).0, json!({"path": "/x"}));
}

// ---- Errors ----

#[test]
fn wrong_password_code() {
    let fx = Fixture::new();
    let input = fx.write("a", b"some data");
    for format in ["zip", "seven_z"] {
        let archive = fx.pack(format, format, std::slice::from_ref(&input), Some("right"));
        for (password, code) in [
            (json!(null), "password_required"),
            (json!(""), "password_required"),
            (json!("wrong"), "invalid_password"),
        ] {
            let mut request = fx.extract(&archive);
            request["password"] = password.clone();
            assert_code(&call("extract", request), code);
            assert!(fx.out().is_empty());
            let request = json!({"path": archive, "password": password});
            assert_code(&call("test", request), code);
            let request =
                json!({"path": archive, "password": password, "entry": "a", "dir": fx.path("out")});
            assert_code(&call("extract_entry", request), code);
        }
        ok(call("test", json!({"path": archive, "password": "right"})));
        ok(call("list", json!({"path": archive, "password": ""})));
    }
}

#[test]
fn every_problem_has_its_code() {
    let fx = Fixture::new();
    let input = fx.write("a.txt", b"some data");
    let zip = fx.pack("t.zip", "zip", std::slice::from_ref(&input), None);
    fx.write("out/a.txt", b"mine");
    assert_code(&call("extract", fx.extract(&zip)), "already_exists");
    let mut request = fx.extract(&zip);
    request["target"]["path"] = json!(fx.path("closed"));
    fs::create_dir(fx.path("closed")).unwrap();
    fs::set_permissions(fx.path("closed"), fs::Permissions::from_mode(0o555)).unwrap();
    assert_code(&call("extract", request), "io");
    // The name of a file that cannot be read does not matter.
    let closed = fx.write("closed file", b"some data");
    fs::set_permissions(&closed, fs::Permissions::from_mode(0o000)).unwrap();
    for path in [fx.path("none.zip"), fx.path("none"), closed] {
        for op in ["list", "test"] {
            assert_code(&call(op, json!({"path": path})), "io");
        }
        assert_code(&call("extract", fx.extract(&path)), "io");
    }
    let sums = |path: &Path| call("checksum", json!({"paths": [path], "kinds": []}));
    assert_code(&sums(&fx.path("none")), "io");
    assert_code(&call("list", json!({"path": input})), "unsupported");
    assert_code(
        &call(
            "create",
            create(std::slice::from_ref(&input), &fx.path("t.rar"), "rar"),
        ),
        "unsupported",
    );
    assert_code(
        &call("create", create(&[], &fx.path("t.zip"), "zip")),
        "invalid_request",
    );
    let request = json!({"path": zip, "entry": "none", "dir": fx.path("out")});
    assert_code(&call("extract_entry", request), "invalid_request");

    // The same length, so that the archive stays valid.
    let bytes = fs::read(fx.pack("e.tar", "tar", &[fx.write("xx/etc", b"")], None)).unwrap();
    let mut header = bytes.clone();
    header[..6].copy_from_slice(b"../etc");
    header[148..156].copy_from_slice(b"        ");
    let sum: u32 = header[..512].iter().map(|b| u32::from(*b)).sum();
    header[148..156].copy_from_slice(format!("{sum:06o}\0 ").as_bytes());
    let escape = fx.write("escape.tar", &header);
    assert_code(&call("test", json!({"path": escape})), "unsafe_path");
}

/// Damage has its own code, not that of a problem with the disk.
#[test]
fn damaged_archives_have_their_own_code() {
    let fx = Fixture::new();
    let input = fx.write("a", &noise());
    for (name, format) in [
        ("t.zip", "zip"),
        ("t.7z", "seven_z"),
        ("t.tar", "tar"),
        ("t.tar.gz", "tar_gz"),
        ("t.tar.zst", "tar_zst"),
        ("a.gz", "gz"),
        ("a.zst", "zst"),
    ] {
        let bytes = fs::read(fx.pack(name, format, std::slice::from_ref(&input), None)).unwrap();
        // TAR has a checksum only for its header.
        let at = if format == "tar" {
            100
        } else {
            bytes.len() / 2
        };
        assert_damaged(&fx, name, &bytes, Some(at));
    }
    let bytes = rar(0, &noise());
    ok(call("test", json!({"path": fx.write("t.rar", &bytes)})));
    assert_damaged(&fx, "t.rar", &bytes, Some(bytes.len() / 2));
}

/// The same for the formats that only macOS reads.
#[test]
#[cfg(target_os = "macos")]
fn damaged_archives_that_macos_reads_have_the_same_code() {
    use std::process::Command;

    let fx = Fixture::new();
    fx.write("src/a", &noise());
    let run = |tool: &str, args: &[&str]| {
        let status = Command::new(tool)
            .args(args)
            .current_dir(fx.path(""))
            .status();
        assert!(status.unwrap().success(), "{tool} {args:?}");
    };
    for (name, args) in [
        ("a.bz2", &["--format", "raw", "-cjf"][..]),
        ("a.xz", &["--format", "raw", "-cJf"]),
        ("t.tar.bz2", &["-cjf"]),
        ("t.tar.xz", &["-cJf"]),
    ] {
        run("/usr/bin/tar", &[args, &[name, "-C", "src", "a"]].concat());
    }
    run(
        "/usr/bin/hdiutil",
        &[
            "makehybrid",
            "-quiet",
            "-iso",
            "-joliet",
            "-o",
            "t.iso",
            "src",
        ],
    );
    for name in ["cab_2.cab", "lha_header2.lzh"] {
        let samples = "../rustyrar-core/tests/fixtures/libarchive";
        let sample = Path::new(env!("CARGO_MANIFEST_DIR"))
            .join(samples)
            .join(name);
        fs::copy(sample, fx.path(name)).unwrap();
    }
    for name in [
        "a.bz2",
        "a.xz",
        "t.tar.bz2",
        "t.tar.xz",
        "t.iso",
        "cab_2.cab",
        "lha_header2.lzh",
    ] {
        ok(call("test", json!({"path": fx.path(name)})));
        let mut bytes = fs::read(fx.path(name)).unwrap();
        // An ISO ends with padding.
        bytes.truncate(bytes.iter().rposition(|byte| *byte != 0).unwrap() + 1);
        // It also has no checksums.
        let at = (name != "t.iso").then_some(bytes.len() / 2);
        assert_damaged(&fx, name, &bytes, at);
    }
}

/// Test and extract the archive with the byte `at` changed, and with only its first half.
#[track_caller]
fn assert_damaged(fx: &Fixture, name: &str, bytes: &[u8], at: Option<usize>) {
    let changed = at.map(|at| {
        let mut changed = bytes.to_vec();
        changed[at] ^= 0x55;
        fx.write(&format!("changed/{name}"), &changed)
    });
    let cut = fx.write(&format!("cut/{name}"), &bytes[..bytes.len() / 2]);
    for archive in changed.into_iter().chain([cut]) {
        for reply in [
            call("test", json!({"path": archive})),
            call("extract", fx.extract(&archive)),
        ] {
            assert_eq!(
                reply["error"]["code"],
                "damaged",
                "{}: {reply}",
                archive.display()
            );
        }
        assert!(fx.out().is_empty());
    }
}

/// They are fine, but need another program or a larger computer.
#[test]
fn archives_that_ask_for_too_much_are_unsupported() {
    let fx = Fixture::new();
    // Compressed with a number that no method has.
    let mut zip = fs::read(fx.pack("t.zip", "zip", &[fx.write("a", b"some data")], None)).unwrap();
    let central = zip.windows(4).position(|w| w == b"PK\x01\x02").unwrap();
    zip[8] = 77;
    zip[central + 10] = 77;
    // A frame with a window of 2 TB.
    let zst = [0x28, 0xb5, 0x2f, 0xfd, 0, 0xf8, 1, 0, 0];
    let mut archives = vec![
        ("t.zip", zip),
        ("a.zst", zst.to_vec()),
        ("t.tar.zst", zst.to_vec()),
        // A later version of the method, and a dictionary of 16 GB.
        ("version.rar", rar(5 | 1 << 7, b"some data")),
        ("dictionary.rar", rar(1 | 1 << 7 | 17 << 10, b"some data")),
    ];
    if cfg!(target_os = "macos") {
        // A dictionary of 4 GB, and the start of a file with the method LH1.
        let mut xz = b"\xfd7zXZ\0\0\x04\xe6\xd6\xb4\x46\x02\0\x21\x01\x28\0\0\0".to_vec();
        xz.extend([0; 40]);
        archives.push(("a.xz", xz));
        let mut lha = b"\x17\0-lh1-\x09\0\0\0\x09\0\0\0\0\0\0\0\x20\0\x01a\0\0".to_vec();
        lha[1] = lha[2..]
            .iter()
            .fold(0, |sum: u8, byte| sum.wrapping_add(*byte));
        lha.extend(b"some data\0");
        archives.push(("t.lzh", lha));
    }
    for (name, bytes) in archives {
        let path = fx.write(name, &bytes);
        let entry = if name.starts_with("t.tar") {
            "none"
        } else {
            "a"
        };
        for reply in [
            call("test", json!({"path": path})),
            call("extract", fx.extract(&path)),
            call(
                "extract_entry",
                json!({"path": path, "entry": entry, "dir": fx.path("out")}),
            ),
        ] {
            assert_eq!(reply["error"]["code"], "unsupported", "{name}: {reply}");
        }
        assert!(fx.out().is_empty());
    }
}

/// The library reads the missing part of a header as zeros.
#[test]
fn a_rar_cut_off_in_a_header_is_damaged() {
    let block = |kind: u8, flags: u16, body: &[u8]| {
        let size = (7 + body.len()) as u16;
        let bytes = [&[kind][..], &flags.to_le_bytes(), &size.to_le_bytes(), body].concat();
        [&crc32(&bytes).to_le_bytes()[..2], &bytes].concat()
    };
    let fx = Fixture::new();
    let data = b"some data";
    let size = (data.len() as u32).to_le_bytes();
    let details = [
        &[3][..],
        &crc32(data).to_le_bytes(),
        &[0, 0, 0x21, 0x50, 29, 0x30, 1, 0],
    ];
    let file = [
        &size,
        &size,
        &details.concat()[..],
        &[0xa4, 0x81, 0, 0, b'a'],
    ]
    .concat();
    let header = block(0x74, 0x8000, &file);
    let start = [b"Rar!\x1a\x07\0".to_vec(), block(0x73, 0, &[0; 6])].concat();
    let whole = [&start[..], &header, data, &block(0x7b, 0x4000, b"")].concat();
    ok(call("test", json!({"path": fx.write("t.rar", &whole)})));
    for len in 1..header.len() {
        let path = fx.write("cut.rar", &whole[..start.len() + len]);
        for reply in [
            call("test", json!({"path": path})),
            call("extract", fx.extract(&path)),
        ] {
            assert_eq!(reply["error"]["code"], "damaged", "{len}: {reply}");
        }
    }
}

/// UnRAR itself takes this for complete.
#[test]
fn a_rar_without_its_last_record_ends_too_early() {
    const TEXT: &str = "the archive ends too early, files may be missing";
    let fx = Fixture::new();
    let whole = rar(0, b"some data");
    let archive = fx.write("t.rar", &whole[..whole.len() - rar_end().len()]);
    assert_eq!(ok(call("list", json!({"path": archive})))["entryCount"], 1);
    let is_damaged = |reply: Value| {
        assert_code(&reply, "damaged");
        assert_eq!(reply["error"]["message"], TEXT);
    };
    is_damaged(call("test", json!({"path": archive})));
    let note = json!([{"path": "t.rar", "reason": TEXT}]);
    assert_eq!(ok(call("extract", fx.extract(&archive)))["skipped"], note);
    let entry = |name: &str| {
        call(
            "extract_entry",
            json!({"path": archive, "entry": name, "dir": fx.path("out")}),
        )
    };
    assert_eq!(ok(entry("a"))["skipped"], note);
    is_damaged(entry("b"));
    assert_eq!(fx.out(), ["a", "a 2"]);
}

#[test]
fn create_overwrites_unless_it_is_told_not_to() {
    let fx = Fixture::new();
    let input = fx.write("a.txt", b"some data");
    for (volume_size, name) in [(Value::Null, "家.zip"), (json!(4096), "家.zip.001")] {
        let old = fx.write(name, b"old");
        let mut request = create(std::slice::from_ref(&input), &fx.path("家.zip"), "zip");
        request["volumeSize"] = volume_size;
        request["overwrite"] = json!(false);
        assert_code(&call("create", request.clone()), "already_exists");
        assert_eq!(std::fs::read(&old).unwrap(), b"old");
        // `null` is the same as nothing.
        request["overwrite"] = Value::Null;
        ok(call("create", request.clone()));
        assert_eq!(ok(call("list", json!({"path": old})))["entryCount"], 1);
        request.as_object_mut().unwrap().remove("overwrite");
        ok(call("create", request));
    }
}

#[test]
fn a_missing_volume_is_named() {
    let fx = Fixture::new();
    let input = fx.write("a", &noise());
    for (name, format) in [
        ("t.zip", "zip"),
        ("t.7z", "seven_z"),
        ("t.tar.gz", "tar_gz"),
        ("t.tar.zst", "tar_zst"),
    ] {
        let mut request = create(std::slice::from_ref(&input), &fx.path(name), format);
        request["volumeSize"] = json!(4096);
        let summary = ok(call("create", request));
        let count = summary["volumeCount"].as_u64().unwrap();
        assert!(count > 3, "{name}: {count}");
        let volume = |n: u64| fx.path(&format!("{name}.{n:03}"));
        let replies = |lost: u64, code: &str| {
            fs::rename(volume(lost), fx.path("lost")).unwrap();
            let first = volume(1);
            for reply in [
                call("test", json!({"path": first})),
                call("extract", fx.extract(&first)),
            ] {
                assert_code(&reply, code);
                let text = reply["error"]["message"].as_str().unwrap();
                assert!(text.contains(&format!("{name}.{lost:03}")), "{text}");
            }
            fs::rename(fx.path("lost"), volume(lost)).unwrap();
        };
        // Only the size of the others tells that the last one is missing.
        replies(count, "damaged");
        replies(2, "invalid_request");
        ok(call("test", json!({"path": volume(1)})));
    }
}

#[test]
fn a_password_can_have_a_zero_byte_unless_the_format_forbids_it() {
    let fx = Fixture::new();
    let password = "hunter2\0x";
    for format in ["zip", "seven_z"] {
        let archive = fx.pack(
            format,
            format,
            &[fx.write("a", b"some data")],
            Some(password),
        );
        ok(call("test", json!({"path": archive, "password": password})));
        let wrong = json!({"path": archive, "password": "hunter2"});
        assert_code(&call("test", wrong), "invalid_password");
    }
    let archive = fx.write("t.rar", &rar(0, b"some data"));
    let mut extract = fx.extract(&archive);
    extract["password"] = json!(password);
    let entry = json!({"path": archive, "password": password, "entry": "a", "dir": fx.path("out")});
    for reply in [
        call("list", json!({"path": archive, "password": password})),
        call("test", json!({"path": archive, "password": password})),
        call("extract", extract),
        call("extract_entry", entry),
    ] {
        assert_code(&reply, "invalid_request");
        let text = reply["error"]["message"].as_str().unwrap();
        assert!(
            text.contains("password") && !text.contains("hunter2"),
            "{text}"
        );
    }
    assert!(fx.out().is_empty());
}

/// Data that hardly gets smaller.
fn noise() -> Vec<u8> {
    let mut state = 1u32;
    let next = |_| {
        state ^= state << 13;
        state ^= state >> 17;
        state ^= state << 5;
        state as u8
    };
    (0..100_000).map(next).collect()
}

/// A RAR 5 archive with the file `a`. `method` is the field for the version, the method and the
/// dictionary of the compression. 0 means none.
fn rar(method: usize, data: &[u8]) -> Vec<u8> {
    let size = vint(data.len());
    let file = [
        &[2, 2][..],
        &size,
        &[4],
        &size,
        &[0],
        &crc32(data).to_le_bytes(),
        &vint(method),
        &[1, 1, b'a'],
    ];
    let start = [&b"Rar!\x1a\x07\x01\0"[..], &rar_block(&[1, 0, 0])].concat();
    assert_eq!(start.len(), RAR_START);
    [start, rar_block(&file.concat()), data.to_vec(), rar_end()].concat()
}

/// The size of what comes before the first file.
const RAR_START: usize = 16;

fn rar_end() -> Vec<u8> {
    rar_block(&[5, 0, 0])
}

fn rar_block(header: &[u8]) -> Vec<u8> {
    let body = [vint(header.len()), header.to_vec()].concat();
    [crc32(&body).to_le_bytes().to_vec(), body].concat()
}

fn vint(mut n: usize) -> Vec<u8> {
    let mut out = Vec::new();
    while n > 0x7f {
        out.push(n as u8 | 0x80);
        n >>= 7;
    }
    out.push(n as u8);
    out
}

fn crc32(data: &[u8]) -> u32 {
    !data.iter().fold(!0, |crc, byte| {
        (0..8).fold(crc ^ u32::from(*byte), |crc, _| {
            (crc >> 1) ^ ((crc & 1) * 0xedb8_8320)
        })
    })
}

#[test]
fn bad_json_is_invalid_request() {
    for request in [
        "",
        "{",
        "[]",
        "null",
        "7",
        "{\"path\": }",
        "{\"path\": 7}",
        "{} {}",
    ] {
        assert_code(&call_text("list", request, None, None), "invalid_request");
    }
    assert_code(
        &call_text("no such op", "{}", None, None),
        "invalid_request",
    );

    let message = |op: &str, request: Value| {
        let reply = call(op, request);
        assert_code(&reply, "invalid_request");
        reply["error"]["message"].as_str().unwrap().to_owned()
    };
    // What is missing is named.
    assert!(message("list", json!({})).contains("'path'"));
    assert!(message("checksum", json!({"paths": []})).contains("'kinds'"));
    let custom = json!({"path": "/a.zip", "target": {"mode": "custom"}});
    assert!(message("destination", custom).contains("'path'"));
    let mut request =
        json!({"archivePath": "/a", "target": {"mode": "here"}, "selectedEntries": []});
    assert!(message("extract", request.clone()).contains("'overwrite'"));

    // A password never comes back, wherever it was put.
    request["overwrite"] = json!("hunter2");
    assert!(!message("extract", request).contains("hunter2"));
    assert!(!message("list", json!({"path": "/a", "password": ["hunter2"]})).contains("hunter2"));
    assert!(!message("list", json!({"path": "/a", "password": 4711})).contains("4711"));
    let request = r#"{"path": "/a", "password": "hunter2}"#;
    let reply = call_text("list", request, None, None);
    assert_code(&reply, "invalid_request");
    assert!(!reply.to_string().contains("hunter2"));
}

#[test]
fn null_arguments_do_not_crash() {
    let (op, request) = (c"list".as_ptr(), c"{}".as_ptr());
    let null = ptr::null();
    for (op, request) in [(null, null), (op, null), (null, request)] {
        let reply = unsafe {
            take(rr_call(
                op,
                request,
                ptr::null_mut(),
                None,
                None,
                ptr::null_mut(),
            ))
        };
        assert_code(&reply, "invalid_request");
    }
    // Not UTF-8.
    for (op, request) in [
        (op, c"{\"path\": \"\xff\"}".as_ptr()),
        (c"\xff".as_ptr(), request),
    ] {
        let reply = unsafe {
            take(rr_call(
                op,
                request,
                ptr::null_mut(),
                None,
                None,
                ptr::null_mut(),
            ))
        };
        assert_code(&reply, "invalid_request");
    }
    unsafe {
        rr_job_cancel(ptr::null_mut());
        rr_job_set_paused(ptr::null_mut(), true);
        rr_job_free(ptr::null_mut());
        rr_string_free(ptr::null_mut());
    }
}

// ---- Jobs ----

/// Calls `act` with the first event that shows some progress. Until then the job runs only for a moment
/// after each event, as a fast computer can do all the work between two of them.
fn mid_way<'a>(job: &'a Job, act: impl Fn() + Sync + 'a) -> Watcher<'a> {
    job.set_paused(true);
    let on_event = move |event: &Value| {
        if number(event, "bytesDone") == 0.0 {
            job.set_paused(false);
            thread::sleep(Duration::from_millis(2));
            job.set_paused(true);
        } else if number(event, "percent") < 100.0 {
            act();
        }
    };
    Watcher {
        on_event: Some(Box::new(on_event)),
        ..Watcher::default()
    }
}

#[test]
fn cancel_from_another_thread() {
    let fx = Fixture::new();
    let job = Job::new();
    let (started, wait) = std::sync::mpsc::channel();
    let started = Mutex::new(started);
    let watcher = mid_way(&job, || started.lock().unwrap().send(()).unwrap_or(()));
    let request = json!({"paths": [large(&fx)], "kinds": ["sha1", "sha256", "sha512", "md5"]});
    let reply = thread::scope(|scope| {
        let work =
            scope.spawn(|| call_text("checksum", &request.to_string(), Some(&job), Some(&watcher)));
        wait.recv_timeout(Duration::from_secs(60)).unwrap();
        job.cancel();
        work.join().unwrap()
    });
    assert_code(&reply, "cancelled");
    let events = watcher.events.lock().unwrap();
    assert!(number(events.last().unwrap(), "percent") < 100.0);
    drop(events);

    // It stays cancelled, and a pause does not change that.
    job.set_paused(true);
    for (op, request) in [
        ("checksum", request),
        ("list", json!({"path": "/none.zip"})),
    ] {
        assert_code(
            &call_text(op, &request.to_string(), Some(&job), None),
            "cancelled",
        );
    }
}

#[test]
fn a_list_can_be_paused_and_cancelled() {
    let fx = Fixture::new();
    let input = fx.write("a", b"abc");
    let archive = fx.pack("t.zip", "zip", &[input], None);
    let request = json!({"path": archive}).to_string();
    for cancels in [false, true] {
        let job = Job::new();
        job.set_paused(true);
        let reply = thread::scope(|scope| {
            let work = scope.spawn(|| call_text("list", &request, Some(&job), None));
            thread::sleep(Duration::from_millis(200));
            assert!(!work.is_finished());
            if cancels {
                job.cancel()
            } else {
                job.set_paused(false)
            }
            work.join().unwrap()
        });
        if cancels {
            assert_code(&reply, "cancelled");
        } else {
            let listing = ok(reply);
            assert_eq!(listing["sizesIncomplete"], false);
            assert_eq!(listing["unsafeEntryCount"], 0);
            assert_eq!(listing["entries"][0]["sizeUnknown"], false);
        }
    }
}

#[test]
fn a_cancelled_extraction_leaves_nothing() {
    let fx = Fixture::new();
    let archive = fx.pack("t.zip", "zip", &[large(&fx)], None);
    let job = Job::new();
    let was_there = Mutex::new(false);
    let watcher = mid_way(&job, || {
        *was_there.lock().unwrap() |= !fx.out().is_empty();
        job.cancel();
    });
    let reply = call_text(
        "extract",
        &fx.extract(&archive).to_string(),
        Some(&job),
        Some(&watcher),
    );
    assert_code(&reply, "cancelled");
    assert!(*was_there.lock().unwrap());
    assert!(!fx.path("out").exists());
}

#[test]
fn pause_from_another_thread() {
    let fx = Fixture::new();
    let job = Job::new();
    job.set_paused(true);
    let input = fx.write("a", b"abc");
    let watcher = Watcher::default();
    let request = json!({"paths": [input], "kinds": ["crc32"]}).to_string();
    thread::scope(|scope| {
        let work = scope.spawn(|| call_text("checksum", &request, Some(&job), Some(&watcher)));
        thread::sleep(Duration::from_millis(400));
        assert!(!work.is_finished());
        {
            let events = watcher.events.lock().unwrap();
            assert!(
                events.len() >= 2 && events.iter().all(|e| e["paused"] == true),
                "{events:?}"
            );
        }
        job.set_paused(false);
        ok(work.join().unwrap());
    });
    assert_eq!(
        watcher.events.lock().unwrap().last().unwrap()["paused"],
        false
    );
}

#[test]
fn a_busy_job_is_refused() {
    let fx = Fixture::new();
    let input = fx.write("a", b"abc");
    let request = json!({"paths": [input], "kinds": ["crc32"]}).to_string();
    let job = Job::new();
    job.set_paused(true);
    thread::scope(|scope| {
        let work = scope.spawn(|| call_text("checksum", &request, Some(&job), None));
        thread::sleep(Duration::from_millis(200));
        let reply = call_text("destination", "{}", Some(&job), None);
        assert_code(&reply, "invalid_request");
        assert!(
            reply["error"]["message"].as_str().unwrap().contains("job"),
            "{reply}"
        );
        // Another one is free.
        let request = json!({"level": "fast", "totalBytes": 1}).to_string();
        ok(call_text(
            "sevenz_defaults",
            &request,
            Some(&Job::new()),
            None,
        ));
        job.set_paused(false);
        ok(work.join().unwrap());
    });
    ok(call_text("checksum", &request, Some(&job), None));
}

// ---- Callbacks ----

#[test]
fn conflict_callback_is_used() {
    let answers = [
        (0, vec!["new"], 0),
        (1, vec!["old", "new"], 0),
        (2, vec!["old"], 1),
        (7, vec!["old"], 1),
        (-1, vec!["old"], 1),
    ];
    for (answer, expected, skipped) in answers {
        let fx = Fixture::new();
        let archive = fx.pack("t.zip", "zip", &[fx.write("ä.txt", b"new")], None);
        fx.write("out/ä.txt", b"old");
        let watcher = Watcher {
            on_question: Some(Box::new(move |_| answer)),
            ..Watcher::default()
        };
        let reply = call_text(
            "extract",
            &fx.extract(&archive).to_string(),
            None,
            Some(&watcher),
        );
        assert_eq!(
            ok(reply)["skipped"].as_array().unwrap().len(),
            skipped,
            "{answer}"
        );
        assert_eq!(
            *watcher.questions.lock().unwrap(),
            [fx.path("out/ä.txt")],
            "{answer}"
        );
        let mut texts = vec![fs::read_to_string(fx.path("out/ä.txt")).unwrap()];
        texts.extend(fs::read_to_string(fx.path("out/ä 2.txt")));
        assert_eq!(texts, expected, "{answer}");
    }
}

/// A TAR with the file `a`, the symbolic link `soft`, the hard link `hard` and the file `last`.
fn tar_with_links(fx: &Fixture) -> PathBuf {
    let mut bytes = Vec::new();
    for (name, kind, target, content) in [
        ("a", b'0', "", "new"),
        ("soft", b'2', "a", ""),
        ("hard", b'1', "a", ""),
        ("last", b'0', "", "last"),
    ] {
        let mut header = [0u8; 512];
        let mut put = |at: usize, text: &str| {
            header[at..at + text.len()].copy_from_slice(text.as_bytes());
        };
        put(0, name);
        put(100, "0000644");
        put(108, "0000000");
        put(116, "0000000");
        put(124, &format!("{:011o}", content.len()));
        put(136, "00000000000");
        put(148, "        ");
        put(157, target);
        put(257, "ustar\x0000");
        header[156] = kind;
        let sum: u32 = header.iter().map(|b| u32::from(*b)).sum();
        header[148..155].copy_from_slice(format!("{sum:06o}\0").as_bytes());
        bytes.extend(header);
        bytes.extend(content.as_bytes());
        bytes.resize(bytes.len().next_multiple_of(512), 0);
    }
    bytes.resize(bytes.len() + 1024, 0);
    fx.write("t.tar", &bytes)
}

/// The user agrees to replace everything, and starts to use the files before that is done.
#[test]
fn the_replace_callback_has_the_last_word() {
    for (allowed, asks) in [(true, true), (true, false), (false, true), (false, false)] {
        let fx = Fixture::new();
        let archive = tar_with_links(&fx);
        for name in ["a", "soft", "hard"] {
            fx.write(&format!("out/{name}"), b"old");
        }
        let checked = Mutex::new(Vec::new());
        let on_replace = |path: &Path| {
            assert_eq!(
                fs::read(path).unwrap(),
                b"old",
                "asked before it is replaced"
            );
            checked.lock().unwrap().push(path.to_path_buf());
            allowed
        };
        let watcher = Watcher {
            on_question: asks.then(|| Box::new(|_: &Path| 0) as _),
            on_replace: Some(Box::new(on_replace)),
            ..Watcher::default()
        };
        let mut request = fx.extract(&archive);
        request["overwrite"] = json!(!asks);
        let reply = ok(call_text(
            "extract",
            &request.to_string(),
            None,
            Some(&watcher),
        ));
        assert_eq!(reply["filesProcessed"], 4);
        assert_eq!(reply["skipped"], json!([]));
        assert_eq!(
            *checked.lock().unwrap(),
            ["a", "hard", "soft"].map(|n| fx.path("out").join(n))
        );
        let read = |name: &str| fs::read_to_string(fx.path("out").join(name)).unwrap();
        if allowed {
            assert_eq!(fx.out(), ["a", "hard", "last", "soft"]);
            assert_eq!((read("a"), read("hard")), ("new".into(), "new".into()));
        } else {
            assert_eq!(
                fx.out(),
                ["a", "a 2", "hard", "hard 2", "last", "soft", "soft 2"]
            );
            for name in ["a", "hard", "soft"] {
                assert_eq!(read(name), "old");
            }
            assert_eq!((read("a 2"), read("hard 2")), ("new".into(), "new".into()));
            assert!(fx.path("out/soft 2").is_symlink());
        }
    }
}

#[test]
fn a_cancel_during_the_replace_callback_takes_effect_after_it() {
    for allowed in [true, false] {
        let fx = Fixture::new();
        let archive = tar_with_links(&fx);
        fx.write("out/soft", b"old");
        let job = Job::new();
        let on_replace = |_: &Path| {
            job.cancel();
            allowed
        };
        let watcher = Watcher {
            on_question: Some(Box::new(|_| 0)),
            on_replace: Some(Box::new(on_replace)),
            ..Watcher::default()
        };
        let request = fx.extract(&archive).to_string();
        assert_code(
            &call_text("extract", &request, Some(&job), Some(&watcher)),
            "cancelled",
        );
        assert_eq!(fx.out(), ["soft"]);
        assert_eq!(fs::read(fx.path("out/soft")).unwrap(), b"old");
    }
}

/// A file that a link had replaced cannot go back. Also a cancelled call tells where it is.
#[test]
fn a_file_that_cannot_go_back_is_in_the_reply() {
    for (cancels, code) in [(false, "io"), (true, "cancelled")] {
        let fx = Fixture::new();
        let archive = tar_with_links(&fx);
        fx.write("out/hard", b"old hard");
        fx.write("out/soft", b"old");
        let job = Job::new();
        let close =
            |mode| fs::set_permissions(fx.path("out"), fs::Permissions::from_mode(mode)).unwrap();
        // Hard links come first, so this one is replaced already.
        let on_replace = |path: &Path| {
            if path.ends_with("soft") {
                close(0o555);
                if cancels {
                    job.cancel();
                }
            }
            true
        };
        let watcher = Watcher {
            on_question: Some(Box::new(|_| 0)),
            on_replace: Some(Box::new(on_replace)),
            ..Watcher::default()
        };
        let request = fx.extract(&archive).to_string();
        let reply = call_text("extract", &request, Some(&job), Some(&watcher));
        close(0o755);
        assert_code(&reply, code);
        let left = reply["error"]["leftFiles"]
            .as_array()
            .unwrap_or_else(|| panic!("{reply}"));
        assert_eq!(left.len(), 1, "{reply}");
        assert_eq!(left[0]["path"], json!(fx.path("out/hard")));
        assert!(!left[0]["reason"].as_str().unwrap().is_empty());
        let now = left[0]["now"].as_str().unwrap();
        assert_eq!(fs::read(now).unwrap(), b"old hard");
        assert!(
            reply["error"]["message"].as_str().unwrap().contains(now),
            "{reply}"
        );
    }
    // Other errors do not have the field.
    let reply = call("extract", Fixture::new().extract(Path::new("/no/such.zip")));
    assert!(reply["error"].get("leftFiles").is_none(), "{reply}");
}

#[test]
fn a_cancel_during_a_question_takes_effect_after_it() {
    for answer in [0, 1, 2] {
        let fx = Fixture::new();
        let names: Vec<String> = (0..20).map(|i| format!("{i:02}")).collect();
        let inputs: Vec<_> = names.iter().map(|name| fx.write(name, b"new")).collect();
        let archive = fx.pack("t.zip", "zip", &inputs, None);
        for name in &names {
            fx.write(&format!("out/{name}"), b"old");
        }
        let job = Job::new();
        // The user cancels while the question is open.
        let ask = |_: &Path| {
            thread::scope(|scope| scope.spawn(|| job.cancel()).join().unwrap());
            // Other threads get to the point where they would ask.
            thread::sleep(Duration::from_millis(100));
            answer
        };
        let watcher = Watcher {
            on_question: Some(Box::new(ask)),
            ..Watcher::default()
        };
        let reply = call_text(
            "extract",
            &fx.extract(&archive).to_string(),
            Some(&job),
            Some(&watcher),
        );
        assert_code(&reply, "cancelled");
        assert_eq!(
            watcher.questions.lock().unwrap().len(),
            1,
            "nobody is asked again"
        );
        assert_eq!(fx.out(), names);
        for name in &names {
            assert_eq!(fs::read(fx.path("out").join(name)).unwrap(), b"old");
        }
    }
}

#[test]
fn events_are_limited_and_end_with_the_call() {
    let fx = Fixture::new();
    let input = large(&fx);
    let watcher = Watcher::default();
    let request = json!({"paths": [input], "kinds": ["sha1", "sha256", "sha512", "md5"]});
    let started = Instant::now();
    ok(call_text(
        "checksum",
        &request.to_string(),
        None,
        Some(&watcher),
    ));
    let elapsed = started.elapsed();
    let count = watcher.events.lock().unwrap().len();
    // At most 20 a second, and the last one.
    assert!(
        count >= 2 && count as u128 <= elapsed.as_millis() / 50 + 1,
        "{count} in {elapsed:?}"
    );
    assert_eq!(
        number(watcher.events.lock().unwrap().last().unwrap(), "percent"),
        100.0
    );

    // A slow callback is waited for, and none comes later. Also after an error.
    for (input, is_ok) in [(fx.write("a", b"abc"), true), (fx.path("none"), false)] {
        let slow = |_: &Value| thread::sleep(Duration::from_millis(150));
        let watcher = Watcher {
            on_event: Some(Box::new(slow)),
            ..Watcher::default()
        };
        let request = json!({"paths": [input], "kinds": ["crc32"]}).to_string();
        let reply = call_text("checksum", &request, None, Some(&watcher));
        assert_eq!(reply.get("ok").is_some(), is_ok);
        let count = watcher.events.lock().unwrap().len();
        assert!(count > 0);
        thread::sleep(Duration::from_millis(200));
        assert_eq!(watcher.events.lock().unwrap().len(), count);
    }
}

#[test]
fn the_password_check_shows_in_the_progress() {
    let fx = Fixture::new();
    let archive = fx.pack("t.zip", "zip", &[large(&fx)], Some("hunter2"));
    let watcher = Watcher::default();
    let mut request = fx.extract(&archive);
    request["password"] = json!("hunter2");
    ok(call_text(
        "extract",
        &request.to_string(),
        None,
        Some(&watcher),
    ));
    let events = watcher.events.lock().unwrap();
    let checking = events
        .iter()
        .take_while(|e| e["phase"] == "checking_password");
    assert!(checking.clone().count() > 0, "{events:?}");
    assert!(checking.clone().all(|e| number(e, "percent") == 0.0));
    let rest = &events[checking.count()..];
    assert!(!rest.is_empty() && rest.iter().all(|e| e.get("phase").is_none()));
    assert!(events.iter().all(|e| !e.to_string().contains("hunter2")));
}

// ---- Panics ----

/// The operation for this test is only in debug builds.
#[test]
#[cfg(debug_assertions)]
fn panic_becomes_internal() {
    let fx = Fixture::new();
    let job = Job::new();
    let watcher = Watcher::default();
    let reply = call_text("__panic", "{}", Some(&job), Some(&watcher));
    assert_code(&reply, "internal");

    // Where a worker asks about a conflict, when other files are already written.
    let names: Vec<String> = (0..20).map(|i| format!("{i:02}")).collect();
    let inputs: Vec<_> = names.iter().map(|name| fx.write(name, b"new")).collect();
    let archive = fx.pack("t.zip", "zip", &inputs, None);
    fx.write("out/19", b"old");
    let request = fx.extract(&archive).to_string();
    let reply = call_text("__panic", &request, Some(&job), Some(&watcher));
    assert_code(&reply, "internal");
    assert_eq!(fx.out(), ["19"]);
    assert_eq!(fs::read(fx.path("out/19")).unwrap(), b"old");
    // The threads have ended, and the job can be used again.
    let count = watcher.events.lock().unwrap().len();
    assert!(count > 0);
    thread::sleep(Duration::from_millis(200));
    assert_eq!(watcher.events.lock().unwrap().len(), count);
    ok(call_text(
        "test",
        &json!({"path": archive}).to_string(),
        Some(&job),
        None,
    ));
}

/// The text of a panic can have a password in it.
#[test]
#[cfg(debug_assertions)]
fn a_panic_does_not_print_its_text() {
    const CHILD: &str = "RUSTYRAR_PANIC_TEST";
    const NAME: &str = "a_panic_does_not_print_its_text";
    if std::env::var_os(CHILD).is_some() {
        assert_code(&call("__panic", json!({})), "internal");
        // Also in the threads of the engine.
        let fx = Fixture::new();
        let archive = fx.pack("t.zip", "zip", &[fx.write("a", b"new")], None);
        fx.write("out/a", b"old");
        assert_code(&call("__panic", fx.extract(&archive)), "internal");
        // Other code in the same process is left alone.
        assert!(thread::spawn(|| panic!("from the app")).join().is_err());
        return;
    }
    let child = std::process::Command::new(std::env::current_exe().unwrap())
        .args(["--exact", NAME, "--nocapture"])
        .env(CHILD, "1")
        .output()
        .unwrap();
    let text = String::from_utf8_lossy(&child.stderr);
    assert!(child.status.success(), "{text}");
    assert!(!text.contains("asked for by a test"), "{text}");
    // The place is still there, to find the bug.
    assert_eq!(text.matches("src/lib.rs").count(), 2, "{text}");
    assert!(text.contains("from the app"), "{text}");
}

/// The threads of Grand Central Dispatch have only 512 KB.
#[test]
fn a_small_stack_is_enough() {
    let fx = Fixture::new();
    let input = fx.write("a", &[1; 100_000]);
    let work = move || {
        let mut request = create(&[input], &fx.path("t.7z"), "seven_z");
        request["level"] = json!("ultra");
        ok(call("create", request));
        ok(call("extract", fx.extract(&fx.path("t.7z"))));
    };
    thread::Builder::new()
        .stack_size(128 * 1024)
        .spawn(work)
        .unwrap()
        .join()
        .unwrap();
}

// ---- C ----

/// Build `tests/c/list.c` with the library.
#[cfg(target_os = "macos")]
fn build_c_program(fx: &Fixture) -> PathBuf {
    let root = Path::new(env!("CARGO_MANIFEST_DIR"));
    // Cargo puts it beside this test, with a hash in its name. The newest is from this build. Newer
    // versions have a folder `build/rustyrar-ffi/<hash>/out` for each of the two.
    let test = std::env::current_exe().unwrap();
    let beside = test.parent().unwrap();
    let mut folders = vec![beside.to_path_buf()];
    if beside.ends_with("out") {
        let all = fs::read_dir(beside.ancestors().nth(2).unwrap()).unwrap();
        folders.extend(all.map(|e| e.unwrap().path().join("out")));
    }
    let files = folders
        .iter()
        .filter_map(|folder| fs::read_dir(folder).ok())
        .flatten();
    let libraries = files.map(|e| e.unwrap()).filter(|e| {
        let name = e.file_name().into_string().unwrap_or_default();
        name.starts_with("librustyrar_ffi") && name.ends_with(".a")
    });
    let library = libraries
        .max_by_key(|e| e.metadata().unwrap().modified().unwrap())
        .unwrap();
    let program = fx.path("list");
    let mut cc = std::process::Command::new("cc");
    cc.args(["-std=c11", "-Wall", "-Wextra", "-Werror", "-I"])
        .arg(root.join("include"));
    cc.arg(root.join("tests/c/list.c")).arg(library.path());
    cc.args([
        "-larchive",
        "-lc++",
        "-liconv",
        "-framework",
        "CoreFoundation",
    ]);
    run(cc.arg("-o").arg(&program));
    program
}

#[cfg(target_os = "macos")]
#[track_caller]
fn run(command: &mut std::process::Command) {
    let done = command.output().unwrap();
    assert!(
        done.status.success(),
        "{}",
        String::from_utf8_lossy(&done.stderr)
    );
}

/// The header works in C, and the library can be linked.
#[test]
#[cfg(target_os = "macos")]
fn a_c_program_lists_an_archive() {
    let fx = Fixture::new();
    let archive = fx.pack("t.zip", "zip", &[fx.write("a.txt", b"abc")], None);
    let done = std::process::Command::new(build_c_program(&fx))
        .arg(&archive)
        .output()
        .unwrap();
    let text = String::from_utf8(done.stdout).unwrap();
    assert!(done.status.success(), "{text}");
    assert!(
        text.lines().next().unwrap().contains(r#""path":"a.txt""#),
        "{text}"
    );
}

/// UnRAR takes a file that cannot be read for one that is cut off there.
#[test]
#[cfg(target_os = "macos")]
fn a_disk_error_in_a_rar_is_not_damage() {
    let fx = Fixture::new();
    let program = build_c_program(&fx);
    let library = fx.path("eio.dylib");
    let source = Path::new(env!("CARGO_MANIFEST_DIR")).join("tests/c/eio.c");
    let mut cc = std::process::Command::new("cc");
    run(cc
        .args(["-Wall", "-Wextra", "-Werror", "-dynamiclib", "-o"])
        .arg(&library)
        .arg(source));

    // Two archives with the same first header, joined to one with two files.
    let whole = rar(0, &noise());
    let first = &whole[..whole.len() - rar_end().len()];
    let file = &first[RAR_START..];
    let bytes = [first, file, &rar_end()].concat();
    let path = fs::canonicalize(fx.write("t.rar", &bytes)).unwrap();
    let replies = |at: usize| {
        let done = std::process::Command::new(&program)
            .arg(&path)
            .env("DYLD_INSERT_LIBRARIES", &library)
            .env("BAD_FILE", &path)
            .env("BAD_BYTE", at.to_string())
            .output()
            .unwrap();
        let text = String::from_utf8(done.stdout).unwrap();
        let line = |n| -> Value { serde_json::from_str(text.lines().nth(n).unwrap()).unwrap() };
        (line(0), line(1))
    };
    let (list, test) = replies(bytes.len());
    assert_eq!(
        (&ok(list)["entryCount"], &ok(test)["filesTested"]),
        (&json!(2), &json!(2))
    );
    let second = first.len();
    // In the signature, the headers, where the library would only see fewer files, and the data.
    for at in [
        0,
        5,
        10,
        RAR_START,
        RAR_START + 5,
        second,
        second + 5,
        bytes.len() - 1,
    ] {
        let (list, test) = replies(at);
        assert_code(&list, "io");
        assert_code(&test, "io");
    }
    for at in [1000, second - 1, second + 1000, bytes.len() - 100] {
        assert_code(&replies(at).1, "io");
    }
}

// ---- Swift ----

#[test]
#[cfg(target_os = "macos")]
fn swift_can_import_the_module() {
    let root = Path::new(env!("CARGO_MANIFEST_DIR"));
    let mut swiftc = std::process::Command::new("swiftc");
    swiftc.args([
        "-typecheck",
        "-swift-version",
        "6",
        "-warnings-as-errors",
        "-I",
    ]);
    run(swiftc
        .arg(root.join("include"))
        .arg(root.join("tests/swift/use.swift")));
}
