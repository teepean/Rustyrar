//! The C interface for the macOS app. `include/rustyrar.h` describes it, and the two must agree.
//!
//! A call runs on a thread of its own, and its progress events are sent from another one. Both are
//! joined before the call returns, so no callback comes later.
#![allow(non_camel_case_types)]

use std::ffi::{CStr, CString, c_char, c_void};
use std::io::{self, Write};
use std::panic::{self, AssertUnwindSafe, catch_unwind};
use std::path::{Path, PathBuf};
use std::sync::Once;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::mpsc::{self, RecvTimeoutError};
use std::thread;
use std::time::Duration;

use rustyrar_core::{
    ArchiveListing, CancelToken, ChecksumKind, CompressionLevel, ConflictChoice, CreateOptions,
    ExtractOptions, ExtractTarget, ExtractedEntry, FileChecksums, LeftFile, NameEncoding,
    OperationSummary, ProgressTracker, RustyRarError, THREAD_NAME, TestSummary, checksum_files,
    create_archive, extract_archive_checked, extract_entry_to, list_archive_cancellable,
    resolve_extract_destination, sevenz_defaults, test_archive, zip_bomb_ratio,
};
use serde::de::DeserializeOwned;
use serde::{Deserialize, Serialize};
use serde_json::error::Category;
use zip::result::ZipError;

#[cfg(panic = "abort")]
compile_error!("a panic must become an error for the app, so this library needs unwinding");

/// The time between two progress events.
const EVENT_GAP: Duration = Duration::from_millis(75);

/// Enough for every decoder. The threads of the app have only 512 KB.
const STACK_SIZE: usize = 8 << 20;

// ---- The functions ----

/// Lets other threads pause and cancel a call.
pub struct rr_job {
    cancel: CancelToken,
    busy: AtomicBool,
}

pub type rr_progress_cb = Option<unsafe extern "C" fn(ctx: *mut c_void, event_json: *const c_char)>;
pub type rr_conflict_cb =
    Option<unsafe extern "C" fn(ctx: *mut c_void, path: *const c_char) -> i32>;
pub type rr_replace_cb =
    Option<unsafe extern "C" fn(ctx: *mut c_void, path: *const c_char) -> bool>;

const RR_CONFLICT_REPLACE: i32 = 0;
const RR_CONFLICT_KEEP_BOTH: i32 = 1;

#[unsafe(no_mangle)]
pub extern "C" fn rr_job_new() -> *mut rr_job {
    catch_unwind(|| {
        let job = rr_job {
            cancel: CancelToken::new(),
            busy: AtomicBool::new(false),
        };
        Box::into_raw(Box::new(job))
    })
    .unwrap_or(std::ptr::null_mut())
}

/// # Safety
/// `job` must be null, or from `rr_job_new` and not freed.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn rr_job_cancel(job: *const rr_job) {
    // Safe: the caller promises it.
    with_job(unsafe { job.as_ref() }, |job| job.cancel.cancel());
}

/// # Safety
/// `job` must be null, or from `rr_job_new` and not freed.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn rr_job_set_paused(job: *const rr_job, paused: bool) {
    // Safe: the caller promises it.
    with_job(unsafe { job.as_ref() }, |job| job.cancel.set_paused(paused));
}

/// The threads of the engine. Rust would write the text of a panic to stderr, and it can have a
/// password or another secret in it.
fn hide_panic_texts() {
    static ONCE: Once = Once::new();
    ONCE.call_once(|| {
        let others = panic::take_hook();
        panic::set_hook(Box::new(move |info| {
            if thread::current().name() != Some(THREAD_NAME) {
                return others(info);
            }
            // Only the place, to find the bug.
            if let Some(place) = info.location() {
                let _ = writeln!(io::stderr(), "RustyRAR: a bug at {place}");
            }
        }));
    });
}

fn with_job(job: Option<&rr_job>, act: impl FnOnce(&rr_job)) {
    let _ = catch_unwind(AssertUnwindSafe(|| job.map(act)));
}

/// # Safety
/// `job` must be null, or from `rr_job_new`, not freed, and not used by a call.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn rr_job_free(job: *mut rr_job) {
    let _ = catch_unwind(|| {
        if !job.is_null() {
            // Safe: the caller promises that it is from `Box::into_raw`, and that this is the end.
            drop(unsafe { Box::from_raw(job) });
        }
    });
}

/// # Safety
/// The strings must be null or end with a zero byte, `job` must be null or from `rr_job_new`, all
/// must stay valid during the call, and the callbacks must accept `ctx` on any thread.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn rr_call(
    op: *const c_char,
    request_json: *const c_char,
    job: *const rr_job,
    on_progress: rr_progress_cb,
    on_conflict: rr_conflict_cb,
    ctx: *mut c_void,
) -> *mut c_char {
    // Safe: the caller promises the same.
    unsafe { rr_call_checked(op, request_json, job, on_progress, on_conflict, None, ctx) }
}

/// # Safety
/// The same as for `rr_call`.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn rr_call_checked(
    op: *const c_char,
    request_json: *const c_char,
    job: *const rr_job,
    on_progress: rr_progress_cb,
    on_conflict: rr_conflict_cb,
    on_replace: rr_replace_cb,
    ctx: *mut c_void,
) -> *mut c_char {
    let callbacks = Callbacks {
        on_progress,
        on_conflict,
        on_replace,
        ctx,
    };
    let reply = catch_unwind(AssertUnwindSafe(|| {
        // Safe: the caller promises it.
        let (op, request, job) = unsafe {
            (
                text(op, "operation"),
                text(request_json, "request"),
                job.as_ref(),
            )
        };
        let result = op.and_then(|op| call(op, request?, job, &callbacks));
        CString::new(result.unwrap_or_else(|failure| failure.reply())).ok()
    }));
    let reply = reply.ok().flatten().unwrap_or_else(|| {
        c"{\"error\":{\"code\":\"internal\",\"message\":\"the reply could not be made\"}}"
            .to_owned()
    });
    reply.into_raw()
}

/// # Safety
/// `string` must be null, or a reply of `rr_call` or `rr_call_checked` that is not freed.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn rr_string_free(string: *mut c_char) {
    let _ = catch_unwind(|| {
        if !string.is_null() {
            // Safe: the caller promises that it is from `CString::into_raw`.
            drop(unsafe { CString::from_raw(string) });
        }
    });
}

/// # Safety
/// `raw` must be null, or a string that stays valid for `'a`.
unsafe fn text<'a>(raw: *const c_char, what: &str) -> Result<&'a str, Failure> {
    if raw.is_null() {
        return Err(Failure::request(format!("the {what} is missing")));
    }
    // Safe: the caller promises it.
    let text = unsafe { CStr::from_ptr(raw) };
    text.to_str()
        .map_err(|_| Failure::request(format!("the {what} is not valid UTF-8")))
}

// ---- Requests and replies ----

#[derive(Deserialize)]
struct ArchiveRequest {
    path: PathBuf,
    password: Option<String>,
}

#[derive(Deserialize)]
struct EntryRequest {
    path: PathBuf,
    entry: String,
    password: Option<String>,
    dir: PathBuf,
}

#[derive(Deserialize)]
struct ChecksumRequest {
    paths: Vec<PathBuf>,
    kinds: Vec<ChecksumKind>,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct DefaultsRequest {
    level: CompressionLevel,
    total_bytes: u64,
}

#[derive(Deserialize)]
struct DestinationRequest {
    path: PathBuf,
    target: ExtractTarget,
}

#[derive(Serialize)]
#[cfg_attr(test, derive(Deserialize))]
#[serde(rename_all = "camelCase")]
struct ListReply {
    #[serde(flatten)]
    listing: ArchiveListing,
    #[serde(skip_serializing_if = "Option::is_none")]
    zip_bomb_ratio: Option<u64>,
}

#[derive(Serialize)]
#[cfg_attr(test, derive(Deserialize))]
struct DestinationReply {
    path: PathBuf,
}

#[derive(Serialize)]
#[serde(rename_all = "lowercase")]
enum Reply<T> {
    Ok(T),
    Error(Failure),
}

#[derive(Serialize)]
struct Failure {
    code: &'static str,
    message: String,
    #[serde(rename = "leftFiles", skip_serializing_if = "Vec::is_empty")]
    left_files: Vec<LeftFile>,
}

impl Failure {
    fn request(message: String) -> Self {
        Self {
            code: "invalid_request",
            message,
            left_files: Vec::new(),
        }
    }

    fn internal() -> Self {
        // Without the text of the panic, as nobody knows what is in it.
        let message = "something went wrong inside of RustyRAR".to_owned();
        Self {
            code: "internal",
            message,
            left_files: Vec::new(),
        }
    }

    fn reply(self) -> String {
        serde_json::to_string(&Reply::<()>::Error(self)).unwrap_or_default()
    }
}

fn reply(result: impl Serialize) -> Result<String, Failure> {
    serde_json::to_string(&Reply::Ok(result)).map_err(|_| Failure::internal())
}

fn parse<T: DeserializeOwned>(request: &str) -> Result<T, Failure> {
    serde_json::from_str(request).map_err(|e| {
        let text = e.to_string();
        let missing = text
            .strip_prefix("missing field `")
            .and_then(|rest| rest.split_once('`'));
        if let Some((name, _)) = missing {
            return Failure::request(format!("the request has no field '{name}'"));
        }
        // Not the text itself: it can quote the request, which may have a password.
        let problem = match e.classify() {
            Category::Data => "has a wrong value",
            _ => "is not valid JSON",
        };
        let (line, column) = (e.line(), e.column());
        Failure::request(format!(
            "the request {problem} at line {line}, column {column}"
        ))
    })
}

/// Paths in JSON have to be UTF-8.
fn utf8(path: PathBuf) -> PathBuf {
    match path.to_str() {
        Some(_) => path,
        None => path.to_string_lossy().into_owned().into(),
    }
}

fn without_empty(password: &Option<String>) -> Option<&str> {
    password.as_deref().filter(|password| !password.is_empty())
}

// ---- Errors ----

fn failure(error: &RustyRarError) -> Failure {
    let left_files = match error {
        RustyRarError::FilesLeft { files, .. } => files
            .iter()
            .cloned()
            .map(|file| LeftFile {
                path: utf8(file.path),
                now: file.now.map(utf8),
                ..file
            })
            .collect(),
        _ => Vec::new(),
    };
    Failure {
        code: code_of(error),
        message: error.to_string(),
        left_files,
    }
}

fn code_of(error: &RustyRarError) -> &'static str {
    match error {
        RustyRarError::Damaged(_) => "damaged",
        RustyRarError::UnsupportedFormat(_) => "unsupported",
        // What is left of RAR are problems with its files.
        RustyRarError::Io(_) | RustyRarError::Rar(_) => "io",
        RustyRarError::Zip(e) => match e {
            ZipError::Io(_) => "io",
            ZipError::UnsupportedArchive(_) | ZipError::CompressionMethodNotSupported(_) => {
                "unsupported"
            }
            // The others are damage when reading, which has its own error. The library may add more.
            _ => "internal",
        },
        RustyRarError::UnsafePath { .. } => "unsafe_path",
        RustyRarError::PasswordRequired => "password_required",
        RustyRarError::InvalidPassword => "invalid_password",
        RustyRarError::EntryNotFound(_) | RustyRarError::InvalidInput(_) => "invalid_request",
        RustyRarError::AlreadyExists(_) => "already_exists",
        RustyRarError::Cancelled => "cancelled",
        RustyRarError::FilesLeft { error, .. } => code_of(error),
        // 7Z: only from creating an archive.
        RustyRarError::SevenZ(_) | RustyRarError::Other(_) => "internal",
    }
}

// ---- Calls ----

struct Callbacks {
    on_progress: rr_progress_cb,
    on_conflict: rr_conflict_cb,
    on_replace: rr_replace_cb,
    ctx: *mut c_void,
}

// Safe: the header says that the callbacks are called on other threads.
unsafe impl Send for Callbacks {}
unsafe impl Sync for Callbacks {}

impl Callbacks {
    fn ask(
        &self,
        ask: unsafe extern "C" fn(*mut c_void, *const c_char) -> i32,
        path: &Path,
    ) -> ConflictChoice {
        let Ok(path) = CString::new(path.to_string_lossy().into_owned()) else {
            return ConflictChoice::Skip;
        };
        // Safe: the string lives until the callback returns.
        match unsafe { ask(self.ctx, path.as_ptr()) } {
            RR_CONFLICT_REPLACE => ConflictChoice::Replace,
            RR_CONFLICT_KEEP_BOTH => ConflictChoice::KeepBoth,
            // `RR_CONFLICT_SKIP`, and everything else.
            _ => ConflictChoice::Skip,
        }
    }

    fn may_replace(
        &self,
        ask: unsafe extern "C" fn(*mut c_void, *const c_char) -> bool,
        path: &Path,
    ) -> bool {
        let path = CString::new(path.to_string_lossy().into_owned());
        // Safe: the string lives until the callback returns.
        path.is_ok_and(|path| unsafe { ask(self.ctx, path.as_ptr()) })
    }
}

/// Marks a job as busy until it is dropped.
struct InUse<'a>(&'a rr_job);

impl<'a> InUse<'a> {
    fn new(job: &'a rr_job) -> Result<Self, Failure> {
        if job.busy.swap(true, Ordering::AcqRel) {
            return Err(Failure::request(
                "the job is in use by another call".to_owned(),
            ));
        }
        Ok(Self(job))
    }
}

impl Drop for InUse<'_> {
    fn drop(&mut self) {
        self.0.busy.store(false, Ordering::Release);
    }
}

/// Returns the reply.
fn call(
    op: &str,
    request: &str,
    job: Option<&rr_job>,
    callbacks: &Callbacks,
) -> Result<String, Failure> {
    let _in_use = job.map(InUse::new).transpose()?;
    let cancel = job.map_or_else(CancelToken::new, |job| job.cancel.clone());
    if cancel.is_cancelled() {
        return Err(failure(&RustyRarError::Cancelled));
    }
    hide_panic_texts();
    let call = Call {
        op,
        cancel: &cancel,
        callbacks,
    };
    thread::scope(|scope| {
        let builder = thread::Builder::new()
            .name(THREAD_NAME.to_owned())
            .stack_size(STACK_SIZE);
        let Ok(work) = builder.spawn_scoped(scope, || call.run(request)) else {
            return Err(Failure::internal());
        };
        // An error here is a panic.
        work.join().unwrap_or_else(|_| Err(Failure::internal()))
    })
}

struct Call<'a> {
    op: &'a str,
    cancel: &'a CancelToken,
    callbacks: &'a Callbacks,
}

impl Call<'_> {
    fn run(&self, request: &str) -> Result<String, Failure> {
        let cancel = self.cancel;
        match self.op {
            "list" => {
                let ArchiveRequest { path, password } = parse(request)?;
                let (password, encoding) = (without_empty(&password), NameEncoding::Auto);
                let listing = list_archive_cancellable(&path, password, encoding, cancel)
                    .map_err(|e| failure(&e))?;
                let zip_bomb_ratio = zip_bomb_ratio(&listing);
                let archive_path = utf8(listing.archive_path);
                reply(ListReply {
                    listing: ArchiveListing {
                        archive_path,
                        ..listing
                    },
                    zip_bomb_ratio,
                })
            }
            "extract" => {
                let opts: ExtractOptions = parse(request)?;
                let ask = self.callbacks.on_conflict.map(|ask| {
                    move |path: &Path| {
                        // Another thread can come here just when the user has cancelled.
                        if cancel.is_cancelled() {
                            return ConflictChoice::Skip;
                        }
                        self.callbacks.ask(ask, path)
                    }
                });
                let on_conflict = ask.as_ref().map(|ask| ask as _);
                let check = self.callbacks.on_replace.map(|ask| {
                    move |path: &Path| {
                        !cancel.is_cancelled() && self.callbacks.may_replace(ask, path)
                    }
                });
                let may_replace = check.as_ref().map(|check| check as _);
                let summary = self.with_progress(|tracker| {
                    extract_archive_checked(&opts, 0, tracker, cancel, on_conflict, may_replace)
                })?;
                reply(OperationSummary {
                    output_path: utf8(summary.output_path),
                    ..summary
                })
            }
            "create" => {
                let opts: CreateOptions = parse(request)?;
                let summary =
                    self.with_progress(|tracker| create_archive(&opts, tracker, cancel))?;
                reply(OperationSummary {
                    output_path: utf8(summary.output_path),
                    ..summary
                })
            }
            "test" => {
                let ArchiveRequest { path, password } = parse(request)?;
                let summary = self.with_progress(|tracker| {
                    test_archive(&path, without_empty(&password), tracker, cancel)
                })?;
                reply(TestSummary {
                    archive_path: utf8(summary.archive_path),
                    ..summary
                })
            }
            "extract_entry" => {
                let EntryRequest {
                    path,
                    entry,
                    password,
                    dir,
                } = parse(request)?;
                let password = without_empty(&password);
                let ExtractedEntry { path, skipped } = self.with_progress(|tracker| {
                    extract_entry_to(&path, &entry, password, &dir, tracker, cancel)
                })?;
                reply(ExtractedEntry {
                    path: utf8(path),
                    skipped,
                })
            }
            "checksum" => {
                let ChecksumRequest { paths, kinds } = parse(request)?;
                let files =
                    self.with_progress(|tracker| checksum_files(&paths, &kinds, tracker, cancel))?;
                let files = files.into_iter();
                reply(
                    files
                        .map(|f| FileChecksums {
                            path: utf8(f.path),
                            ..f
                        })
                        .collect::<Vec<_>>(),
                )
            }
            "sevenz_defaults" => {
                let DefaultsRequest { level, total_bytes } = parse(request)?;
                reply(sevenz_defaults(level, total_bytes))
            }
            "destination" => {
                let DestinationRequest { path, target } = parse(request)?;
                reply(DestinationReply {
                    path: utf8(resolve_extract_destination(&path, &target)),
                })
            }
            #[cfg(debug_assertions)]
            "__panic" => self.panic(request),
            _ => Err(Failure::request("there is no such operation".to_owned())),
        }
    }

    /// Do `work` while another thread tells the app how far it is.
    fn with_progress<T>(
        &self,
        work: impl FnOnce(&ProgressTracker) -> Result<T, RustyRarError>,
    ) -> Result<T, Failure> {
        // The tracker calls back from the threads that do the work, so it is only looked at here.
        let tracker = ProgressTracker::noop(self.op);
        let result = thread::scope(|scope| {
            // Dropped at the end of this scope, also by a panic, and that ends the thread. The scope
            // waits for it.
            let (_working, ended) = mpsc::channel::<()>();
            if let Some(on_progress) = self.callbacks.on_progress {
                let tracker = &tracker;
                let report = move || {
                    while ended.recv_timeout(EVENT_GAP) == Err(RecvTimeoutError::Timeout) {
                        self.send_event(on_progress, tracker);
                    }
                    self.send_event(on_progress, tracker);
                };
                let builder = thread::Builder::new().name(THREAD_NAME.to_owned());
                builder.spawn_scoped(scope, report)?;
            }
            work(&tracker)
        });
        result.map_err(|e| failure(&e))
    }

    fn send_event(
        &self,
        on_progress: unsafe extern "C" fn(*mut c_void, *const c_char),
        tracker: &ProgressTracker,
    ) {
        let mut event = tracker.snapshot();
        event.paused = self.cancel.is_paused();
        let json = serde_json::to_string(&event)
            .ok()
            .and_then(|json| CString::new(json).ok());
        if let Some(json) = json {
            // Safe: the string lives until the callback returns.
            unsafe { on_progress(self.callbacks.ctx, json.as_ptr()) };
        }
    }

    /// For the tests: panics at once, or with a request for `extract` where a worker asks about a
    /// conflict.
    #[cfg(debug_assertions)]
    fn panic(&self, request: &str) -> Result<String, Failure> {
        let ask = |_: &Path| -> ConflictChoice { panic!("asked for by a test") };
        if let Ok(opts) = parse(request) {
            self.with_progress(|tracker| {
                extract_archive_checked(&opts, 0, tracker, self.cancel, Some(&ask), None)
            })?;
        }
        panic!("asked for by a test");
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use rustyrar_core::{ArchiveFormat, ProgressEvent, SevenZAdvanced};
    use serde_json::{Value, json};

    /// The one example in the header that starts with `name`.
    fn example(name: &str) -> &'static str {
        let header = include_str!("../include/rustyrar.h");
        let start = format!(" *   {name}: ");
        let mut found = header
            .lines()
            .filter_map(|line| line.strip_prefix(start.as_str()));
        let example = found
            .next()
            .unwrap_or_else(|| panic!("no example for '{name}'"));
        assert!(found.next().is_none(), "{name}");
        example
    }

    /// What is written has the same fields as the example.
    fn assert_shape<T: Serialize + DeserializeOwned>(name: &str, json: Value) {
        let read: T =
            serde_json::from_value(json.clone()).unwrap_or_else(|e| panic!("{name}: {e}"));
        assert_eq!(serde_json::to_value(read).unwrap(), json, "{name}");
    }

    #[test]
    fn the_examples_in_the_header_are_right() {
        fn request<T: DeserializeOwned>(op: &str) {
            let parsed = parse::<T>(example(&format!("{op} request")));
            assert!(parsed.is_ok(), "{op}: {}", parsed.err().unwrap().message);
        }
        fn ok<T: Serialize + DeserializeOwned>(op: &str) {
            let name = format!("{op} reply");
            let mut json: Value = serde_json::from_str(example(&name)).unwrap();
            assert_shape::<T>(&name, json["ok"].take());
        }
        request::<ArchiveRequest>("list");
        ok::<ListReply>("list");
        request::<ExtractOptions>("extract");
        ok::<OperationSummary>("extract");
        request::<CreateOptions>("create");
        ok::<OperationSummary>("create");
        request::<ArchiveRequest>("test");
        ok::<TestSummary>("test");
        request::<EntryRequest>("extract_entry");
        ok::<ExtractedEntry>("extract_entry");
        request::<ChecksumRequest>("checksum");
        ok::<Vec<FileChecksums>>("checksum");
        request::<DefaultsRequest>("sevenz_defaults");
        ok::<SevenZAdvanced>("sevenz_defaults");
        request::<DestinationRequest>("destination");
        ok::<DestinationReply>("destination");
        let mut left: Value = serde_json::from_str(example("left files reply")).unwrap();
        assert_shape::<Vec<LeftFile>>("left files", left["error"]["leftFiles"].take());
        assert_shape::<ProgressEvent>("event", serde_json::from_str(example("event")).unwrap());
    }

    #[test]
    fn a_zip_bomb_is_noted() {
        let listing = ArchiveListing {
            archive_path: "/a.zip".into(),
            format: ArchiveFormat::Zip,
            format_label: "ZIP".to_owned(),
            archive_size: 1 << 20,
            volume_count: 1,
            total_uncompressed: 200 << 20,
            total_compressed: 1 << 20,
            entry_count: 0,
            folder_count: 0,
            has_encrypted_entries: false,
            entries: Vec::new(),
            sizes_incomplete: false,
            unsafe_entries: Vec::new(),
            unsafe_entry_count: 0,
            size_hint: None,
            name_encoding: None,
        };
        let zip_bomb_ratio = zip_bomb_ratio(&listing);
        let text = reply(ListReply {
            listing,
            zip_bomb_ratio,
        })
        .ok()
        .unwrap();
        let json: Value = serde_json::from_str(&text).unwrap();
        assert_eq!(
            (&json["ok"]["zipBombRatio"], &json["ok"]["format"]),
            (&json!(200), &json!("zip"))
        );
    }

    /// The disks of a Mac do not take such names, so this is tested without one.
    #[test]
    #[cfg(unix)]
    fn a_path_that_is_not_utf8_gets_the_replacement_character() {
        use std::os::unix::ffi::OsStrExt;
        let path = PathBuf::from(std::ffi::OsStr::from_bytes(b"/a/\xff.txt"));
        assert!(serde_json::to_string(&path).is_err());
        let entry = ExtractedEntry {
            path: utf8(path.clone()),
            skipped: Vec::new(),
        };
        let text = reply(entry).ok().unwrap();
        assert_eq!(
            text,
            "{\"ok\":{\"path\":\"/a/\u{fffd}.txt\",\"skipped\":[]}}"
        );

        unsafe extern "C" fn check(_: *mut c_void, path: *const c_char) -> i32 {
            let path = unsafe { CStr::from_ptr(path) };
            i32::from(path.to_str() == Ok("/a/\u{fffd}.txt"))
        }
        unsafe extern "C" fn check_too(ctx: *mut c_void, path: *const c_char) -> bool {
            unsafe { check(ctx, path) == 1 }
        }
        let ctx = std::ptr::null_mut();
        let callbacks = Callbacks {
            on_progress: None,
            on_conflict: None,
            on_replace: None,
            ctx,
        };
        assert_eq!(callbacks.ask(check, &path), ConflictChoice::KeepBoth);
        assert!(callbacks.may_replace(check_too, &path));
    }
}
