use std::any::Any;
use std::cell::{Cell, RefCell, UnsafeCell};
use std::collections::{BTreeMap, HashMap};
use std::ffi::CString;
#[cfg(not(windows))]
use std::ffi::{CStr, OsStr};
#[cfg(not(windows))]
use std::os::unix::ffi::OsStrExt;
#[cfg(windows)]
use std::os::windows::ffi::{OsStrExt, OsStringExt};
use std::fs::File;
use std::io::{self, BufReader, BufWriter, Read, Seek, SeekFrom, Write};
use std::os::raw::{c_char, c_int, c_uint};
use std::panic::{AssertUnwindSafe, catch_unwind, resume_unwind};
use std::path::{Path, PathBuf};
use tempfile::TempPath;
use unrar::Archive;
use unrar_sys as sys;

use crate::extract_out::{EntryMeta, Extractor, OutFile};
use crate::formats::{
    Cancellable, Listed, MAX_REFUSALS, PASSWORD_CHECK_LEN, archive_note, entry_refused, refusal,
    from_io, from_windows_time, make_entry, matches_selection,
    rar_end::{TOO_EARLY, ends_too_early},
};
use crate::model::{ArchiveFormat, ArchiveListing, LinkKind, PreviewContent, TestSummary};
use crate::preview::{MAX_PASSWORD_CHECK_BYTES, build_preview};
use crate::progress::{CancelToken, ProgressPhase, ProgressTracker, TrackedReader};
use crate::security::normalize_archive_entry_path;
use crate::volume::{MultiVolumeReader, VolumeKind, VolumeSet, resolve_volume_set};
use crate::RustyRarError;

// UnRAR calls functions of this library, but `unrar_sys` does not name it. A program that gets it from
// nowhere else, such as the tests of this crate, could not be linked.
#[cfg(windows)]
#[link(name = "advapi32")]
unsafe extern "system" {}

/// An archive as UnRAR can open it.
struct Source {
    volumes: VolumeSet,
    /// What the library opens. It finds the other volumes itself.
    path: PathBuf,
    /// Everything that it reads, in order.
    files: Vec<PathBuf>,
    /// What it has opened the last time, also if that has failed.
    opened: RefCell<Vec<PathBuf>>,
    /// Kept until the end of the operation.
    _joined: Option<TempPath>,
}

impl Source {
    /// Find the volumes. Pieces of an archive that was only cut up (`.rar.001`) are joined to a
    /// temporary file.
    fn open(
        path: &Path,
        password: Option<&str>,
        cancel: &CancelToken,
    ) -> Result<Self, RustyRarError> {
        // The `unrar` crate would panic, and its message has the password in it.
        c_password(password)?;
        let volumes = resolve_volume_set(path)?;
        if volumes.kind == VolumeKind::NumberedSplit && volumes.volumes.len() > 1 {
            let mut reader = Cancellable::new(MultiVolumeReader::open(&volumes)?, cancel);
            let file = tempfile::Builder::new()
                .prefix("rustyrar-joined-")
                .suffix(".rar")
                .tempfile()?;
            let (file, joined) = file.into_parts();
            let mut out = BufWriter::with_capacity(1024 * 1024, file);
            io::copy(&mut reader, &mut out).and_then(|_| out.flush()).map_err(from_io)?;
            let path = joined.to_path_buf();
            let files = vec![path.clone()];
            let opened = RefCell::default();
            return Ok(Self { volumes, files, opened, path, _joined: Some(joined) });
        }
        let path = volumes.first_volume.clone();
        let files = volumes.volumes.clone();
        Ok(Self { files, volumes, opened: RefCell::default(), path, _joined: None })
    }

    /// Read again what the library has read, to find out whether the disk has failed: it takes a
    /// file that cannot be read for one that is cut off there. Reads `len` bytes, or to the end of
    /// the last volume, from the byte `start` of a volume.
    fn check_disk(
        &self,
        volume: usize,
        start: u64,
        len: Option<u64>,
        cancel: &CancelToken,
    ) -> Result<(), RustyRarError> {
        let tracker = ProgressTracker::noop("read");
        let (mut start, mut left) = (start, len.unwrap_or(u64::MAX));
        for path in self.files.iter().skip(volume) {
            let mut file = File::open(path)?;
            file.seek(SeekFrom::Start(start.min(file.metadata()?.len())))?;
            start = 0;
            let reader = TrackedReader::new(file.take(left), &tracker, cancel);
            left -= io::copy(&mut BufReader::with_capacity(1024 * 1024, reader), &mut io::sink())?;
            if left == 0 {
                break;
            }
        }
        Ok(())
    }
}

/// The library wants a zero at the end, so there can be none in the password.
fn c_password(password: Option<&str>) -> Result<Option<CString>, RustyRarError> {
    password.map(CString::new).transpose().map_err(|_| {
        RustyRarError::InvalidInput("the password for a RAR cannot have a zero byte".to_owned())
    })
}

pub fn list_rar(
    path: &Path,
    password: Option<&str>,
    cancel: &CancelToken,
) -> Result<ArchiveListing, RustyRarError> {
    /// What the library gives if the archive does not tell the size of an entry.
    const UNKNOWN_SIZE: u64 = 0x7fff_ffff_7fff_ffff;

    cancel.check()?;
    let source = Source::open(path, password, cancel)?;
    let mut listed = Listed::default();
    walk_rar_archive(&source, password, sys::RAR_OM_LIST, cancel, |handle, meta| {
        cancel.check()?;
        if let Some(norm) = listed.path(&meta.raw_name) {
            let entry = make_entry(
                &norm,
                meta.is_dir,
                meta.size,
                None,
                format_dos_time(meta.dos_time),
                meta.encrypted,
                Some("RAR".to_owned()),
                Some(meta.crc),
            )?;
            let link = meta.redirect.as_ref().and_then(|redirect| {
                let kind = match redirect.kind {
                    UNIX_SYMLINK | WINDOWS_SYMLINK | WINDOWS_JUNCTION => LinkKind::Symbolic,
                    HARD_LINK => LinkKind::Hard,
                    _ => return None,
                };
                Some((kind, redirect.target.clone()))
            });
            listed.push(entry, meta.size == UNKNOWN_SIZE, link);
        }
        skip_entry(handle).map(|()| true)
    })?;
    listed.finish(&source.volumes, ArchiveFormat::Rar)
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
    size: u64,
    encrypted: bool,
    has_checksum: bool,
    /// The rest of an entry that starts in an earlier volume, and was given there already.
    is_rest: bool,
    /// Continues in the next volume.
    goes_on: bool,
    /// The version of RAR that can unpack it, such as 29 for the older format and 50 for RAR 5.
    version: c_uint,
    /// The size of the dictionary in KB.
    dictionary: c_uint,
    /// `ROADF_*`, about the whole archive.
    archive_flags: c_uint,
    dos_time: c_uint,
    crc: c_uint,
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

/// The largest dictionary that the library accepts, in KB.
const MAX_DICTIONARY: c_uint = 4 << 20;
/// The result code for a larger one, which the bindings do not have.
const ERAR_LARGE_DICT: c_int = 25;

/// What the library makes of an unknown version of RAR 5.
const VER_UNKNOWN: c_uint = 9999;

/// State that the UnRAR data callback fills while one entry is unpacked.
struct StreamSink<'a> {
    tracker: &'a ProgressTracker,
    cancel: &'a CancelToken,
    writer: Option<OutFile<'a>>,
    written: u64,
    /// Where to count what the library unpacks, in a solid archive.
    position: Option<&'a Position<'a>>,
    failed: Option<io::Error>,
    /// The volumes that the library has opened meanwhile.
    opened: Vec<PathBuf>,
    /// A panic to continue once the library has returned.
    panicked: Option<Box<dyn Any + Send>>,
}

impl<'a> StreamSink<'a> {
    /// Without a writer the data goes nowhere, and `tracker` counts it.
    fn new(
        tracker: &'a ProgressTracker,
        cancel: &'a CancelToken,
        writer: Option<OutFile<'a>>,
    ) -> Self {
        Self {
            tracker,
            cancel,
            writer,
            written: 0,
            position: None,
            failed: None,
            opened: Vec::new(),
            panicked: None,
        }
    }
}

/// How far the library is in a solid archive. It has to unpack all of it, whatever is selected.
struct Position<'a> {
    tracker: &'a ProgressTracker,
    done: Cell<u64>,
    size: u64,
}

impl Position<'_> {
    fn advance(&self, bytes: u64) {
        self.done.set(self.done.get().saturating_add(bytes));
        self.tracker.set_archive_position(self.done.get(), self.size);
    }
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
        // SAFETY: these are the message and the values that UnRAR has given.
        return unsafe { change_volume(&mut sink.opened, msg, p1, p2) };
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
    if let Some(position) = sink.position {
        position.advance(data.len() as u64);
    }
    0
}

/// Called by UnRAR between the entries, where it can go on with the next volume too.
extern "C" fn volume_callback(
    msg: sys::UINT,
    user: sys::LPARAM,
    p1: sys::LPARAM,
    p2: sys::LPARAM,
) -> c_int {
    if msg != sys::UCM_CHANGEVOLUME && msg != sys::UCM_CHANGEVOLUMEW {
        return 0;
    }
    // SAFETY: `user` is the `Opened` of the `RarHandle` that is in use, and nothing else uses it
    // during a call of the library.
    let opened = unsafe { &mut *(user as *mut Opened) };
    // To skip an entry, the library goes through all volumes that have a part of it.
    if opened.cancel.check().is_err() {
        return -1;
    }
    // SAFETY: the values come from UnRAR.
    unsafe { change_volume(&mut opened.volumes, msg, p1, p2) }
}

/// Stop promptly if the next volume is missing (`RAR_VOL_ASK`), otherwise note which one was opened.
///
/// # Safety
/// `name` must be what UnRAR gives with the message `msg`, which must be one about volumes.
unsafe fn change_volume(
    opened: &mut Vec<PathBuf>,
    msg: sys::UINT,
    name: sys::LPARAM,
    kind: sys::LPARAM,
) -> c_int {
    if kind == sys::RAR_VOL_ASK {
        return -1;
    }
    // Both messages come for each volume, with the name in wide or in narrow characters.
    #[cfg(windows)]
    if msg == sys::UCM_CHANGEVOLUMEW {
        let name = name as *const sys::WCHAR;
        // SAFETY: the name ends with a zero.
        let name = unsafe {
            let len = (0..).take_while(|i| *name.add(*i) != 0).count();
            std::slice::from_raw_parts(name, len)
        };
        opened.push(std::ffi::OsString::from_wide(name).into());
    }
    #[cfg(not(windows))]
    if msg == sys::UCM_CHANGEVOLUME {
        // SAFETY: the name ends with a zero.
        let name = unsafe { CStr::from_ptr(name as *const c_char) };
        opened.push(OsStr::from_bytes(name.to_bytes()).into());
    }
    0
}

/// Unpacks the entry that the last header call selected, and streams the data to the sink.
/// Test mode verifies the CRC and hands every block to the callback, so no buffer is built and the
/// library writes no file.
///
/// The older format cannot tell a wrong password from damage, so that is `InvalidPassword` too.
fn process_entry(
    handle: &RarHandle,
    meta: &RarEntryMeta,
    sink: &mut StreamSink<'_>,
) -> Result<(), RustyRarError> {
    match unpack_entry(handle, sink)? {
        sys::ERAR_SUCCESS => Ok(()),
        sys::ERAR_BAD_DATA if is_old_locked(meta) => Err(RustyRarError::InvalidPassword),
        code => Err(unpack_error(code, meta)),
    }
}

/// Whether an entry is encrypted, and the format does not store whether the password is right.
fn is_old_locked(meta: &RarEntryMeta) -> bool {
    meta.encrypted && meta.version < 50
}

/// The older format never got a version after 29, which the library knows, and 36. Other numbers come
/// from a header that is damaged or cut off, and then the archive needs no newer program.
fn unpack_error(code: c_int, meta: &RarEntryMeta) -> RustyRarError {
    let is_plausible = matches!(meta.version, 36 | 50 | 70 | VER_UNKNOWN);
    match code {
        sys::ERAR_UNKNOWN_FORMAT if !is_plausible => map_code(sys::ERAR_BAD_DATA),
        code => map_code(code),
    }
}

/// Like `process_entry`, but gives the result code of the library.
fn unpack_entry(
    handle: &RarHandle,
    sink: &mut StreamSink<'_>,
) -> Result<c_int, RustyRarError> {
    let user = sink as *mut StreamSink<'_> as sys::LPARAM;
    let code = unsafe {
        sys::RARSetCallback(handle.raw, Some(stream_callback), user);
        #[cfg(windows)]
        let code = sys::RARProcessFileW(handle.raw, sys::RAR_TEST, std::ptr::null(), std::ptr::null());
        #[cfg(not(windows))]
        let code = sys::RARProcessFile(handle.raw, sys::RAR_TEST, std::ptr::null(), std::ptr::null());
        // `sink` is gone when later calls go to the next volume.
        handle.note_volumes();
        code
    };
    handle.add_volumes(&mut sink.opened);
    if let Some(panic) = sink.panicked.take() {
        resume_unwind(panic);
    }
    if let Some(err) = sink.failed.take() {
        return Err(RustyRarError::Io(err));
    }
    if sink.cancel.is_cancelled() {
        return Err(RustyRarError::Cancelled);
    }
    Ok(code)
}

/// Steps over the current entry without unpacking it.
fn skip_entry(handle: &RarHandle) -> Result<(), RustyRarError> {
    let code = unsafe {
        #[cfg(windows)]
        {
            sys::RARProcessFileW(handle.raw, sys::RAR_SKIP, std::ptr::null(), std::ptr::null())
        }
        #[cfg(not(windows))]
        {
            sys::RARProcessFile(handle.raw, sys::RAR_SKIP, std::ptr::null(), std::ptr::null())
        }
    };
    if code != sys::ERAR_SUCCESS {
        return Err(map_code(code));
    }
    Ok(())
}

/// What the library works with between the entries.
struct Opened {
    /// The volumes that it has opened, in order.
    volumes: Vec<PathBuf>,
    cancel: CancelToken,
}

/// Closes the archive handle when it goes out of scope, also on an early return.
struct RarHandle {
    raw: *const sys::Handle,
    /// On the heap, as the library has a pointer to it, and in a cell, as it writes there during
    /// its calls.
    opened: Box<UnsafeCell<Opened>>,
}

impl RarHandle {
    fn new(raw: *const sys::Handle, first: &Path, cancel: &CancelToken) -> Self {
        let opened = Opened { volumes: vec![first.to_owned()], cancel: cancel.clone() };
        let handle = Self { raw, opened: Box::new(UnsafeCell::new(opened)) };
        handle.note_volumes();
        handle
    }

    /// Let the library add the volumes that it opens to the list.
    fn note_volumes(&self) {
        let list = self.opened.get() as sys::LPARAM;
        // SAFETY: it lives longer than the open archive.
        unsafe { sys::RARSetCallback(self.raw, Some(volume_callback), list) }
    }

    fn add_volumes(&self, opened: &mut Vec<PathBuf>) {
        // SAFETY: the library uses the list only during its calls, and this is no such call.
        unsafe { (*self.opened.get()).volumes.append(opened) }
    }

    fn take_volumes(&mut self) -> Vec<PathBuf> {
        std::mem::take(&mut self.opened.get_mut().volumes)
    }
}

impl Drop for RarHandle {
    fn drop(&mut self) {
        unsafe {
            sys::RARCloseArchive(self.raw);
        }
    }
}

/// Opens the archive and calls `on_entry` for each header, in archive order, until it returns
/// `false`. With the mode `RAR_OM_LIST` entries can only be skipped, but that never unpacks them,
/// as `RAR_OM_EXTRACT` does in a solid archive. `RAR_OM_LIST_INCSPLIT` is the same, but also gives
/// the later parts of an entry in several volumes.
///
/// Returns the volumes that the library has opened. It knows more names than `resolve_volume_set`.
///
/// Before the archive is called damaged, or its end is believed, this makes sure that the disk has
/// not failed.
fn walk_rar_archive(
    source: &Source,
    password: Option<&str>,
    mode: c_uint,
    cancel: &CancelToken,
    on_entry: impl FnMut(&RarHandle, &RarEntryMeta) -> Result<bool, RustyRarError>,
) -> Result<Vec<PathBuf>, RustyRarError> {
    let mut place = Place::default();
    let result = walk_entries(source, password, mode, &mut place, cancel, on_entry);
    // The headers of the entries, and other blocks between them. Their sizes are not known.
    let headers = (4 << 20) + 1024 * place.entries;
    let (start, len) = match (&result, place.in_entry) {
        // It can go on in other volumes.
        (Err(RustyRarError::Damaged(_)), true) => (place.start, None),
        // Only the older format has to unpack an entry to see that. Mostly it is just a wrong
        // password, so no more is read than what the library has read.
        (Err(RustyRarError::InvalidPassword), true) if place.version < 50 => {
            (place.start, Some(place.packed.saturating_add(headers)))
        }
        (Err(RustyRarError::Damaged(_) | RustyRarError::InvalidPassword), false) | (Ok(_), false) => {
            (place.start.saturating_add(place.packed), Some(headers))
        }
        _ => return result,
    };
    source.check_disk(place.volume, start, len, cancel)?;
    result
}

/// Where the library is in the archive, as far as the headers tell. It can be a bit further.
#[derive(Default)]
struct Place {
    /// Index of the volume.
    volume: usize,
    /// Where the last entry starts in the volume, without the headers before it.
    start: u64,
    /// The size of its data in the volume.
    packed: u64,
    entries: u64,
    version: c_uint,
    /// Whether the last entry is being read, and not the header after it.
    in_entry: bool,
}

impl Place {
    fn enter(&mut self, source: &Source, header: &RawHeader) {
        let name = c_text(&{ header.archive_name });
        let name = Path::new(&name).file_name();
        let volume = source.files.iter().position(|path| path.file_name() == name);
        let volume = volume.unwrap_or(self.volume);
        self.start = match volume == self.volume {
            true => self.start.saturating_add(self.packed),
            false => 0,
        };
        self.volume = volume;
        self.packed = u64::from(header.pack_size) | (u64::from(header.pack_size_high) << 32);
        self.entries += 1;
        self.version = header.unp_ver;
        self.in_entry = true;
    }
}

fn walk_entries(
    source: &Source,
    password: Option<&str>,
    mode: c_uint,
    place: &mut Place,
    cancel: &CancelToken,
    on_entry: impl FnMut(&RarHandle, &RarEntryMeta) -> Result<bool, RustyRarError>,
) -> Result<Vec<PathBuf>, RustyRarError> {
    let archive_path = source.path.as_path();
    let password = c_password(password)?;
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
    open.open_mode = mode;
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
    // A file that is no archive gives an error and a handle.
    let handle = (!raw.is_null()).then(|| RarHandle::new(raw, archive_path, cancel));
    if open.open_result != sys::ERAR_SUCCESS as u32 {
        return Err(map_code(open.open_result as c_int));
    }
    let Some(mut handle) = handle else {
        return Err(RustyRarError::Rar("could not open the archive".to_owned()));
    };

    if let Some(pw) = password.as_ref() {
        unsafe {
            sys::RARSetPassword(handle.raw, pw.as_ptr());
        }
    }

    let result = read_entries(source, &handle, open.flags, password.is_some(), place, on_entry);
    let volumes = handle.take_volumes();
    source.opened.borrow_mut().clone_from(&volumes);
    result.map(|()| volumes)
}

/// `flags` are those of the archive.
fn read_entries(
    source: &Source,
    handle: &RarHandle,
    flags: c_uint,
    has_password: bool,
    place: &mut Place,
    mut on_entry: impl FnMut(&RarHandle, &RarEntryMeta) -> Result<bool, RustyRarError>,
) -> Result<(), RustyRarError> {
    // Room for the longest link target that the library reads.
    let mut target = vec![0 as sys::WCHAR; 0x10000];
    let locked = has_password && flags & sys::ROADF_ENCHEADERS != 0;
    let mut is_first = true;
    loop {
        let mut header: RawHeader = unsafe { std::mem::zeroed() };
        header.redir_name = target.as_mut_ptr();
        header.redir_name_size = target.len() as c_uint;
        target[0] = 0;
        let code = unsafe { sys::RARReadHeaderEx(handle.raw, (&raw mut header).cast_const().cast()) };
        // In the older format, a wrong password can also turn the first header into one that the
        // library accepts without a checksum. Then the archive looks empty.
        let is_empty = code == sys::ERAR_END_ARCHIVE && is_first;
        if locked && (code == sys::ERAR_BAD_DATA || is_empty) {
            return Err(bad_locked_header(is_first));
        }
        if code == sys::ERAR_END_ARCHIVE {
            break;
        }
        is_first = false;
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
            size: u64::from(header.unp_size) | (u64::from(header.unp_size_high) << 32),
            encrypted: header.flags & sys::RHDF_ENCRYPTED != 0,
            has_checksum: header.hash_type != sys::RAR_HASH_NONE,
            is_rest: header.flags & sys::RHDF_SPLITBEFORE != 0,
            goes_on: header.flags & sys::RHDF_SPLITAFTER != 0,
            version: header.unp_ver,
            dictionary: header.dict_size,
            archive_flags: flags,
            dos_time: header.file_time,
            crc: header.file_crc,
        };
        place.enter(source, &header);
        if !on_entry(handle, &meta)? {
            break;
        }
        place.in_entry = false;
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
    // On Windows, the library has already turned every `/` into `\`.
    Some(if from_unix && !cfg!(windows) { target } else { target.replace('\\', "/") })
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
        c_text(&{ header.filename })
    }
}

/// The text in `raw`, which ends with a zero.
fn c_text(raw: &[c_char]) -> String {
    let bytes: Vec<u8> = raw.iter().take_while(|c| **c != 0).map(|c| *c as u8).collect();
    String::from_utf8_lossy(&bytes).into_owned()
}

pub fn extract_rar(
    archive_path: &Path,
    password: Option<&str>,
    selected: &[String],
    ex: &Extractor<'_>,
) -> Result<(), RustyRarError> {
    let source = Source::open(archive_path, password, ex.cancel)?;

    // Header-only pass for the totals. It reads no file data, so it is cheap.
    let (mut files, mut bytes, mut all_bytes) = (0, 0u64, 0u64);
    let (mut solid, mut encrypted) = (false, false);
    let mut not_found: Vec<&String> = selected.iter().collect();
    let counted = walk_rar_archive(&source, password, sys::RAR_OM_LIST, ex.cancel, |handle, meta| {
        ex.cancel.check()?;
        solid = meta.archive_flags & sys::ROADF_SOLID != 0;
        encrypted |= meta.encrypted;
        // The size of a link is not that of data in the archive.
        let size = if meta.is_dir || meta.redirect.is_some() { 0 } else { meta.size };
        all_bytes = all_bytes.saturating_add(size);
        let norm = normalize_archive_entry_path(&meta.raw_name).unwrap_or_default();
        let is_wanted = !norm.is_empty() && matches_selection(&norm, selected);
        if is_wanted {
            not_found.retain(|chosen| !matches_selection(&norm, std::slice::from_ref(*chosen)));
        }
        if is_wanted && !meta.is_dir {
            files += 1;
            bytes = bytes.saturating_add(size);
        }
        skip_entry(handle).map(|()| true)
    });
    // The library finds more volumes than `resolve_volume_set`.
    ex.add_volumes(&source.opened.borrow());
    if counted.is_ok() {
        ex.tracker.set_totals(files, bytes);
    }
    // How much content of selected entries has shown that the password is right.
    let mut verified = 0;
    if counted.is_err() || encrypted {
        verified = check_password(&source, password, selected, ex.tracker, ex.cancel)?;
    }
    let verified = Cell::new(verified);
    let refused = |e| match e {
        RustyRarError::InvalidPassword => refusal("RAR", verified.get()),
        e => e,
    };
    // If the headers cannot be read to the end, the extraction fails too.
    let is_cut = match &counted {
        Ok(volumes) => ends_too_early(volumes, ex.cancel)?,
        Err(_) => false,
    };
    if is_cut && !not_found.is_empty() {
        return Err(RustyRarError::Damaged(TOO_EARLY.to_owned()));
    }

    let position = Position { tracker: ex.tracker, done: Cell::new(0), size: all_bytes };
    let position = solid.then_some(&position);
    let not_counted = ProgressTracker::noop("skip");
    // In a solid archive, skipping would unpack an entry too, but without a way to cancel.
    let pass_over = |handle: &RarHandle, meta: &RarEntryMeta| {
        if !solid || meta.is_dir || meta.is_rest {
            return skip_entry(handle).map(|()| true);
        }
        let mut sink = StreamSink::new(&not_counted, ex.cancel, None);
        sink.position = position;
        process_entry(handle, meta, &mut sink).map_err(refused).map(|()| true)
    };
    walk_rar_archive(&source, password, sys::RAR_OM_EXTRACT, ex.cancel, |handle, meta| {
        ex.cancel.check()?;
        let norm = normalize_archive_entry_path(&meta.raw_name)?;
        if norm.is_empty() || !matches_selection(&norm, selected) {
            return pass_over(handle, meta);
        }
        if let Some(redirect) = &meta.redirect {
            add_redirect(ex, &meta.raw_name, redirect)?;
            return pass_over(handle, meta);
        }
        if meta.is_dir {
            ex.dir(&meta.raw_name, meta.details)?;
            return pass_over(handle, meta);
        }
        let Some(out) = ex.file(&meta.raw_name, meta.details)? else {
            return pass_over(handle, meta);
        };
        let mut sink = StreamSink::new(ex.tracker, ex.cancel, Some(out));
        sink.position = position;
        process_entry(handle, meta, &mut sink).map_err(refused)?;
        if meta.encrypted && meta.has_checksum {
            verified.set(verified.get().saturating_add(sink.written));
        }
        sink.writer.map_or(Ok(()), OutFile::commit)?;
        Ok(true)
    })?;
    if solid {
        // The sizes in the headers can be wrong.
        ex.tracker.set_archive_position(1, 1);
    }
    if is_cut {
        // Each file was compared with its own checksum, so they are fine.
        ex.add_notes(vec![archive_note(archive_path, TOO_EARLY)]);
    }
    Ok(())
}

/// An encrypted entry, as its header describes it.
struct Locked {
    index: usize,
    /// How much a checksum covers, as the header says.
    size: u64,
    /// Whether it was asked for, and is not only read because the archive is solid.
    is_wanted: bool,
    /// Whether the library compares the content with a checksum.
    is_checked: bool,
    /// Whether it has content that would be written.
    is_written: bool,
}

/// How many bytes have matched their checksums, in all entries that were read and in selected ones.
#[derive(Debug, Default)]
struct Proof {
    all: u64,
    selected: u64,
}

/// Find a missing or wrong password before anything is written, replaced or asked.
///
/// If entries refuse the password, and other selected ones prove it, the error is that of
/// `entry_refused`. Only a few more are read to find that out.
///
/// Returns how much content of selected entries has shown that the password is right.
fn check_password(
    source: &Source,
    password: Option<&str>,
    selected: &[String],
    tracker: &ProgressTracker,
    cancel: &CancelToken,
) -> Result<u64, RustyRarError> {
    let mut encrypted: Vec<Locked> = Vec::new();
    let mut solid = false;
    let mut index = 0;
    let mut goes_on = false;
    // Whether the last of `encrypted` is the entry that goes on.
    let mut is_listed = false;
    let mut is_proved = false;
    walk_rar_archive(source, password, sys::RAR_OM_LIST_INCSPLIT, cancel, |handle, meta| {
        cancel.check()?;
        // Then the password was needed to get here.
        if meta.archive_flags & sys::ROADF_ENCHEADERS != 0 {
            is_proved = true;
            return Ok(false);
        }
        solid = meta.archive_flags & sys::ROADF_SOLID != 0;
        // The library takes whatever comes next for the rest, also without the flag.
        if goes_on {
            // It compares the checksum of the last part, and only if the first part has one too.
            if let Some(entry) = encrypted.last_mut().filter(|_| is_listed) {
                entry.is_checked &= meta.has_checksum;
            }
        } else if !meta.is_rest {
            let norm = normalize_archive_entry_path(&meta.raw_name)?;
            let is_wanted = !norm.is_empty() && matches_selection(&norm, selected);
            // The library unpacks all of a solid archive, also what is skipped.
            is_listed = meta.encrypted && (solid || is_wanted);
            if is_listed {
                // The library never compares the content of a link, which has a size too. Such
                // entries stay in the list, as they need a password, and RAR 5 can check it.
                let has_content = !meta.is_dir && meta.redirect.is_none() && meta.size > 0;
                let is_checked = has_content && meta.has_checksum && is_tested(&meta.raw_name);
                let is_written = has_content && !norm.is_empty();
                let size = if is_checked { meta.size } else { 0 };
                encrypted.push(Locked { index, size, is_wanted, is_checked, is_written });
            }
            index += 1;
        }
        goes_on = meta.goes_on;
        skip_entry(handle).map(|()| true)
    })?;
    if is_proved {
        return Ok(PASSWORD_CHECK_LEN);
    }
    if encrypted.is_empty() {
        return Ok(0);
    }
    if password.is_none() {
        return Err(RustyRarError::PasswordRequired);
    }
    let _phase = tracker.enter_phase(ProgressPhase::CheckingPassword);
    let is_unchecked = encrypted.iter().any(|entry| entry.is_written && !entry.is_checked);
    // In the order of the archive, so that entries of the same size are always tried in that order.
    let mut left: BTreeMap<usize, Locked> = encrypted.into_iter().map(|e| (e.index, e)).collect();
    // All that matched, and what of it was selected.
    let mut verified = Proof::default();
    let (mut read, mut refusals) = (0u64, 0);
    // In a solid archive everything before an entry has to be read, so the first ones are cheapest.
    // In others, the headers can claim more content than there is, and then all the rest is read.
    let mut is_cheap = !solid;
    while !left.is_empty() && verified.all < PASSWORD_CHECK_LEN && refusals < MAX_REFUSALS {
        let chosen: HashMap<usize, &Locked> = if is_cheap {
            let sizes = left.values().map(|entry| (entry.size, entry.index)).collect();
            cheapest_to_check(sizes).into_iter().map(|index| (index, &left[&index])).collect()
        } else {
            left.iter().map(|(index, entry)| (*index, entry)).collect()
        };
        read = chosen.values().fold(read, |sum, entry| sum.saturating_add(entry.size));
        if refusals > 0 && read > MAX_PASSWORD_CHECK_BYTES {
            break;
        }
        let (proof, refused) = test_entries(source, password, &chosen, solid, cancel)?;
        let done: Vec<usize> = chosen.into_keys().collect();
        match refused {
            // The rest of a solid archive cannot be read without this entry.
            Some(_) if solid => return Err(RustyRarError::InvalidPassword),
            Some(index) => {
                refusals += 1;
                left.remove(&index);
            }
            None => {
                verified.all = verified.all.saturating_add(proof.all);
                verified.selected = verified.selected.saturating_add(proof.selected);
                done.iter().for_each(|index| drop(left.remove(index)));
                is_cheap = refusals > 0;
            }
        }
    }
    if refusals > 0 {
        return Err(refusal("RAR", verified.selected));
    }
    // Without any content the password makes no difference. But here a wrong one could replace files
    // with noise, and nothing would show it.
    if verified.all == 0 && is_unchecked {
        return Err(RustyRarError::UnsupportedFormat(
            "RAR whose password cannot be checked, as the encrypted files have no checksums"
                .to_owned(),
        ));
    }
    Ok(verified.selected)
}

/// What it means that an entry refuses the password when the whole archive was asked for, and
/// `verified` bytes before it have matched their checksums.
fn refused(
    source: &Source,
    verified: u64,
    password: Option<&str>,
    tracker: &ProgressTracker,
    cancel: &CancelToken,
) -> RustyRarError {
    if verified >= PASSWORD_CHECK_LEN {
        return entry_refused("RAR");
    }
    match check_password(source, password, &[], tracker, cancel) {
        // The entry is not among the smallest, which prove the password.
        Ok(proved) => refusal("RAR", proved),
        Err(e) => e,
    }
}

/// Whether the library tests an entry with this name. It removes dots and slashes from the start,
/// and if nothing is left, it unpacks the entry at most without a check.
fn is_tested(raw_name: &str) -> bool {
    // A name that fills the field of the header can be cut off.
    const CUT_OFF: usize = 1000;
    !raw_name.is_empty() && !raw_name.ends_with('/') && raw_name.len() < CUT_OFF
}

/// Choose which of the encrypted entries to read to be sure of the password, if the headers are
/// true. They are given as the size that a checksum covers, and the index.
fn cheapest_to_check(mut encrypted: Vec<(u64, usize)>) -> Vec<usize> {
    encrypted.sort_by_key(|(size, _)| (*size < PASSWORD_CHECK_LEN, *size));
    let mut checked = 0u64;
    let enough = |(size, _): &(u64, usize)| {
        let go_on = checked < PASSWORD_CHECK_LEN;
        checked = checked.saturating_add(*size);
        go_on
    };
    encrypted.into_iter().take_while(enough).map(|(_, index)| index).collect()
}

/// Unpack chosen entries to nowhere, until there was enough content to be sure of the password.
/// They are given by index. Returns how much really matched a checksum, and the entry that refused the
/// password, where this stops.
fn test_entries(
    source: &Source,
    password: Option<&str>,
    chosen: &HashMap<usize, &Locked>,
    solid: bool,
    cancel: &CancelToken,
) -> Result<(Proof, Option<usize>), RustyRarError> {
    let Some(last) = chosen.keys().max() else {
        return Ok((Proof::default(), None));
    };
    // The numbers of the progress are those of the extraction, which has not started.
    let tracker = ProgressTracker::noop("check");
    let mut index = 0;
    let mut verified = Proof::default();
    let mut refused = None;
    // Set when an entry was skipped and its rest comes next. Unpacking also reads the rest.
    let mut goes_on = false;
    let result = walk_rar_archive(source, password, sys::RAR_OM_EXTRACT, cancel, |handle, meta| {
        cancel.check()?;
        if meta.is_rest || goes_on {
            goes_on = meta.goes_on && !solid;
            return skip_entry(handle).map(|()| true);
        }
        // In a solid archive, skipping would unpack it too, but without a way to cancel.
        if !(solid || chosen.contains_key(&index)) {
            goes_on = meta.goes_on;
            skip_entry(handle)?;
        } else {
            let mut sink = StreamSink::new(&tracker, cancel, None);
            match process_entry(handle, meta, &mut sink) {
                Err(e) => {
                    refused = matches!(e, RustyRarError::InvalidPassword).then_some(index);
                    // Then the walk makes sure that it is not the disk.
                    return Err(e);
                }
                Ok(()) => {}
            }
            if let Some(entry) = chosen.get(&index).filter(|entry| entry.is_checked) {
                verified.all = verified.all.saturating_add(sink.written);
                if entry.is_wanted {
                    verified.selected = verified.selected.saturating_add(sink.written);
                }
            }
        }
        index += 1;
        Ok(index <= *last && verified.all < PASSWORD_CHECK_LEN)
    });
    match result {
        Err(RustyRarError::InvalidPassword) if refused.is_some() => Ok((verified, refused)),
        result => result.map(|_| (verified, None)),
    }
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
    let source = Source::open(archive_path, password, cancel)?;

    // Header-only pass, so the bar has a total to work with.
    if let Ok(listing) = list_rar(&source.path, password, cancel) {
        tracker.set_totals(listing.entry_count as u64, listing.total_uncompressed);
    }

    let mut tested = 0u64;
    let mut bytes = 0u64;
    // How much content has shown that the password is right.
    let mut verified = 0u64;

    let volumes = walk_rar_archive(&source, password, sys::RAR_OM_EXTRACT, cancel, |handle, meta| {
        cancel.check()?;
        let norm = normalize_archive_entry_path(&meta.raw_name)?;
        tracker.set_current_file(&norm);
        if meta.is_dir {
            return skip_entry(handle).map(|()| true);
        }
        let mut sink = StreamSink::new(tracker, cancel, None);
        match process_entry(handle, meta, &mut sink) {
            Err(RustyRarError::InvalidPassword) => {
                return Err(refused(&source, verified, password, tracker, cancel));
            }
            result => result?,
        }
        if meta.encrypted && meta.has_checksum && meta.redirect.is_none() {
            verified = verified.saturating_add(sink.written);
        }
        bytes = bytes.saturating_add(sink.written);
        tested += 1;
        tracker.inc_files(1);
        Ok(true)
    })?;
    if ends_too_early(&volumes, cancel)? {
        return Err(RustyRarError::Damaged(TOO_EARLY.to_owned()));
    }

    tracker.finish();
    Ok(TestSummary {
        archive_path: source.volumes.first_volume,
        format: ArchiveFormat::Rar,
        files_tested: tested,
        bytes_verified: bytes,
        elapsed_ms: tracker.elapsed().as_millis() as u64,
        ok: true,
        skipped: Vec::new(),
    })
}

pub fn preview_rar(
    archive_path: &Path,
    entry_path: &str,
    password: Option<&str>,
) -> Result<PreviewContent, RustyRarError> {
    let target_norm = normalize_archive_entry_path(entry_path)?;
    let cancel = CancelToken::new();
    let source = Source::open(archive_path, password, &cancel)?;
    // Like when extracting, the last entry of a name wins.
    let mut left = 0usize;
    let (mut is_too_large, mut needs_too_much) = (false, false);
    let mut is_locked = false;
    walk_rar_archive(&source, password, sys::RAR_OM_LIST, &cancel, |handle, meta| {
        let is_named =
            normalize_archive_entry_path(&meta.raw_name).is_ok_and(|norm| norm == target_norm);
        // In a solid archive, the entries before it are unpacked too.
        let is_solid = meta.archive_flags & sys::ROADF_SOLID != 0;
        is_too_large = meta.dictionary > MAX_DICTIONARY || is_solid && is_too_large;
        if is_named && !meta.is_dir {
            left += 1;
            needs_too_much = is_too_large;
            // With encrypted headers, the password is right.
            is_locked = is_old_locked(meta) && meta.archive_flags & sys::ROADF_ENCHEADERS == 0;
        }
        skip_entry(handle).map(|()| true)
    })?;
    // The library refuses it too, but with a code that makes the `unrar` crate panic.
    if needs_too_much {
        return Err(map_code(ERAR_LARGE_DICT));
    }
    let result = read_entry(&source.path, &target_norm, left, password);
    if matches!(result, Err(RustyRarError::Damaged(_))) {
        source.check_disk(0, 0, None, &cancel)?;
    }
    // The older format cannot tell them apart, and then the user can try another password.
    let result = result.map_err(|e| match e {
        RustyRarError::Damaged(_) if is_locked => RustyRarError::InvalidPassword,
        e => e,
    });
    match result? {
        Some((data, total)) => Ok(build_preview(&target_norm, &data, total)),
        None => Err(RustyRarError::EntryNotFound(entry_path.to_owned())),
    }
}

/// The content and the size of the entry that is the `left`th with this name.
fn read_entry(
    archive_path: &Path,
    name: &str,
    mut left: usize,
    password: Option<&str>,
) -> Result<Option<(Vec<u8>, u64)>, RustyRarError> {
    let mut cursor = match password {
        Some(pw) => Archive::with_password(archive_path, pw).open_for_processing(),
        None => Archive::new(archive_path).open_for_processing(),
    }
    .map_err(map_rar_error)?;
    let locked = password.is_some() && cursor.has_encrypted_headers();
    // See `walk_entries`.
    let mut is_first = true;

    while let Some(header) = cursor.read_header().map_err(|e| map_header_error(e, locked, is_first))? {
        let entry = header.entry();
        let raw_name = entry.filename.to_string_lossy().into_owned();
        let total = entry.unpacked_size;
        if let Ok(norm) = normalize_archive_entry_path(&raw_name)
            && norm == name
            && !entry.is_directory()
            // The rest of an entry that was skipped.
            && !entry.is_split_before()
        {
            left = left.saturating_sub(1);
            if left == 0 {
                if entry.is_encrypted() && password.is_none() {
                    return Err(RustyRarError::PasswordRequired);
                }
                let (data, _) = header.read().map_err(map_rar_error)?;
                return Ok(Some((data, total)));
            }
        }
        cursor = header.skip().map_err(map_rar_error)?;
        is_first = false;
    }
    if locked && is_first {
        return Err(RustyRarError::InvalidPassword);
    }

    Ok(None)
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

fn damaged(reason: &str) -> RustyRarError {
    RustyRarError::Damaged(format!("RAR archive error: {reason}"))
}

/// Turns an UnRAR result code into our error type.
fn map_code(code: c_int) -> RustyRarError {
    let unsupported = |what: &str| RustyRarError::UnsupportedFormat(what.to_owned());
    match code {
        sys::ERAR_MISSING_PASSWORD => RustyRarError::PasswordRequired,
        sys::ERAR_BAD_PASSWORD => RustyRarError::InvalidPassword,
        sys::ERAR_BAD_DATA => damaged("RAR data is damaged, or the password is wrong"),
        sys::ERAR_BAD_ARCHIVE => damaged("not a valid RAR archive"),
        sys::ERAR_NO_MEMORY => unsupported("RAR that needs more memory than is available"),
        sys::ERAR_UNKNOWN_FORMAT => unsupported("RAR with an unknown compression or encryption"),
        ERAR_LARGE_DICT => unsupported("RAR that needs more than 4 GB of memory"),
        sys::ERAR_EOPEN => {
            RustyRarError::Rar("cannot open the archive, or its next volume is missing".to_owned())
        },
        sys::ERAR_ECREATE => RustyRarError::Rar("cannot create the output file".to_owned()),
        sys::ERAR_EWRITE => RustyRarError::Rar("cannot write the output file".to_owned()),
        sys::ERAR_EREAD => RustyRarError::Rar("cannot read the archive file".to_owned()),
        other => RustyRarError::Other(format!("RAR archive error: UnRAR error code {other}")),
    }
}

/// Like `map_rar_error`, for reading a header. `locked` tells that the headers are encrypted and a
/// password was given.
fn map_header_error(
    err: unrar::error::UnrarError,
    locked: bool,
    is_first: bool,
) -> RustyRarError {
    match err.code {
        unrar::error::Code::BadData if locked => bad_locked_header(is_first),
        _ => map_rar_error(err),
    }
}

/// An encrypted header that cannot be read. The library sees the damage first, and only then that
/// decrypting failed. Once a header was read, the password is right.
fn bad_locked_header(is_first: bool) -> RustyRarError {
    if is_first {
        RustyRarError::InvalidPassword
    } else {
        damaged("RAR data is damaged")
    }
}

fn map_rar_error(err: unrar::error::UnrarError) -> RustyRarError {
    use unrar::error::Code;
    match err.code {
        Code::MissingPassword => RustyRarError::PasswordRequired,
        Code::BadPassword => RustyRarError::InvalidPassword,
        Code::BadData | Code::BadArchive => damaged(&err.to_string()),
        Code::EOpen | Code::ECreate | Code::EClose | Code::ERead | Code::EWrite => {
            RustyRarError::Rar(err.to_string())
        }
        code => map_code(code as c_int),
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::fs;

    #[test]
    fn the_cheapest_entries_check_the_password() {
        let entries = vec![(500, 1), (3, 2), (9, 4), (0, 5), (20, 7)];
        assert_eq!(cheapest_to_check(entries), [4]);
        // A few bytes are not enough to be sure.
        assert_eq!(cheapest_to_check(vec![(3, 0), (6, 1), (7, 2)]), [0, 1]);
        assert_eq!(cheapest_to_check(vec![(3, 0)]), [0]);
    }

    #[test]
    fn checking_the_password_stops_on_cancel() {
        // The older format with the file `a`, stored without compression and not encrypted.
        let data = [7u8; 100];
        let block = |body: Vec<u8>| {
            let crc = crc32fast::hash(&body) as u16;
            [crc.to_le_bytes().to_vec(), body].concat()
        };
        let mut file = vec![0x74, 0, 0x80, 33, 0, 100, 0, 0, 0, 100, 0, 0, 0, 3];
        file.extend(crc32fast::hash(&data).to_le_bytes());
        file.extend([0, 0, 0x21, 0x50, 29, 0x30, 1, 0, 0xed, 0x81, 0, 0, b'a']);
        let archive = [
            b"Rar!\x1a\x07\x00".to_vec(),
            block(vec![0x73, 0, 0, 13, 0, 0, 0, 0, 0, 0, 0]),
            block(file),
            data.to_vec(),
        ]
        .concat();
        let tmp = tempfile::tempdir().unwrap();
        let path = tmp.path().join("t.rar");
        fs::write(&path, archive).unwrap();

        let source = Source::open(&path, None, &CancelToken::new()).unwrap();
        let entry =
            Locked { index: 0, size: 100, is_wanted: true, is_checked: true, is_written: true };
        let chosen = HashMap::from([(0, &entry)]);
        let (proof, _) =
            test_entries(&source, None, &chosen, false, &CancelToken::new()).unwrap();
        assert_eq!((proof.all, proof.selected), (100, 100));
        // The first time, only the callback for the data can notice it.
        let cancel = CancelToken::new();
        cancel.cancel();
        let mut place = Place::default();
        let mode = sys::RAR_OM_EXTRACT;
        let result = walk_entries(&source, None, mode, &mut place, &cancel, |handle, _| {
            let tracker = ProgressTracker::noop("check");
            let mut sink = StreamSink::new(&tracker, &cancel, None);
            unpack_entry(handle, &mut sink).map(|_| true)
        });
        assert!(matches!(result, Err(RustyRarError::Cancelled)), "{result:?}");
        let result = test_entries(&source, None, &chosen, false, &cancel);
        assert!(matches!(result, Err(RustyRarError::Cancelled)), "{result:?}");
    }

    /// The library keeps such a file open until the handle is closed.
    #[test]
    #[cfg(unix)]
    fn a_file_that_is_no_rar_is_closed_again() {
        use std::os::unix::fs::MetadataExt;

        let tmp = tempfile::tempdir().unwrap();
        let path = tmp.path().join("t.rar");
        fs::write(&path, "This is not an archive, only text.").unwrap();
        let source = Source::open(&path, None, &CancelToken::new()).unwrap();
        let cancel = CancelToken::new();
        let result = walk_rar_archive(&source, None, sys::RAR_OM_LIST, &cancel, |_, _| Ok(true));
        assert!(matches!(result, Err(RustyRarError::Damaged(_))), "{result:?}");
        let is_open = || {
            let ino = fs::metadata(&path).unwrap().ino();
            fs::read_dir("/dev/fd").unwrap().flatten().any(|fd| {
                fs::metadata(fd.path()).is_ok_and(|meta| meta.is_file() && meta.ino() == ino)
            })
        };
        assert!(!is_open());
        let _open = File::open(&path).unwrap();
        assert!(is_open(), "the check itself does not work");
    }

    /// The sizes in the headers can be anything.
    #[test]
    fn a_place_beyond_the_file_is_no_disk_error() {
        let tmp = tempfile::tempdir().unwrap();
        let path = tmp.path().join("t.rar");
        fs::write(&path, "some data").unwrap();
        let source = Source::open(&path, None, &CancelToken::new()).unwrap();
        for start in [0, 9, 10, 1 << 63, u64::MAX] {
            for len in [None, Some(4), Some(u64::MAX)] {
                source.check_disk(0, start, len, &CancelToken::new()).unwrap();
            }
        }
        fs::remove_file(&path).unwrap();
        let result = source.check_disk(0, 0, None, &CancelToken::new());
        assert!(matches!(result, Err(RustyRarError::Io(_))), "{result:?}");
    }

    #[test]
    fn dos_time_is_decoded() {
        let dos = (46 << 25) | (12 << 21) | (23 << 16) | (14 << 11) | (45 << 5) | 15;
        assert_eq!(format_dos_time(dos).as_deref(), Some("2026-12-23 14:45:30"));
        assert_eq!(format_dos_time(0), None);
    }
}
