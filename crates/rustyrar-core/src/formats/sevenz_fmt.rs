use sevenz_rust::lzma::LZMA2Options;
use sevenz_rust::{
    AesEncoderOptions, Password, SevenZArchiveEntry, SevenZMethodConfiguration, SevenZReader,
    SevenZWriter,
};
use std::fs::{self, File};
use std::io::{self, Read, Write};
use std::path::Path;

use crate::extract_out::{EntryMeta, Extractor};
use crate::formats::{
    InputFile, Inputs, ItemKind, WholeEntry, add_symlink, build_listing_from_volumes,
    collect_input_items, from_windows_time, is_symlink_mode, make_entry, matches_selection,
    read_link_target,
};
use crate::model::{
    ArchiveFormat, ArchiveListing, CompressionLevel, OperationSummary, PreviewContent, TestSummary,
};
use crate::preview::{build_preview, max_preview_bytes_for_entry};
use crate::progress::{CancelToken, ProgressTracker, TrackedReader, TrackedWriter};
use crate::security::normalize_archive_entry_path;
use crate::volume::{ArchiveSink, MultiVolumeReader, resolve_volume_set};
use crate::RustyRarError;

pub fn list_7z(path: &Path, password: Option<&str>) -> Result<ArchiveListing, RustyRarError> {
    let vol_set = resolve_volume_set(path)?;
    let pw = password.map(Password::from).unwrap_or_else(Password::empty);
    let mv = MultiVolumeReader::open(&vol_set)?;
    let reader = SevenZReader::new(mv, vol_set.total_size, pw)
        .map_err(|e| map_7z_error(e, password.is_some()))?;
    let archive_encrypted = reader.archive().folders.iter().any(|fold| {
        fold.coders
            .iter()
            .any(|c| c.decompression_method_id() == [0x06, 0xf1, 0x07, 0x01])
    });
    let mut entries = Vec::with_capacity(reader.archive().files.len());

    for f in &reader.archive().files {
        if f.name().is_empty() {
            continue;
        }
        if let Ok(norm) = normalize_archive_entry_path(f.name()) {
            if norm.is_empty() {
                continue;
            }
            let modified = if f.has_last_modified_date {
                Some(format!("{:?}", f.last_modified_date))
            } else {
                None
            };
            entries.push(make_entry(
                &norm,
                f.is_directory(),
                f.size,
                None,
                modified,
                archive_encrypted && !f.is_directory(),
                Some("7z/LZMA2".to_owned()),
                if f.has_crc { Some(f.crc as u32) } else { None },
            )?);
        }
    }

    build_listing_from_volumes(&vol_set, ArchiveFormat::SevenZ, entries)
}

pub fn create_7z(
    inputs: &[std::path::PathBuf],
    output_path: &Path,
    level: CompressionLevel,
    password: Option<&str>,
    volume_size: Option<u64>,
    tracker: &ProgressTracker,
    cancel: &CancelToken,
) -> Result<OperationSummary, RustyRarError> {
    cancel.check()?;

    let Inputs { items, mut total_bytes, mut skipped } =
        collect_input_items(inputs, output_path)?;
    // The writer stores what a link to a file points to, and cannot store any other link.
    for item in &items {
        if matches!(item.kind, ItemKind::Symlink(_)) {
            match fs::metadata(&item.disk_path) {
                Ok(target) if target.is_file() => {
                    total_bytes = total_bytes.saturating_add(target.len());
                }
                _ => {
                    return Err(RustyRarError::InvalidInput(format!(
                        "7Z cannot store the link '{}', which does not lead to a file",
                        item.disk_path.display()
                    )));
                }
            }
        }
    }
    let file_count = items.iter().filter(|i| !i.is_dir()).count() as u64;
    tracker.set_totals(file_count, total_bytes);

    let sink = ArchiveSink::create(output_path, volume_size)?;
    let mut writer = SevenZWriter::new(sink).map_err(|e| map_7z_error(e, false))?;
    // sevenz-rust can read the COPY method but not write it, so `Store` uses the lowest LZMA2
    // preset instead of failing.
    let base_method: SevenZMethodConfiguration =
        LZMA2Options::with_preset(level.sevenz_level()).into();

    if let Some(pw) = password {
        writer.set_content_methods(vec![
            AesEncoderOptions::new(Password::from(pw)).into(),
            base_method,
        ]);
    } else {
        writer.set_content_methods(vec![base_method]);
    }

    for item in items {
        cancel.check()?;
        tracker.set_current_file(&item.archive_path);
        let entry = SevenZArchiveEntry::from_path(&item.disk_path, item.archive_path.clone());
        if item.is_dir() {
            writer
                .push_archive_entry::<File>(entry, None)
                .map_err(|e| map_7z_error(e, false))?;
        } else {
            let mut input = InputFile::open(&item.disk_path)?;
            let data = TrackedReader::new(&mut input, tracker, cancel);
            let pushed = writer.push_archive_entry(entry, Some(data)).map(drop);
            // The library keeps only the text of an error.
            if let Some(error) = input.take_error() {
                return Err(error.into());
            }
            pushed.map_err(|e| map_7z_error(e, false))?;
            input.report_changes(&item.archive_path, &mut skipped)?;
            tracker.inc_files(1);
        }
    }

    let sink = writer.finish()?;
    let (final_path, volume_count) = sink.commit()?;
    tracker.finish();
    let snap = tracker.snapshot();
    Ok(OperationSummary {
        output_path: final_path,
        format: ArchiveFormat::SevenZ,
        files_processed: snap.files_done,
        bytes_processed: snap.bytes_done,
        elapsed_ms: snap.elapsed_ms,
        average_speed_mb_s: snap.speed_mb_s,
        volume_count,
        skipped,
    })
}

pub fn extract_7z(
    archive_path: &Path,
    password: Option<&str>,
    selected: &[String],
    ex: &Extractor<'_>,
) -> Result<(), RustyRarError> {
    let vol_set = resolve_volume_set(archive_path)?;
    let pw = password.map(Password::from).unwrap_or_else(Password::empty);
    let mv = MultiVolumeReader::open(&vol_set)?;
    let mut reader = SevenZReader::new(mv, vol_set.total_size, pw)
        .map_err(|e| map_7z_error(e, password.is_some()))?;

    let total_files = reader
        .archive()
        .files
        .iter()
        .filter(|f| !f.is_directory())
        .count() as u64;
    let total_bytes: u64 = reader.archive().files.iter().map(|f| f.size).sum();
    ex.tracker.set_totals(total_files, total_bytes);

    // The library takes only its own error type, and with a password it reports every I/O error as
    // a wrong password. So errors that do not come from reading the archive are kept here.
    let mut failed = None;
    let mut buf = vec![0u8; 64 * 1024];
    let result = reader.for_each_entries(|entry, r| {
        let mut keep = |e: RustyRarError| {
            failed = Some(e);
            sevenz_rust::Error::other("extraction stopped")
        };
        ex.cancel.check().map_err(&mut keep)?;
        let raw_name = entry.name();
        let norm = normalize_archive_entry_path(raw_name).map_err(&mut keep)?;
        let mut data = WholeEntry::new(r, entry.size);
        if norm.is_empty() || !matches_selection(&norm, selected) {
            io::copy(&mut data, &mut io::sink())?;
            return Ok(true);
        }

        let meta = entry_meta(entry);
        if entry.is_directory() {
            ex.dir(raw_name, meta).map_err(&mut keep)?;
        } else if is_symlink_mode(meta.mode) {
            let target = read_link_target(&mut data)?;
            add_symlink(ex, raw_name, target).map_err(&mut keep)?;
        } else if let Some(mut out) = ex.file(raw_name, meta).map_err(&mut keep)? {
            loop {
                let n = data.read(&mut buf)?;
                if n == 0 {
                    break;
                }
                out.write_all(&buf[..n]).map_err(|e| keep(e.into()))?;
            }
            out.commit().map_err(&mut keep)?;
        }
        // The next entry starts where this one ends, so read what was skipped.
        io::copy(&mut data, &mut io::sink())?;
        Ok(true)
    });
    match failed {
        Some(e) => Err(e),
        None => result.map_err(|e| map_7z_error(e, password.is_some())),
    }
}

fn entry_meta(entry: &SevenZArchiveEntry) -> EntryMeta {
    // 7-Zip on Unix sets this bit and puts the mode in the high half.
    const UNIX_MODE: u32 = 0x8000;
    let attributes = entry.windows_attributes();
    EntryMeta {
        mode: (entry.has_windows_attributes && attributes & UNIX_MODE != 0)
            .then_some(attributes >> 16),
        modified: entry
            .has_last_modified_date
            .then(|| from_windows_time(entry.last_modified_date().to_raw()))
            .flatten(),
    }
}

pub fn test_7z(
    archive_path: &Path,
    password: Option<&str>,
    tracker: &ProgressTracker,
    cancel: &CancelToken,
) -> Result<TestSummary, RustyRarError> {
    cancel.check()?;
    let vol_set = resolve_volume_set(archive_path)?;
    let pw = password.map(Password::from).unwrap_or_else(Password::empty);
    let mv = MultiVolumeReader::open(&vol_set)?;
    let mut reader = SevenZReader::new(mv, vol_set.total_size, pw)
        .map_err(|e| map_7z_error(e, password.is_some()))?;
    let mut tested = 0u64;
    let mut bytes = 0u64;

    reader
        .for_each_entries(|entry, r| {
            if cancel.is_cancelled() {
                return Err(sevenz_rust::Error::other("operation cancelled"));
            }
            let _ = normalize_archive_entry_path(entry.name())
                .map_err(|e| sevenz_rust::Error::other(e.to_string()))?;
            tracker.set_current_file(entry.name());
            if !entry.is_directory() {
                let mut sink = TrackedWriter::new(io::sink(), tracker, cancel);
                bytes = bytes.saturating_add(io::copy(r, &mut sink)?);
                tested += 1;
                tracker.inc_files(1);
            }
            Ok(true)
        })
        .map_err(|e| {
            if cancel.is_cancelled() {
                RustyRarError::Cancelled
            } else {
                map_7z_error(e, password.is_some())
            }
        })?;

    tracker.finish();
    Ok(TestSummary {
        archive_path: vol_set.first_volume,
        format: ArchiveFormat::SevenZ,
        files_tested: tested,
        bytes_verified: bytes,
        elapsed_ms: tracker.elapsed().as_millis() as u64,
        ok: true,
    })
}

pub fn preview_7z(
    archive_path: &Path,
    entry_path: &str,
    password: Option<&str>,
) -> Result<PreviewContent, RustyRarError> {
    let target_norm = normalize_archive_entry_path(entry_path)?;
    let max_bytes = max_preview_bytes_for_entry(&target_norm);
    let vol_set = resolve_volume_set(archive_path)?;
    let pw = password.map(Password::from).unwrap_or_else(Password::empty);
    let mv = MultiVolumeReader::open(&vol_set)?;
    let mut reader = SevenZReader::new(mv, vol_set.total_size, pw)
        .map_err(|e| map_7z_error(e, password.is_some()))?;
    let mut found: Option<PreviewContent> = None;

    reader
        .for_each_entries(|entry, r| {
            if let Ok(norm) = normalize_archive_entry_path(entry.name()) {
                if norm == target_norm && !entry.is_directory() {
                    let mut buf = Vec::new();
                    r.take((max_bytes + 1) as u64).read_to_end(&mut buf)?;
                    found = Some(build_preview(&norm, &buf, entry.size));
                    return Ok(false);
                }
            }
            if !entry.is_directory() {
                io::copy(r, &mut io::sink())?;
            }
            Ok(true)
        })
        .map_err(|e| map_7z_error(e, password.is_some()))?;

    found.ok_or_else(|| RustyRarError::EntryNotFound(entry_path.to_owned()))
}

fn map_7z_error(err: sevenz_rust::Error, has_password: bool) -> RustyRarError {
    let msg = err.to_string();
    let lower = msg.to_ascii_lowercase();
    if lower.contains("password") || lower.contains("maybe bad password") {
        if has_password {
            RustyRarError::InvalidPassword
        } else {
            RustyRarError::PasswordRequired
        }
    } else if lower.contains("unsafe") || lower.contains("traversal") {
        RustyRarError::UnsafePath {
            entry: String::new(),
            reason: msg,
        }
    } else {
        RustyRarError::SevenZ(msg)
    }
}
