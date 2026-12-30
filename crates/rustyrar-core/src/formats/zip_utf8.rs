//! Saves a copy of a ZIP archive whose entry names are all stored as UTF-8.

use std::fs;
use std::io::{BufReader, Read, Seek};
use std::path::Path;

use zip::{ZipArchive, ZipWriter};

use crate::RustyRarError;
use crate::formats::Cancellable;
use crate::formats::add::pass_on_mark;
use crate::formats::zip_fmt::zip_error;
use crate::formats::zip_names::{decode_entry_names, needs_utf8_name};
use crate::model::{ArchiveFormat, NameEncoding, OperationSummary};
use crate::progress::{CancelToken, ProgressTracker};
use crate::volume::{ArchiveSink, MultiVolumeReader, check_free, resolve_volume_set};

/// Copies the archive to `output`. Only the names change: the compressed data is copied as it is,
/// so encrypted entries need no password. The original archive is not touched, and another file at
/// `output` is replaced only with `overwrite`.
pub fn save_zip_with_utf8_names(
    archive_path: &Path,
    output: &Path,
    encoding: NameEncoding,
    overwrite: bool,
    tracker: &ProgressTracker,
    cancel: &CancelToken,
) -> Result<OperationSummary, RustyRarError> {
    let vol_set = resolve_volume_set(archive_path)?;
    let replaces_archive = fs::canonicalize(output).is_ok_and(|output| {
        vol_set.volumes.iter().any(|v| fs::canonicalize(v).is_ok_and(|v| v == output))
    });
    if replaces_archive {
        return Err(RustyRarError::InvalidInput(
            "the copy needs another file name than the archive".to_owned(),
        ));
    }

    if !overwrite {
        check_free(output, false)?;
    }

    // Copying and checking both read the archive, so this reader stops both of them.
    let reader = Cancellable::new(MultiVolumeReader::open(&vol_set)?, cancel);
    let mut source = ZipArchive::new(BufReader::new(reader)).map_err(zip_error)?;
    let names = decode_entry_names(&source, encoding)?.names;
    let mut total = 0u64;
    for i in 0..source.len() {
        total = total.saturating_add(source.by_index_data(i)?.compressed_size());
    }
    tracker.set_totals(names.len() as u64, total);

    // Written next to the target and renamed when it is complete and checked.
    let mut writer = ZipWriter::new(ArchiveSink::create(output, None, overwrite)?);
    writer.set_raw_comment(source.comment().into())?;
    for (i, name) in names.iter().enumerate() {
        cancel.check()?;
        tracker.set_current_file(name);
        let rename = needs_utf8_name(&source.by_index_data(i)?);
        let entry = source.by_index_raw(i)?;
        let size = entry.compressed_size();
        if rename {
            writer.raw_copy_file_rename(entry, name)?;
        } else {
            writer.raw_copy_file(entry)?;
        }
        tracker.inc_bytes(size);
        tracker.inc_files(1);
    }
    let mut sink = writer.finish()?;
    let mut skipped = Vec::new();
    let copy = Cancellable::new(sink.temp()?.reopen()?, cancel);
    check_copy(&mut source, &names, BufReader::new(copy))?;
    // The copy gets the permissions of the archive, also if it replaces another file.
    #[cfg(unix)]
    {
        let permissions = fs::metadata(&vol_set.first_volume)?.permissions();
        sink.temp()?.as_file().set_permissions(permissions)?;
    }
    // Counted before the file gets its final name.
    pass_on_mark(&vol_set.volumes, &mut sink, output, tracker, &mut skipped)?;
    let (output_path, volume_count) = sink.commit(cancel, &mut skipped)?;

    tracker.finish();
    let snap = tracker.snapshot();
    Ok(OperationSummary {
        output_path,
        format: ArchiveFormat::Zip,
        files_processed: snap.files_done,
        bytes_processed: snap.bytes_done,
        elapsed_ms: snap.elapsed_ms,
        average_speed_mb_s: snap.speed_mb_s,
        volume_count,
        skipped,
        unmarked_files: tracker.unmarked_files(),
    })
}

/// Reads the copy back: same entries, same packed bytes, and the names that were asked for.
fn check_copy<R: Read + Seek, C: Read + Seek>(
    source: &mut ZipArchive<R>,
    names: &[String],
    copy: BufReader<C>,
) -> Result<(), RustyRarError> {
    let mut copy = ZipArchive::new(copy)?;
    let same_names = copy.len() == names.len()
        && decode_entry_names(&copy, NameEncoding::Auto)?.names == names;
    let mut same = same_names;
    for i in 0..names.len() {
        if !same {
            break;
        }
        let mut a = source.by_index_raw(i)?;
        let mut b = copy.by_index_raw(i)?;
        same = a.crc32() == b.crc32()
            && a.size() == b.size()
            && a.compressed_size() == b.compressed_size()
            && same_bytes(&mut a, &mut b)?;
    }
    if same {
        Ok(())
    } else {
        Err(RustyRarError::Other(
            "the copy does not match the archive, so it was not saved".to_owned(),
        ))
    }
}

fn same_bytes(a: &mut impl Read, b: &mut impl Read) -> std::io::Result<bool> {
    let (mut left, mut right) = (vec![0u8; 64 * 1024], vec![0u8; 64 * 1024]);
    loop {
        let n = a.read(&mut left)?;
        if n == 0 {
            return Ok(b.read(&mut right[..1])? == 0);
        }
        if b.read_exact(&mut right[..n]).is_err() || left[..n] != right[..n] {
            return Ok(false);
        }
    }
}
