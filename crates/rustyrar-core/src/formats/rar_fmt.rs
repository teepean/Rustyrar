use std::any::Any;
use std::ffi::CString;
#[cfg(windows)]
use std::os::windows::ffi::OsStrExt;
use std::fs::{self, File};
use std::io::{self, BufWriter, Write};
use std::os::raw::{c_char, c_int, c_uint};
use std::panic::{AssertUnwindSafe, catch_unwind, resume_unwind};
use std::path::{Path, PathBuf};
use unrar::Archive;
use unrar_sys as sys;

use crate::extract_out::{EntryMeta, Extractor, OutFile};
use crate::formats::{
    build_listing_from_volumes, from_windows_time, make_entry, matches_selection,
};
use crate::model::{ArchiveFormat, ArchiveListing, PreviewContent, TestSummary};
use crate::preview::build_preview;
use crate::progress::{CancelToken, ProgressTracker};
use crate::security::normalize_archive_entry_path;
use crate::volume::{MultiVolumeReader, VolumeKind, VolumeSet, resolve_volume_set};
use crate::RustyRarError;

/// Prepare a filesystem path that UnRAR's native C engine can open directly.
///
/// - For single `.rar` or native multi-volume RAR sets (`.part1.rar`, `.part2.rar`, ... or `.rar` + `.r00`),
///   returns the resolved `first_volume` directly so UnRAR steps across all volumes automatically.
/// - For byte-split `.rar.001`, `.rar.002`, ... sets, reassembles the stream into a temporary `.rar`
///   file kept alive for the duration of the operation.
fn prepare_rar_source(
    path: &Path,
) -> Result<(VolumeSet, PathBuf, Option<PathBuf>), RustyRarError> {
    let vol_set = resolve_volume_set(path)?;
    if vol_set.kind == VolumeKind::NumberedSplit && vol_set.volumes.len() > 1 {
        let mut reader = MultiVolumeReader::open(&vol_set)?;
        let tmp_path = std::env::temp_dir().join(format!(
            "rustyrar-joined-{}-{}.rar",
            std::process::id(),
            std::time::SystemTime::now()
                .duration_since(std::time::UNIX_EPOCH)
                .map(|d| d.as_nanos())
                .unwrap_or(0)
        ));
        let mut out = BufWriter::with_capacity(1024 * 1024, File::create(&tmp_path)?);
        if let Err(e) = io::copy(&mut reader, &mut out).and_then(|_| out.flush()) {
            let _ = fs::remove_file(&tmp_path);
            return Err(RustyRarError::Io(e));
        }
        return Ok((vol_set, tmp_path.clone(), Some(tmp_path)));
    }
    let first = vol_set.first_volume.clone();
    Ok((vol_set, first, None))
}

struct TempCleanup(Option<PathBuf>);

impl Drop for TempCleanup {
    fn drop(&mut self) {
        if let Some(p) = self.0.take() {
            let _ = fs::remove_file(p);
        }
    }
}

pub fn list_rar(path: &Path, password: Option<&str>) -> Result<ArchiveListing, RustyRarError> {
    let (vol_set, effective_path, tmp) = prepare_rar_source(path)?;
    let _cleanup = TempCleanup(tmp);
    let open = match password {
        Some(pw) => Archive::with_password(&effective_path, pw).open_for_listing(),
        None => Archive::new(&effective_path).open_for_listing(),
    }
    .map_err(map_rar_error)?;

    let mut entries = Vec::new();
    let mut cursor = open;
    while let Some(header) = cursor.read_header().map_err(map_rar_error)? {
        let entry = header.entry();
        let raw_name = entry.filename.to_string_lossy().into_owned();
        if let Ok(norm) = normalize_archive_entry_path(&raw_name) {
            if !norm.is_empty() {
                let modified = format_dos_time(entry.file_time);
                entries.push(make_entry(
                    &norm,
                    entry.is_directory(),
                    entry.unpacked_size,
                    None,
                    modified,
                    entry.is_encrypted(),
                    Some("RAR".to_owned()),
                    Some(entry.file_crc),
                )?);
            }
        }
        cursor = header.skip().map_err(map_rar_error)?;
    }

    build_listing_from_volumes(&vol_set, ArchiveFormat::Rar, entries)
}

/// `RARHeaderDataEx` of the library, which packs its structs. `unrar_sys::HeaderDataEx` does not,
/// so on 64-bit systems all its fields after `file_attr` are in the wrong place. Dates and link
/// targets come from there, so with a wrong layout `rar_keeps_details` and
/// `rar_links_are_created_or_reported` in `tests/keep_intact.rs` fail.
#[repr(C, packed)]
struct RawHeader {
    archive_name: [c_char; 1024],
    archive_name_w: [sys::WCHAR; 1024],
    filename: [c_char; 1024],
    filename_w: [sys::WCHAR; 1024],
    flags: c_uint,
    pack_size: c_uint,
    pack_size_high: c_uint,
    unp_size: c_uint,
    unp_size_high: c_uint,
    host_os: c_uint,
    file_crc: c_uint,
    file_time: c_uint,
    unp_ver: c_uint,
    method: c_uint,
    file_attr: c_uint,
    comment_buffer: *mut c_char,
    comment_buffer_size: c_uint,
    comment_size: c_uint,
    comment_state: c_uint,
    dict_size: c_uint,
    hash_type: c_uint,
    hash: [c_char; 32],
    redir_type: c_uint,
    redir_name: *mut sys::WCHAR,
    redir_name_size: c_uint,
    dir_target: c_uint,
    mtime_low: c_uint,
    mtime_high: c_uint,
    ctime_low: c_uint,
    ctime_high: c_uint,
    atime_low: c_uint,
    atime_high: c_uint,
    archive_name_ex: *mut sys::WCHAR,
    archive_name_ex_size: c_uint,
    filename_ex: *mut sys::WCHAR,
    filename_ex_size: c_uint,
    reserved: [c_uint; 982],
}

/// Measured with the C struct. It depends only on the size of pointers and wide characters.
#[cfg(target_pointer_width = "64")]
const _: () = {
    let (mtime_low, size) = match size_of::<sys::WCHAR>() {
        2 => (6268, 10244),
        _ => (10364, 14340),
    };
    assert!(std::mem::offset_of!(RawHeader, mtime_low) == mtime_low);
    assert!(size_of::<RawHeader>() == size);
};

/// Header fields of one RAR entry, copied out of the C header struct.
struct RarEntryMeta {
    raw_name: String,
    is_dir: bool,
    details: EntryMeta,
    redirect: Option<Redirect>,
}

/// What an entry has instead of data. The numbers are those of the RAR 5 format.
struct Redirect {
    kind: c_uint,
    /// `None` if the library does not give it.
    target: Option<String>,
}

const UNIX_SYMLINK: c_uint = 1;
const WINDOWS_SYMLINK: c_uint = 2;
const WINDOWS_JUNCTION: c_uint = 3;
const HARD_LINK: c_uint = 4;

/// State that the UnRAR data callback fills while one entry is unpacked.
struct StreamSink<'a> {
    tracker: &'a ProgressTracker,
    cancel: &'a CancelToken,
    writer: Option<OutFile<'a>>,
    written: u64,
    failed: Option<io::Error>,
    /// A panic to continue once the library has returned.
    panicked: Option<Box<dyn Any + Send>>,
}

/// Called by UnRAR for every block of unpacked data. Returning -1 stops the operation.
extern "C" fn stream_callback(
    msg: sys::UINT,
    user: sys::LPARAM,
    p1: sys::LPARAM,
    p2: sys::LPARAM,
) -> c_int {
    if user == 0 {
        return 0;
    }
    // SAFETY: `user` is the live `StreamSink` passed to `process_entry`, and UnRAR calls this
    // callback on the same thread while that borrow is active.
    let sink = unsafe { &mut *(user as *mut StreamSink<'_>) };
    // A panic must not go through the C++ code.
    catch_unwind(AssertUnwindSafe(|| receive(sink, msg, p1, p2))).unwrap_or_else(|panic| {
        sink.panicked = Some(panic);
        -1
    })
}

fn receive(
    sink: &mut StreamSink<'_>,
    msg: sys::UINT,
    p1: sys::LPARAM,
    p2: sys::LPARAM,
) -> c_int {
    if sink.cancel.wait_if_paused().is_err() {
        return -1;
    }
    if msg == sys::UCM_CHANGEVOLUME || msg == sys::UCM_CHANGEVOLUMEW {
        // Stop promptly if the next volume is missing (`RAR_VOL_ASK`), otherwise allow switch.
        return if p2 == sys::RAR_VOL_ASK { -1 } else { 0 };
    }
    if msg != sys::UCM_PROCESSDATA {
        return 0;
    }
    let data = unsafe { std::slice::from_raw_parts(p1 as *const u8, p2 as usize) };
    match sink.writer.as_mut() {
        // The output file reports the progress itself.
        Some(out) => {
            if let Err(err) = out.write_all(data) {
                sink.failed = Some(err);
                return -1;
            }
        }
        None => sink.tracker.inc_bytes(data.len() as u64),
    }
    sink.written += data.len() as u64;
    0
}

/// Unpacks the entry that the last header call selected, and streams the data to the sink.
/// Test mode verifies the CRC and hands every block to the callback, so no buffer is built and the
/// library writes no file.
fn process_entry(handle: *const sys::Handle, sink: &mut StreamSink<'_>) -> Result<(), RustyRarError> {
    let user = sink as *mut StreamSink<'_> as sys::LPARAM;
    let code = unsafe {
        sys::RARSetCallback(handle, Some(stream_callback), user);
        #[cfg(windows)]
        let code = sys::RARProcessFileW(handle, sys::RAR_TEST, std::ptr::null(), std::ptr::null());
        #[cfg(not(windows))]
        let code = sys::RARProcessFile(handle, sys::RAR_TEST, std::ptr::null(), std::ptr::null());
        // Later calls can ask for the next volume, and `sink` is gone by then.
        sys::RARSetCallback(handle, None, 0);
        code
    };
    if let Some(panic) = sink.panicked.take() {
        resume_unwind(panic);
    }
    if let Some(err) = sink.failed.take() {
        return Err(RustyRarError::Io(err));
    }
    if sink.cancel.is_cancelled() {
        return Err(RustyRarError::Cancelled);
    }
    if code != sys::ERAR_SUCCESS {
        return Err(map_code(code));
    }
    Ok(())
}

/// Steps over the current entry without unpacking it.
fn skip_entry(handle: *const sys::Handle) -> Result<(), RustyRarError> {
    let code = unsafe {
        #[cfg(windows)]
        {
            sys::RARProcessFileW(handle, sys::RAR_SKIP, std::ptr::null(), std::ptr::null())
        }
        #[cfg(not(windows))]
        {
            sys::RARProcessFile(handle, sys::RAR_SKIP, std::ptr::null(), std::ptr::null())
        }
    };
    if code != sys::ERAR_SUCCESS {
        return Err(map_code(code));
    }
    Ok(())
}

/// Closes the archive handle when it goes out of scope, also on an early return.
struct RarHandle(*const sys::Handle);

impl Drop for RarHandle {
    fn drop(&mut self) {
        unsafe {
            sys::RARCloseArchive(self.0);
        }
    }
}

/// Opens the archive and calls `on_entry` for each header, in archive order.
fn walk_rar_archive(
    archive_path: &Path,
    password: Option<&str>,
    mut on_entry: impl FnMut(*const sys::Handle, &RarEntryMeta) -> Result<(), RustyRarError>,
) -> Result<(), RustyRarError> {
    #[cfg(windows)]
    let wide: Vec<u16> = archive_path
        .as_os_str()
        .encode_wide()
        .chain(std::iter::once(0))
        .collect();

    #[cfg(not(windows))]
    let c_path = CString::new(archive_path.to_string_lossy().as_bytes())
        .map_err(|_| RustyRarError::InvalidInput("archive path has a null byte".to_owned()))?;

    let mut open: sys::OpenArchiveDataEx = unsafe { std::mem::zeroed() };
    open.open_mode = sys::RAR_OM_EXTRACT;
    #[cfg(windows)]
    {
        open.archive_name_w = wide.as_ptr();
        open.archive_name = std::ptr::null();
    }
    #[cfg(not(windows))]
    {
        open.archive_name = c_path.as_ptr();
        open.archive_name_w = std::ptr::null();
    }

    let raw = unsafe { sys::RAROpenArchiveEx(&raw mut open) };
    if open.open_result != sys::ERAR_SUCCESS as u32 {
        return Err(map_code(open.open_result as c_int));
    }
    if raw.is_null() {
        return Err(RustyRarError::Rar("could not open the archive".to_owned()));
    }
    let handle = RarHandle(raw);

    let password = password.map(|pw| CString::new(pw).unwrap_or_default());
    if let Some(pw) = password.as_ref() {
        unsafe {
            sys::RARSetPassword(handle.0, pw.as_ptr());
        }
    }

    // Room for the longest link target that the library reads.
    let mut target = vec![0 as sys::WCHAR; 0x10000];
    loop {
        let mut header: RawHeader = unsafe { std::mem::zeroed() };
        header.redir_name = target.as_mut_ptr();
        header.redir_name_size = target.len() as c_uint;
        target[0] = 0;
        let code = unsafe { sys::RARReadHeaderEx(handle.0, (&raw mut header).cast_const().cast()) };
        if code == sys::ERAR_END_ARCHIVE {
            break;
        }
        if code != sys::ERAR_SUCCESS {
            return Err(map_code(code));
        }
        let meta = RarEntryMeta {
            raw_name: header_name(&header),
            is_dir: header.flags & sys::RHDF_DIRECTORY != 0,
            details: header_details(&header),
            redirect: (header.redir_type != 0).then(|| Redirect {
                kind: header.redir_type,
                target: link_target(&target, is_unix(&header)),
            }),
        };
        on_entry(handle.0, &meta)?;
    }
    Ok(())
}

/// The library also says Unix when it does not know the system.
fn is_unix(header: &RawHeader) -> bool {
    const HOST_UNIX: c_uint = 3;
    header.host_os == HOST_UNIX
}

fn header_details(header: &RawHeader) -> EntryMeta {
    // A real Unix mode always has a file type.
    const FILE_TYPE: c_uint = 0o170000;
    let modified = u64::from(header.mtime_low) | (u64::from(header.mtime_high) << 32);
    EntryMeta {
        mode: (is_unix(header) && header.file_attr & FILE_TYPE != 0).then_some(header.file_attr),
        // Zero means that the archive has no date.
        modified: (modified != 0).then(|| from_windows_time(modified)).flatten(),
    }
}

/// The text in `raw`, which ends with a zero. `None` if it is empty or not valid text.
fn link_target(raw: &[sys::WCHAR], from_unix: bool) -> Option<String> {
    let chars = raw.iter().take_while(|c| **c != 0);
    #[cfg(windows)]
    let target = String::from_utf16(&chars.copied().collect::<Vec<u16>>()).ok()?;
    #[cfg(not(windows))]
    let target = chars
        .map(|c| u32::try_from(*c).ok().and_then(char::from_u32))
        .collect::<Option<String>>()?;
    if target.is_empty() {
        return None;
    }
    Some(if from_unix { target } else { target.replace('\\', "/") })
}

/// Entry name from the header. Windows keeps the wide field, other systems the narrow one.
fn header_name(header: &RawHeader) -> String {
    #[cfg(windows)]
    {
        let name = header.filename_w;
        let raw: Vec<u16> = name
            .iter()
            .take_while(|c| **c != 0)
            .map(|c| *c as u16)
            .collect();
        String::from_utf16_lossy(&raw)
    }
    #[cfg(not(windows))]
    {
        let bytes: Vec<u8> = header
            .filename
            .iter()
            .take_while(|c| **c != 0)
            .map(|c| *c as u8)
            .collect();
        String::from_utf8_lossy(&bytes).into_owned()
    }
}

pub fn extract_rar(
    archive_path: &Path,
    password: Option<&str>,
    selected: &[String],
    ex: &Extractor<'_>,
) -> Result<(), RustyRarError> {
    let (_vol_set, effective_path, tmp) = prepare_rar_source(archive_path)?;
    let _cleanup = TempCleanup(tmp);

    // Header-only pass for the totals. It reads no file data, so it is cheap.
    if let Ok(listing) = list_rar(&effective_path, password) {
        ex.tracker.set_totals(listing.entry_count as u64, listing.total_uncompressed);
    }

    walk_rar_archive(&effective_path, password, |handle, meta| {
        ex.cancel.check()?;
        let norm = normalize_archive_entry_path(&meta.raw_name)?;
        if norm.is_empty() || !matches_selection(&norm, selected) {
            return skip_entry(handle);
        }
        if let Some(redirect) = &meta.redirect {
            add_redirect(ex, &meta.raw_name, redirect)?;
            return skip_entry(handle);
        }
        if meta.is_dir {
            ex.dir(&meta.raw_name, meta.details)?;
            return skip_entry(handle);
        }
        let Some(out) = ex.file(&meta.raw_name, meta.details)? else {
            return skip_entry(handle);
        };
        let mut sink = StreamSink {
            tracker: ex.tracker,
            cancel: ex.cancel,
            writer: Some(out),
            written: 0,
            failed: None,
            panicked: None,
        };
        process_entry(handle, &mut sink)?;
        sink.writer.map_or(Ok(()), OutFile::commit)
    })
}

/// Links are made by the output layer, never by the library, which would not check them.
fn add_redirect(
    ex: &Extractor<'_>,
    raw_name: &str,
    redirect: &Redirect,
) -> Result<(), RustyRarError> {
    let Some(target) = &redirect.target else {
        return ex.skip(raw_name, "a link whose target cannot be read");
    };
    match redirect.kind {
        UNIX_SYMLINK | WINDOWS_SYMLINK | WINDOWS_JUNCTION => ex.symlink(raw_name, target),
        HARD_LINK => ex.hardlink(raw_name, target),
        _ => ex.skip(raw_name, &format!("stored only as a reference to '{target}'")),
    }
}

pub fn test_rar(
    archive_path: &Path,
    password: Option<&str>,
    tracker: &ProgressTracker,
    cancel: &CancelToken,
) -> Result<TestSummary, RustyRarError> {
    cancel.check()?;
    let (vol_set, effective_path, tmp) = prepare_rar_source(archive_path)?;
    let _cleanup = TempCleanup(tmp);

    // Header-only pass, so the bar has a total to work with.
    if let Ok(listing) = list_rar(&effective_path, password) {
        tracker.set_totals(listing.entry_count as u64, listing.total_uncompressed);
    }

    let mut tested = 0u64;
    let mut bytes = 0u64;

    walk_rar_archive(&effective_path, password, |handle, meta| {
        cancel.check()?;
        let norm = normalize_archive_entry_path(&meta.raw_name)?;
        tracker.set_current_file(&norm);
        if meta.is_dir {
            return skip_entry(handle);
        }
        let mut sink = StreamSink {
            tracker,
            cancel,
            writer: None,
            written: 0,
            failed: None,
            panicked: None,
        };
        process_entry(handle, &mut sink)?;
        bytes = bytes.saturating_add(sink.written);
        tested += 1;
        tracker.inc_files(1);
        Ok(())
    })?;

    tracker.finish();
    Ok(TestSummary {
        archive_path: vol_set.first_volume,
        format: ArchiveFormat::Rar,
        files_tested: tested,
        bytes_verified: bytes,
        elapsed_ms: tracker.elapsed().as_millis() as u64,
        ok: true,
    })
}

pub fn preview_rar(
    archive_path: &Path,
    entry_path: &str,
    password: Option<&str>,
) -> Result<PreviewContent, RustyRarError> {
    let target_norm = normalize_archive_entry_path(entry_path)?;
    let (_vol_set, effective_path, tmp) = prepare_rar_source(archive_path)?;
    let _cleanup = TempCleanup(tmp);
    let mut cursor = match password {
        Some(pw) => Archive::with_password(&effective_path, pw).open_for_processing(),
        None => Archive::new(&effective_path).open_for_processing(),
    }
    .map_err(map_rar_error)?;

    while let Some(header) = cursor.read_header().map_err(map_rar_error)? {
        let entry = header.entry();
        let raw_name = entry.filename.to_string_lossy().into_owned();
        let is_dir = entry.is_directory();
        let total = entry.unpacked_size;
        if let Ok(norm) = normalize_archive_entry_path(&raw_name) {
            if norm == target_norm && !is_dir {
                if entry.is_encrypted() && password.is_none() {
                    return Err(RustyRarError::PasswordRequired);
                }
                let (data, _) = header.read().map_err(map_rar_error)?;
                return Ok(build_preview(&norm, &data, total));
            }
        }
        cursor = header.skip().map_err(map_rar_error)?;
    }

    Err(RustyRarError::EntryNotFound(entry_path.to_owned()))
}

/// UnRAR reports the time in MS-DOS format (local time), not as Unix seconds.
fn format_dos_time(dos: u32) -> Option<String> {
    let date = chrono::NaiveDate::from_ymd_opt(
        1980 + (dos >> 25) as i32,
        (dos >> 21) & 0x0F,
        (dos >> 16) & 0x1F,
    )?;
    let time = date.and_hms_opt((dos >> 11) & 0x1F, (dos >> 5) & 0x3F, (dos & 0x1F) * 2)?;
    Some(time.format("%Y-%m-%d %H:%M:%S").to_string())
}

/// Turns an UnRAR result code into our error type.
fn map_code(code: c_int) -> RustyRarError {
    match code {
        sys::ERAR_MISSING_PASSWORD => RustyRarError::PasswordRequired,
        sys::ERAR_BAD_PASSWORD => RustyRarError::InvalidPassword,
        sys::ERAR_BAD_DATA => {
            RustyRarError::Rar("RAR data is damaged, or the password is wrong".to_owned())
        }
        sys::ERAR_BAD_ARCHIVE => RustyRarError::Rar("not a valid RAR archive".to_owned()),
        sys::ERAR_EOPEN => RustyRarError::Rar("cannot open the archive file".to_owned()),
        sys::ERAR_ECREATE => RustyRarError::Rar("cannot create the output file".to_owned()),
        sys::ERAR_EWRITE => RustyRarError::Rar("cannot write the output file".to_owned()),
        other => RustyRarError::Rar(format!("UnRAR error code {other}")),
    }
}

fn map_rar_error(err: unrar::error::UnrarError) -> RustyRarError {
    use unrar::error::Code;
    match err.code {
        Code::MissingPassword => RustyRarError::PasswordRequired,
        Code::BadPassword => RustyRarError::InvalidPassword,
        _ => RustyRarError::Rar(err.to_string()),
    }
}

#[cfg(test)]
mod tests {
    use super::format_dos_time;

    #[test]
    fn dos_time_is_decoded() {
        let dos = (46 << 25) | (12 << 21) | (23 << 16) | (14 << 11) | (45 << 5) | 15;
        assert_eq!(format_dos_time(dos).as_deref(), Some("2026-12-23 14:45:30"));
        assert_eq!(format_dos_time(0), None);
    }
}
