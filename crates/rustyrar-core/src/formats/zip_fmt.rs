use chrono::{Datelike, Timelike};
use rayon::prelude::*;
use std::collections::HashMap;
use std::io::{self, BufReader, Read, Seek, Write};
use std::path::Path;
use std::time::{Duration, SystemTime};
use zip::read::ZipFile;
use zip::result::ZipError;
use zip::write::{FileOptions, FullFileOptions, SimpleFileOptions};
use zip::{AesMode, CompressionMethod, System, ZipArchive, ZipWriter};

use crate::extract_out::{EntryMeta, Extractor};
use crate::formats::{
    InputFile, InputItem, Inputs, ItemKind, MAX_REFUSALS, PASSWORD_CHECK_LEN, ReadProblem,
    add_symlink, build_listing_from_volumes, collect_input_items, entry_refused, refusal,
    is_symlink_mode, make_entry,
    matches_selection, read_link_target, read_problem, reading_error, unix_seconds,
};
use crate::model::{
    ArchiveFormat, ArchiveListing, CompressionLevel, OperationSummary, PreviewContent, SkippedEntry,
    TestSummary,
};
use crate::preview::{
    MAX_PASSWORD_CHECK_BYTES, build_preview, max_preview_bytes_for_entry, password_unchecked,
};
use crate::progress::{CancelToken, ProgressPhase, ProgressTracker, TrackedWriter};
use crate::security::normalize_archive_entry_path;
use crate::volume::{ArchiveSink, MultiVolumeReader, resolve_volume_set};
use crate::{RustyRarError, THREAD_NAME};

pub fn list_zip(path: &Path, password: Option<&str>) -> Result<ArchiveListing, RustyRarError> {
    let vol_set = resolve_volume_set(path)?;
    let mut archive = open_archive(MultiVolumeReader::open(&vol_set)?)?;
    let mut entries = Vec::with_capacity(archive.len());

    for i in 0..archive.len() {
        let mut need_decrypt = false;
        let mut meta = match archive.by_index(i) {
            Ok(entry) => Some((
                entry.name().map_err(zip_error)?.into_owned(),
                entry.is_dir(),
                entry.size(),
                Some(entry.compressed_size()),
                format_zip_time(entry.last_modified()),
                entry.encrypted(),
                Some(format!("{:?}", entry.compression())),
                Some(entry.crc32()),
            )),
            Err(ZipError::UnsupportedArchive(_)) => {
                need_decrypt = true;
                None
            }
            Err(e) => return Err(zip_error(e)),
        };

        if need_decrypt {
            if let Some(pw) = password {
                let entry = archive
                    .by_index_decrypt(i, pw.as_bytes())
                    .map_err(zip_error)?;
                meta = Some((
                    entry.name().map_err(zip_error)?.into_owned(),
                    entry.is_dir(),
                    entry.size(),
                    Some(entry.compressed_size()),
                    format_zip_time(entry.last_modified()),
                    true,
                    Some(format!("{:?}", entry.compression())),
                    Some(entry.crc32()),
                ));
            } else {
                // The central directory still holds the real size and method for an
                // encrypted entry, even without the password. Read them from there so
                // the list and the free-space check show the true size.
                let (raw_name, is_dir, size, compressed_size, modified, method, crc32) =
                    match archive.by_index_data(i) {
                        Ok(e) => (
                            e.name().map(|c| c.into_owned()).unwrap_or_default(),
                            e.is_dir(),
                            e.size(),
                            Some(e.compressed_size()),
                            format_zip_time(e.last_modified()),
                            Some(format!("{:?}", e.compression())),
                            Some(e.crc32()),
                        ),
                        Err(_) => {
                            let name = match archive.name_for_index(i) {
                                Some(Ok(n)) => n.into_owned(),
                                _ => String::new(),
                            };
                            (
                                name.clone(),
                                name.ends_with('/'),
                                0,
                                None,
                                None,
                                Some("Encrypted".to_owned()),
                                None,
                            )
                        }
                    };
                if let Ok(norm) = normalize_archive_entry_path(&raw_name) {
                    if !norm.is_empty() {
                        entries.push(make_entry(
                            &norm,
                            is_dir,
                            size,
                            compressed_size,
                            modified,
                            true,
                            method,
                            crc32,
                        )?);
                    }
                }
                continue;
            }
        }

        let Some((raw_name, is_dir, size, compressed_size, modified, encrypted, method, crc32)) =
            meta
        else {
            continue;
        };

        if let Ok(norm) = normalize_archive_entry_path(&raw_name) {
            if norm.is_empty() {
                continue;
            }
            entries.push(make_entry(
                &norm,
                is_dir,
                size,
                compressed_size,
                modified,
                encrypted,
                method,
                crc32,
            )?);
        }
    }

    build_listing_from_volumes(&vol_set, ArchiveFormat::Zip, entries)
}

/// Create a `.zip` (or split `.zip.001`..) archive with Rayon parallel file loading + optional AES-256 encryption.
pub fn create_zip(
    inputs: &[std::path::PathBuf],
    output_path: &Path,
    level: CompressionLevel,
    password: Option<&str>,
    threads: usize,
    volume_size: Option<u64>,
    overwrite: bool,
    tracker: &ProgressTracker,
    cancel: &CancelToken,
) -> Result<OperationSummary, RustyRarError> {
    cancel.check()?;

    let Inputs { items, total_bytes, mut skipped } = collect_input_items(inputs, output_path, volume_size.is_some())?;
    let file_count = items.iter().filter(|i| !i.is_dir()).count() as u64;
    tracker.set_totals(file_count, total_bytes);

    let pool = build_rayon_pool(threads)?;
    const PARALLEL_READ_CAP: u64 = 16 * 1024 * 1024;
    // The small files, already read. Larger ones are read while the archive is written.
    let prepared: Vec<Option<(Vec<u8>, Vec<SkippedEntry>)>> = pool.install(|| {
        items
            .par_iter()
            .map(|item| {
                cancel.check()?;
                if item.kind != ItemKind::File || item.size > PARALLEL_READ_CAP {
                    return Ok(None);
                }
                let mut input = InputFile::open(&item.disk_path)?;
                let mut data = Vec::new();
                input.read_to_end(&mut data)?;
                let mut changed = Vec::new();
                input.report_changes(&item.archive_path, &mut changed)?;
                Ok(Some((data, changed)))
            })
            .collect::<Result<Vec<_>, RustyRarError>>()
    })?;

    let sink = ArchiveSink::create(output_path, volume_size, overwrite)?;
    let mut writer = ZipWriter::new(sink);

    let base_options = if level == CompressionLevel::Store {
        SimpleFileOptions::default().compression_method(CompressionMethod::Stored)
    } else {
        SimpleFileOptions::default()
            .compression_method(CompressionMethod::Deflated)
            .compression_level(Some(level.zip_level()))
    };

    let file_options = if let Some(pw) = password {
        base_options.with_aes_encryption(AesMode::Aes256, pw)
    } else {
        base_options
    };

    for (item, read) in items.iter().zip(prepared) {
        cancel.check()?;
        tracker.set_current_file(&item.archive_path);
        let path = item.disk_path.as_path();
        match &item.kind {
            ItemKind::Dir => {
                let options = with_details(SimpleFileOptions::default(), item)?;
                writer.add_directory(&item.archive_path, options)?;
                continue;
            }
            ItemKind::Symlink(target) => {
                let target = target.to_str().ok_or_else(|| {
                    RustyRarError::InvalidInput(format!(
                        "the target of the link '{}' is not valid UTF-8",
                        path.display()
                    ))
                })?;
                let options = with_details(file_options, item)?;
                writer.add_symlink(&item.archive_path, target, options)?;
            }
            ItemKind::File => {
                let options = with_details(file_options, item)?;
                if let Some((data, changed)) = read {
                    writer.start_file(&item.archive_path, options)?;
                    let mut tw = TrackedWriter::new(&mut writer, tracker, cancel);
                    tw.write_all(&data)?;
                    skipped.extend(changed);
                } else {
                    let mut input = InputFile::open(path)?;
                    let options = options.large_file(input.size() > u32::MAX.into());
                    writer.start_file(&item.archive_path, options)?;
                    let mut tw = TrackedWriter::new(&mut writer, tracker, cancel);
                    let mut buf = vec![0u8; 1024 * 1024];
                    loop {
                        let n = input.read(&mut buf)?;
                        if n == 0 {
                            break;
                        }
                        tw.write_all(&buf[..n])?;
                    }
                    input.report_changes(&item.archive_path, &mut skipped)?;
                }
            }
        }
        tracker.inc_files(1);
    }

    let sink = writer.finish()?;
    let (final_path, volume_count) = sink.commit(cancel, &mut skipped)?;
    tracker.finish();
    let snap = tracker.snapshot();

    Ok(OperationSummary {
        output_path: final_path,
        format: ArchiveFormat::Zip,
        files_processed: snap.files_done,
        bytes_processed: snap.bytes_done,
        elapsed_ms: snap.elapsed_ms,
        average_speed_mb_s: snap.speed_mb_s,
        volume_count,
        skipped,
    })
}

/// Add the mode and date of `item` to the options of its entry.
fn with_details<'k>(
    mut options: FileOptions<'k, 'static, ()>,
    item: &InputItem,
) -> Result<FullFileOptions<'k, 'static>, RustyRarError> {
    if let Some(mode) = item.mode {
        options = options.unix_permissions(mode);
    }
    let Some(modified) = item.modified else {
        return Ok(options.into_full_options());
    };
    // The extended timestamp has no time zone, unlike the DOS date.
    let seconds = unix_seconds(modified);
    let timestamp = u32::try_from(seconds).unwrap_or(u32::MAX);
    Ok(options
        .last_modified_time(dos_time(seconds))
        .with_extended_timestamp(Some(timestamp), None, None)?)
}

/// The DOS date is in local time and holds the years 1980 to 2107.
fn dos_time(seconds: u64) -> zip::DateTime {
    // Beyond 2107, and small enough for `chrono`.
    let seconds = seconds.min(1 << 33) as i64;
    let Some(utc) = chrono::DateTime::from_timestamp(seconds, 0) else {
        return zip::DateTime::default();
    };
    let time = utc.with_timezone(&chrono::Local).naive_local();
    if time.year() > 2107 {
        return zip::DateTime::from_date_and_time(2107, 12, 31, 23, 59, 58).unwrap_or_default();
    }
    // Before 1980 this fails, and the default is 1980-01-01.
    zip::DateTime::from_date_and_time(
        time.year() as u16,
        time.month() as u8,
        time.day() as u8,
        time.hour() as u8,
        time.minute() as u8,
        time.second() as u8,
    )
    .unwrap_or_default()
}

/// Extract a `.zip` (or split `.zip.001`..) archive in parallel using Rayon worker-local `ZipArchive` handles.
pub fn extract_zip(
    archive_path: &Path,
    password: Option<&str>,
    selected: &[String],
    threads: usize,
    ex: &Extractor<'_>,
) -> Result<(), RustyRarError> {
    let vol_set = resolve_volume_set(archive_path)?;
    let mut index_archive = open_archive(MultiVolumeReader::open(&vol_set)?)?;
    let mut dirs: Vec<(String, EntryMeta)> = Vec::new();
    // Entries with the same name stay together, so that they are opened in archive order and the
    // last one wins.
    let mut groups: Vec<Vec<(u64, usize)>> = Vec::new();
    let mut group_of: HashMap<String, usize> = HashMap::new();
    let mut total_files = 0u64;
    let mut total_bytes = 0u64;

    let mut encrypted: Vec<(u64, usize)> = Vec::new();
    let mut is_refused = false;
    // Shown from the first requested entry that is encrypted, as opening very many takes a while.
    let mut phase = None;

    // Opening an entry finds a missing password, and most of the wrong ones. Every requested entry
    // is opened, however many refuse, as a later one can prove the password.
    for i in 0..index_archive.len() {
        ex.cancel.check()?;
        let entry = index_archive.by_index_data(i).map_err(zip_error)?;
        let raw_name = entry.name().map_err(zip_error)?.into_owned();
        let norm = normalize_archive_entry_path(&raw_name)?;
        if norm.is_empty() || !matches_selection(&norm, selected) {
            continue;
        }
        if phase.is_none() && entry.encrypted() && password.is_some() {
            phase = Some(ex.tracker.enter_phase(ProgressPhase::CheckingPassword));
        }
        let entry = open_entry(&mut index_archive, i, password);
        if matches!(entry, Err(RustyRarError::InvalidPassword)) {
            is_refused = true;
            continue;
        }
        let entry = entry?;
        if entry.is_dir() {
            dirs.push((raw_name, entry_meta(&entry)));
            continue;
        }
        total_files += 1;
        total_bytes = total_bytes.saturating_add(entry.size());
        if entry.encrypted() {
            encrypted.push((entry.size(), i));
        }
        let entry_start = entry.central_header_start();
        let group = *group_of.entry(ex.key(&raw_name)).or_insert(groups.len());
        if group == groups.len() {
            groups.push(Vec::new());
        }
        // The library gives a repeated name the place of the first entry and the rest of the last.
        // The place in the index of the archive tells the real order.
        groups[group].push((entry_start, i));
    }

    groups.iter_mut().for_each(|group| group.sort_unstable());
    check_password(&mut index_archive, encrypted, is_refused, password, ex.cancel, u64::MAX)?;
    drop(phase);
    ex.tracker.set_totals(total_files, total_bytes);
    for (raw_name, meta) in dirs {
        ex.dir(&raw_name, meta)?;
    }

    let pool = build_rayon_pool(threads)?;
    pool.install(|| {
        // One archive handle and one copy buffer per worker thread, made on first use. Opening an
        // archive re-reads its index, so we must not open one for every few files.
        groups
            .par_iter()
            .map_init(
                || None::<(ZipArchive<BufReader<MultiVolumeReader>>, Vec<u8>)>,
                |worker, group| -> Result<(), RustyRarError> {
                    if worker.is_none() {
                        let archive = ZipArchive::new(BufReader::with_capacity(
                            1024 * 1024,
                            MultiVolumeReader::from_paths(&vol_set.volumes)?,
                        ))
                        .map_err(zip_error)?;
                        *worker = Some((archive, vec![0u8; 1024 * 1024]));
                    }
                    let (archive, copy_buf) = worker.as_mut().expect("worker state");
                    for &(_, idx) in group {
                        ex.cancel.check()?;
                        let entry = open_entry(archive, idx, password)?;
                        let result = extract_entry(entry, copy_buf, ex);
                        match result {
                            // The others have proved the password.
                            Err(RustyRarError::Damaged(_)) if is_old_locked(archive, idx)? => {
                                return Err(entry_refused("ZIP"));
                            }
                            result => result?,
                        }
                    }
                    Ok(())
                },
            )
            .try_for_each(|result| result)
    })
}

/// Find a wrong password before anything is written, replaced or asked. The old encryption accepts
/// one in 256 when an entry is opened, and AES one in 65536. So read the smallest of the
/// `encrypted` entries, given as size and index, that are enough to be sure.
///
/// If entries refuse the password, which `is_refused` tells of those that are not in the list, the
/// error is that of `refusal`. Every entry in the list is opened to find that out, also when no
/// more is read. Only reading one in vain counts for `MAX_REFUSALS`, and after that only so much
/// is read.
///
/// An AES entry that opens and then has wrong content is damaged, unless it is the one that a
/// wrong password opens by chance. So it is no answer by itself: if entries refuse the password,
/// the rule above decides, and only if none does, the error is the damage.
///
/// Returns false if it is not sure: there is too little content, or it is more than `limit` bytes.
/// The caller shows the phase.
fn check_password<R: Read + Seek>(
    archive: &mut ZipArchive<R>,
    mut encrypted: Vec<(u64, usize)>,
    mut is_refused: bool,
    password: Option<&str>,
    cancel: &CancelToken,
    limit: u64,
) -> Result<bool, RustyRarError> {
    encrypted.sort_by_key(|(size, _)| (*size < PASSWORD_CHECK_LEN, *size));
    let mut checked = 0;
    let mut total = 0;
    let mut buf = [0u8; 16 * 1024];
    // Entries that opened, and were read before their content turned out wrong.
    let mut read_in_vain = 0;
    // What the first AES entry with wrong content gave.
    let mut damage = None;
    // Once a limit is reached, the entries are only opened, which is how nearly all of them refuse.
    let mut may_read = true;
    'entries: for (_, index) in encrypted {
        cancel.check()?;
        if checked >= PASSWORD_CHECK_LEN {
            break;
        }
        let is_old = is_old_locked(archive, index)?;
        let mut entry = match open_entry(archive, index, password) {
            Err(RustyRarError::InvalidPassword) => {
                is_refused = true;
                continue;
            }
            result => result?,
        };
        may_read &= read_in_vain < MAX_REFUSALS;
        let mut size = 0;
        loop {
            cancel.check()?;
            // Not by the size in the archive, which can be wrong.
            let is_doubted = is_refused || damage.is_some();
            may_read &= total <= limit && !(is_doubted && total > MAX_PASSWORD_CHECK_BYTES);
            if !may_read {
                continue 'entries;
            }
            match entry.read(&mut buf) {
                Ok(0) => break,
                Ok(n) => {
                    size += n as u64;
                    total += n as u64;
                }
                Err(e) if e.kind() == io::ErrorKind::Interrupted => {}
                Err(e) if e.raw_os_error().is_some() => return Err(reading_error(e)),
                Err(e) => {
                    if is_old {
                        is_refused = true;
                    } else {
                        damage.get_or_insert_with(|| reading_error(e));
                    }
                    read_in_vain += 1;
                    continue 'entries;
                }
            }
        }
        // The code at the end of an AES entry proves the password, whatever the size.
        checked += if is_old { size } else { PASSWORD_CHECK_LEN };
    }
    if is_refused {
        return Err(refusal("ZIP", checked));
    }
    match damage {
        Some(damage) => Err(damage),
        None => Ok(checked >= PASSWORD_CHECK_LEN),
    }
}

/// Whether an entry has the old encryption, which does not tell a wrong password from damage.
fn is_old_locked<R: Read + Seek>(
    archive: &mut ZipArchive<R>,
    index: usize,
) -> Result<bool, RustyRarError> {
    let is_aes = archive.get_aes_verification_key_and_salt(index).map_err(zip_error)?.is_some();
    Ok(!is_aes && archive.by_index_data(index).map_err(zip_error)?.encrypted())
}

/// All encrypted files, as size and index.
fn encrypted_files<R: Read + Seek>(
    archive: &mut ZipArchive<R>,
) -> Result<Vec<(u64, usize)>, RustyRarError> {
    let mut found = Vec::new();
    for i in 0..archive.len() {
        let entry = archive.by_index_data(i).map_err(zip_error)?;
        if entry.encrypted() && !entry.is_dir() {
            found.push((entry.size(), i));
        }
    }
    Ok(found)
}

fn open_entry<'a, R: Read + Seek>(
    archive: &'a mut ZipArchive<R>,
    index: usize,
    password: Option<&str>,
) -> Result<ZipFile<'a, R>, RustyRarError> {
    match password {
        Some(pw) => archive.by_index_decrypt(index, pw.as_bytes()),
        None => archive.by_index(index),
    }
    .map_err(zip_error)
}

fn extract_entry<R: Read>(
    mut entry: ZipFile<'_, R>,
    copy_buf: &mut [u8],
    ex: &Extractor<'_>,
) -> Result<(), RustyRarError> {
    let raw_name = entry.name().map_err(zip_error)?.into_owned();
    let meta = entry_meta(&entry);
    if is_symlink_mode(meta.mode) {
        let target = read_link_target(&mut entry).map_err(reading_error)?;
        return add_symlink(ex, &raw_name, target);
    }
    let Some(mut out) = ex.file(&raw_name, meta)? else {
        return Ok(());
    };
    // The checksum is checked by the read that finds the end.
    loop {
        let n = entry.read(copy_buf).map_err(reading_error)?;
        if n == 0 {
            break;
        }
        out.write_all(&copy_buf[..n])?;
    }
    out.commit()
}

fn entry_meta<R: Read>(entry: &ZipFile<'_, R>) -> EntryMeta {
    EntryMeta {
        // For an archive from DOS or Windows the library makes up a mode.
        mode: entry
            .unix_mode()
            .filter(|mode| *mode != 0 && entry.system() != System::Dos),
        modified: entry
            .extra_data()
            .and_then(|extra| extended_mtime(&extra))
            .or_else(|| local_time(entry.last_modified()?)),
    }
}

/// The modification date in the extended timestamp field, if there is one.
fn extended_mtime(mut extra: &[u8]) -> Option<SystemTime> {
    const EXTENDED_TIMESTAMP: u16 = 0x5455;
    const HAS_MTIME: u8 = 1;
    while let [id0, id1, len0, len1, rest @ ..] = extra {
        let (field, next) = rest.split_at_checked(u16::from_le_bytes([*len0, *len1]).into())?;
        if u16::from_le_bytes([*id0, *id1]) == EXTENDED_TIMESTAMP
            && let [flags, a, b, c, d, ..] = field
            && flags & HAS_MTIME != 0
        {
            let secs = u32::from_le_bytes([*a, *b, *c, *d]);
            return Some(SystemTime::UNIX_EPOCH + Duration::from_secs(secs.into()));
        }
        extra = next;
    }
    None
}

/// The DOS date of an entry has no time zone.
fn local_time(date: zip::DateTime) -> Option<SystemTime> {
    let day = chrono::NaiveDate::from_ymd_opt(
        date.year().into(),
        date.month().into(),
        date.day().into(),
    )?;
    let time = day.and_hms_opt(date.hour().into(), date.minute().into(), date.second().into())?;
    Some(time.and_local_timezone(chrono::Local).earliest()?.into())
}

/// What it means that an entry refuses the password when the whole archive was asked for, and
/// `verified` bytes before it have matched their checksums. For an AES entry that opened and has
/// wrong content, `damage` is its error: the answer, unless other entries refuse the password and
/// none proves it. Then this entry only opened by chance.
fn refused<R: Read + Seek>(
    archive: &mut ZipArchive<R>,
    verified: u64,
    damage: Option<RustyRarError>,
    password: Option<&str>,
    tracker: &ProgressTracker,
    cancel: &CancelToken,
) -> RustyRarError {
    if verified >= PASSWORD_CHECK_LEN {
        return damage.unwrap_or_else(|| entry_refused("ZIP"));
    }
    let _phase = tracker.enter_phase(ProgressPhase::CheckingPassword);
    let result = encrypted_files(archive).and_then(|encrypted| {
        check_password(archive, encrypted, false, password, cancel, MAX_PASSWORD_CHECK_BYTES)
    });
    match (result, damage) {
        // A wrong password, or something else than the archive.
        (Err(e), _) if !matches!(e, RustyRarError::Damaged(_)) => e,
        (_, Some(damage)) => damage,
        // The entry is not among the smallest, which prove the password.
        (Ok(true), None) => entry_refused("ZIP"),
        (Ok(false), None) => RustyRarError::InvalidPassword,
        (Err(e), None) => e,
    }
}

pub fn test_zip(
    archive_path: &Path,
    password: Option<&str>,
    tracker: &ProgressTracker,
    cancel: &CancelToken,
) -> Result<TestSummary, RustyRarError> {
    cancel.check()?;
    let vol_set = resolve_volume_set(archive_path)?;
    let mut archive = open_archive(MultiVolumeReader::open(&vol_set)?)?;
    let total_files = archive.len() as u64;
    tracker.set_totals(total_files, 0);
    let mut tested = 0u64;
    let mut bytes = 0u64;
    // How much content has shown that the password is right.
    let mut verified = 0u64;

    for i in 0..archive.len() {
        cancel.check()?;
        let entry = open_entry(&mut archive, i, password);
        if matches!(entry, Err(RustyRarError::InvalidPassword)) {
            drop(entry);
            return Err(refused(&mut archive, verified, None, password, tracker, cancel));
        }
        let mut entry = entry?;
        let raw_name = entry.name().map_err(zip_error)?.into_owned();
        let _ = normalize_archive_entry_path(&raw_name)?;
        tracker.set_current_file(&raw_name);
        if !entry.is_dir() {
            let mut sink = TrackedWriter::new(io::sink(), tracker, cancel);
            let encrypted = entry.encrypted();
            let copied = io::copy(&mut entry, &mut sink).map_err(reading_error);
            drop(entry);
            let copied = match copied {
                Err(e @ RustyRarError::Damaged(_)) if encrypted => {
                    let damage = (!is_old_locked(&mut archive, i)?).then_some(e);
                    return Err(refused(&mut archive, verified, damage, password, tracker, cancel));
                }
                result => result?,
            };
            bytes = bytes.saturating_add(copied);
            if encrypted {
                verified = verified.saturating_add(copied);
            }
            tested += 1;
            tracker.inc_files(1);
        }
    }

    tracker.finish();
    Ok(TestSummary {
        archive_path: vol_set.first_volume,
        format: ArchiveFormat::Zip,
        files_tested: tested,
        bytes_verified: bytes,
        elapsed_ms: tracker.elapsed().as_millis() as u64,
        ok: true,
    })
}

pub fn preview_zip(
    archive_path: &Path,
    entry_path: &str,
    password: Option<&str>,
) -> Result<PreviewContent, RustyRarError> {
    let target_norm = normalize_archive_entry_path(entry_path)?;
    let max_bytes = max_preview_bytes_for_entry(&target_norm);
    let vol_set = resolve_volume_set(archive_path)?;
    let mut archive = open_archive(MultiVolumeReader::open(&vol_set)?)?;

    // Like when extracting, the last entry of a name wins, and the place in the index of the archive
    // tells the order. A file goes before a folder.
    let mut last: Option<((bool, u64), usize)> = None;
    for i in 0..archive.len() {
        let name_matches = matches!(
            archive.name_for_index(i),
            Some(Ok(n)) if normalize_archive_entry_path(n.as_ref()).is_ok_and(|norm| norm == target_norm)
        );
        if name_matches {
            let entry = archive.by_index_data(i).map_err(zip_error)?;
            last = last.max(Some(((!entry.is_dir(), entry.central_header_start()), i)));
        }
    }
    let Some(((is_file, _), i)) = last else {
        return Err(RustyRarError::EntryNotFound(entry_path.to_owned()));
    };
    if !is_file {
        return Err(RustyRarError::InvalidInput(
            "cannot preview a directory entry".to_owned(),
        ));
    }

    let entry = open_entry(&mut archive, i, password)?;
    let total = entry.size();
    let mut buf = Vec::new();
    let read = entry.take((max_bytes + 1) as u64).read_to_end(&mut buf).map_err(reading_error);
    if is_old_locked(&mut archive, i)? {
        if matches!(read, Err(RustyRarError::Damaged(_))) {
            return Err(RustyRarError::InvalidPassword);
        }
        // The checksum is at the end. Other entries can have another password.
        if buf.len() > max_bytes {
            let cancel = CancelToken::new();
            let entry = vec![(total, i)];
            let limit = MAX_PASSWORD_CHECK_BYTES;
            if !check_password(&mut archive, entry, false, password, &cancel, limit)? {
                return Err(password_unchecked(entry_path));
            }
        }
    }
    read?;
    Ok(build_preview(&target_norm, &buf, total))
}

fn open_archive(
    reader: MultiVolumeReader,
) -> Result<ZipArchive<BufReader<MultiVolumeReader>>, RustyRarError> {
    ZipArchive::new(BufReader::new(reader)).map_err(zip_error)
}

/// Turn an error from reading an archive into ours. Not for errors from creating one.
fn zip_error(err: ZipError) -> RustyRarError {
    let damaged = |err: ZipError| RustyRarError::Damaged(RustyRarError::Zip(err).to_string());
    match err {
        ZipError::InvalidPassword => RustyRarError::InvalidPassword,
        ZipError::UnsupportedArchive(msg) if msg.to_ascii_lowercase().contains("password") => {
            RustyRarError::PasswordRequired
        }
        ZipError::InvalidArchive(_) | ZipError::FileNotFound => damaged(err),
        ZipError::Io(e) => match read_problem(&e) {
            ReadProblem::Damage => damaged(ZipError::Io(e)),
            ReadProblem::Unsupported(what) => RustyRarError::UnsupportedFormat(what),
            ReadProblem::Disk => ZipError::Io(e).into(),
        },
        other => other.into(),
    }
}

fn format_zip_time(dt: Option<zip::DateTime>) -> Option<String> {
    let dt = dt?;
    Some(format!(
        "{:04}-{:02}-{:02} {:02}:{:02}:{:02}",
        dt.year(),
        dt.month(),
        dt.day(),
        dt.hour(),
        dt.minute(),
        dt.second()
    ))
}

pub fn build_rayon_pool(threads: usize) -> Result<rayon::ThreadPool, RustyRarError> {
    // The C interface knows the threads of this crate by their name.
    let mut builder = rayon::ThreadPoolBuilder::new().thread_name(|_| THREAD_NAME.to_owned());
    if threads > 0 {
        builder = builder.num_threads(threads);
    }
    builder
        .build()
        .map_err(|e| RustyRarError::Other(format!("failed to initialize worker pool: {e}")))
}
