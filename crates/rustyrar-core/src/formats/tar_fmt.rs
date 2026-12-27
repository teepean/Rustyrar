use flate2::Compression;
use flate2::bufread::GzDecoder;
use flate2::write::GzEncoder;
use std::fs;
use std::io::{self, BufRead, BufReader, Read, Write};
use std::path::Path;
use std::time::{Duration, SystemTime};
use tar::{Archive, Builder};

use crate::extract_out::{EntryMeta, Extractor};
use crate::formats::{
    ArchiveData, Cancellable, EXTRA_DATA, InputFile, InputItem, Inputs, ItemKind, Listed,
    collect_input_items, format_unix_timestamp, from_io, input_error, make_entry,
    matches_selection, reading_error,
    tar_sparse::{self, Sparse},
    unix_seconds,
};
use crate::model::{
    ArchiveFormat, ArchiveListing, CompressionLevel, LinkKind, OperationSummary, PreviewContent,
    SkippedEntry, TestSummary,
};
use crate::preview::{build_preview, max_preview_bytes_for_entry};
use crate::progress::{CancelToken, ProgressTracker, TrackedReader, TrackedWriter};
use crate::security::normalize_archive_entry_path;
use crate::volume::{ArchiveSink, MultiVolumeReader, resolve_volume_set};
use crate::RustyRarError;

const GZIP_MAGIC: [u8; 2] = [0x1f, 0x8b];

/// Decodes all members of a gzip file. `flate2::MultiGzDecoder` does that too, but fails on
/// anything else that follows the last one. Here zeros are skipped, and other data ends the file.
pub(crate) struct GzReader<R> {
    /// `None` once the file has ended. The start of a later member is already read when it is
    /// recognised, so it is put back in front.
    member: Option<GzDecoder<io::Chain<&'static [u8], BufReader<Uninterrupted<R>>>>>,
    /// The first error. It is given again if reading goes on, so that it cannot look like the end.
    failed: Option<io::ErrorKind>,
    /// Whether data other than zeros was found after the last member.
    has_extra_data: bool,
}

impl<R: Read> GzReader<R> {
    pub fn new(reader: R) -> Self {
        let reader = BufReader::new(Uninterrupted(reader));
        Self {
            member: Some(GzDecoder::new([].as_slice().chain(reader))),
            failed: None,
            has_extra_data: false,
        }
    }

    /// The date in the header of the current member.
    fn modified(&self) -> Option<SystemTime> {
        self.member.as_ref()?.header()?.mtime_as_datetime()
    }

    fn read_members(&mut self, buf: &mut [u8]) -> io::Result<usize> {
        while let Some(member) = &mut self.member {
            let n = member.read(buf)?;
            // At its end the checksum of the member was right.
            if n > 0 || !self.next_member()? {
                return Ok(n);
            }
        }
        Ok(0)
    }

    /// Go to the next member. False if there is none.
    fn next_member(&mut self) -> io::Result<bool> {
        let Some(member) = self.member.take() else {
            return Ok(false);
        };
        let (_, mut reader) = member.into_inner().into_inner();
        loop {
            let next = reader.fill_buf()?;
            if next.is_empty() {
                return Ok(false);
            }
            let zeros = next.iter().take_while(|b| **b == 0).count();
            let only_zeros = zeros == next.len();
            reader.consume(zeros);
            if !only_zeros {
                break;
            }
        }
        // One byte at a time, since the buffer can end between them.
        for byte in GZIP_MAGIC {
            if reader.fill_buf()?.first() != Some(&byte) {
                self.has_extra_data = true;
                return Ok(false);
            }
            reader.consume(1);
        }
        self.member = Some(GzDecoder::new(GZIP_MAGIC.as_slice().chain(reader)));
        Ok(true)
    }
}

impl<R: Read> Read for GzReader<R> {
    fn read(&mut self, buf: &mut [u8]) -> io::Result<usize> {
        if let Some(kind) = self.failed {
            return Err(kind.into());
        }
        if buf.is_empty() {
            return Ok(0);
        }
        self.read_members(buf).inspect_err(|e| self.failed = Some(e.kind()))
    }
}

/// Repeats a read that a signal has interrupted. The steps of `GzReader` cannot be repeated.
struct Uninterrupted<R>(R);

impl<R: Read> Read for Uninterrupted<R> {
    fn read(&mut self, buf: &mut [u8]) -> io::Result<usize> {
        loop {
            match self.0.read(buf) {
                Err(e) if e.kind() == io::ErrorKind::Interrupted => {}
                result => return result,
            }
        }
    }
}

/// Reads what follows the end marker of a TAR. The checksum of the compressed data comes last.
/// Returns whether there was anything but zeros.
fn read_rest(mut reader: impl Read, cancel: &CancelToken) -> Result<bool, RustyRarError> {
    let mut buf = vec![0; 64 * 1024];
    let mut has_data = false;
    loop {
        cancel.check()?;
        match reader.read(&mut buf) {
            Ok(0) => return Ok(has_data),
            Ok(n) => has_data |= buf[..n].iter().any(|byte| *byte != 0),
            Err(e) if e.kind() == io::ErrorKind::Interrupted => {}
            Err(e) => return Err(reading_error(e)),
        }
    }
}

/// The name of an entry. For a file, also how it is stored if it has holes.
fn name_of<R: Read>(
    entry: &mut tar::Entry<'_, R>,
) -> Result<(String, Option<Sparse>), RustyRarError> {
    let kind = entry.header().entry_type();
    let is_file = !(kind.is_dir()
        || kind.is_symlink()
        || kind.is_hard_link()
        || kind.is_character_special()
        || kind.is_block_special()
        || kind.is_fifo());
    let mut sparse = if is_file { Sparse::of(entry).map_err(reading_error)? } else { None };
    let name = match sparse.as_mut().and_then(|sparse| sparse.name.take()) {
        Some(name) => name,
        None => entry.path().map_err(reading_error)?.to_string_lossy().into_owned(),
    };
    Ok((name, sparse))
}

/// The size of a file when it is extracted.
fn real_size<R: Read>(entry: &tar::Entry<'_, R>, sparse: Option<&Sparse>) -> u64 {
    sparse.and_then(|sparse| sparse.size).unwrap_or_else(|| entry.size())
}

pub fn list_tar(
    path: &Path,
    format: ArchiveFormat,
    cancel: &CancelToken,
) -> Result<ArchiveListing, RustyRarError> {
    cancel.check()?;
    let vol_set = resolve_volume_set(path)?;
    let open = || -> Result<_, RustyRarError> {
        Ok(Cancellable::new(MultiVolumeReader::open(&vol_set)?, cancel))
    };
    let mut listed = Listed::default();
    match format {
        ArchiveFormat::Tar => read_tar_entries(BufReader::new(open()?), &mut listed)?,
        // A little of the file can unpack to very much, so what comes out is looked at too.
        ArchiveFormat::TarGz => {
            read_tar_entries(Cancellable::new(GzReader::new(open()?), cancel), &mut listed)?;
        }
        ArchiveFormat::TarZst => {
            let decoder = zstd::stream::read::Decoder::new(BufReader::new(open()?))?;
            read_tar_entries(Cancellable::new(decoder, cancel), &mut listed)?;
        }
        ArchiveFormat::Gz => {
            let archive_size = vol_set.total_size;
            if let Some(name) = listed.path(&gzip_inner_name(&vol_set.logical_archive_path)) {
                let entry = make_entry(
                    &name,
                    false,
                    archive_size,
                    Some(archive_size),
                    None,
                    false,
                    Some("GZip".to_owned()),
                    None,
                )?;
                // The size at the end of the file has only 32 bits, and is that of the last member.
                listed.push(entry, true, None);
            }
        }
        _ => return Err(RustyRarError::UnsupportedFormat(path.display().to_string())),
    }
    listed.finish(&vol_set, format)
}

fn read_tar_entries<R: Read>(reader: R, listed: &mut Listed) -> Result<(), RustyRarError> {
    let mut archive = Archive::new(reader);

    for entry_res in archive.entries()? {
        let mut entry = entry_res.map_err(reading_error)?;
        if entry.header().entry_type().is_pax_global_extensions() {
            continue;
        }
        let (raw_path, sparse) = name_of(&mut entry)?;
        if raw_path.is_empty() || raw_path == "." || raw_path == "./" {
            continue;
        }
        let Some(norm) = listed.path(&raw_path) else {
            continue;
        };
        let header = entry.header();
        let kind = header.entry_type();
        let link_kind = match kind {
            _ if kind.is_symlink() => Some(LinkKind::Symbolic),
            _ if kind.is_hard_link() => Some(LinkKind::Hard),
            _ => None,
        };
        let target = |kind| {
            let target = entry.link_name_bytes();
            (kind, target.map(|target| String::from_utf8_lossy(&target).into_owned()))
        };
        let listed_entry = make_entry(
            &norm,
            kind.is_dir(),
            real_size(&entry, sparse.as_ref()),
            None,
            header.mtime().ok().and_then(format_unix_timestamp),
            false,
            Some("TAR".to_owned()),
            None,
        )?;
        let size_unknown = sparse.as_ref().is_some_and(|sparse| sparse.size.is_none());
        listed.push(listed_entry, size_unknown, link_kind.map(target));
    }

    Ok(())
}

pub fn create_tar_or_gz(
    inputs: &[std::path::PathBuf],
    output_path: &Path,
    format: ArchiveFormat,
    level: CompressionLevel,
    volume_size: Option<u64>,
    overwrite: bool,
    tracker: &ProgressTracker,
    cancel: &CancelToken,
) -> Result<OperationSummary, RustyRarError> {
    cancel.check()?;

    match format {
        ArchiveFormat::Gz => {
            let one_file = || {
                RustyRarError::InvalidInput(
                    "single-stream .gz requires exactly one input file (use .tar.gz for folders or multiple files)"
                        .to_owned(),
                )
            };
            let [src] = inputs else {
                return Err(one_file());
            };
            if fs::metadata(src).map_err(|e| input_error(src, e))?.is_dir() {
                return Err(one_file());
            }
            let mut input = InputFile::open(src)?;
            let total = input.size();
            let name = src.file_name().unwrap_or_default().to_string_lossy().into_owned();
            let mut skipped = Vec::new();
            tracker.set_totals(1, total);
            tracker.set_current_file(&name);

            let sink = ArchiveSink::create(output_path, volume_size, overwrite)?;
            let mut encoder = GzEncoder::new(sink, Compression::new(level.gzip_level()));
            let mut reader = TrackedReader::new(BufReader::new(&mut input), tracker, cancel);
            io::copy(&mut reader, &mut encoder)?;
            input.report_changes(&name, &mut skipped)?;
            tracker.inc_files(1);
            let sink = encoder.finish()?;
            let (final_path, volume_count) = sink.commit(cancel, &mut skipped)?;
            tracker.finish();

            let snap = tracker.snapshot();
            Ok(OperationSummary {
                output_path: final_path,
                format,
                files_processed: 1,
                bytes_processed: total,
                elapsed_ms: snap.elapsed_ms,
                average_speed_mb_s: snap.speed_mb_s,
                volume_count,
                skipped,
            })
        }
        ArchiveFormat::Tar | ArchiveFormat::TarGz => {
            let Inputs { items, total_bytes, mut skipped } =
                collect_input_items(inputs, output_path, volume_size.is_some())?;
            let file_count = items.iter().filter(|i| !i.is_dir()).count() as u64;
            tracker.set_totals(file_count, total_bytes);

            let sink = ArchiveSink::create(output_path, volume_size, overwrite)?;
            let (final_path, volume_count) = if format == ArchiveFormat::TarGz {
                let encoder = GzEncoder::new(sink, Compression::new(level.gzip_level()));
                let mut builder = Builder::new(encoder);
                write_tar_items(&mut builder, &items, &mut skipped, tracker, cancel)?;
                let encoder = builder.into_inner()?;
                let sink = encoder.finish()?;
                sink.commit(cancel, &mut skipped)?
            } else {
                let mut builder = Builder::new(sink);
                write_tar_items(&mut builder, &items, &mut skipped, tracker, cancel)?;
                let sink = builder.into_inner()?;
                sink.commit(cancel, &mut skipped)?
            };

            tracker.finish();
            let snap = tracker.snapshot();
            Ok(OperationSummary {
                output_path: final_path,
                format,
                files_processed: snap.files_done,
                bytes_processed: snap.bytes_done,
                elapsed_ms: snap.elapsed_ms,
                average_speed_mb_s: snap.speed_mb_s,
                volume_count,
                skipped,
            })
        }
        _ => Err(RustyRarError::UnsupportedFormat(output_path.display().to_string())),
    }
}

pub fn write_tar_items<W: Write>(
    builder: &mut Builder<W>,
    items: &[InputItem],
    skipped: &mut Vec<SkippedEntry>,
    tracker: &ProgressTracker,
    cancel: &CancelToken,
) -> Result<(), RustyRarError> {
    for item in items {
        cancel.check()?;
        tracker.set_current_file(&item.archive_path);
        let path = item.disk_path.as_path();
        let failed = |e| input_error(path, e);
        match &item.kind {
            ItemKind::Dir => {
                let meta = fs::metadata(path).map_err(failed)?;
                let mut header = tar_header(&meta, item);
                builder.append_data(&mut header, &item.archive_path, io::empty())?;
            }
            ItemKind::Symlink(target) => {
                let meta = fs::symlink_metadata(path).map_err(failed)?;
                let mut header = tar_header(&meta, item);
                append_symlink(builder, &mut header, &item.archive_path, target)?;
                tracker.inc_files(1);
            }
            ItemKind::File => {
                let mut input = InputFile::open(path)?;
                let mut header = tar_header(&input.metadata()?, item);
                header.set_size(input.size());
                let mut data = TrackedReader::new(&mut input, tracker, cancel);
                builder.append_data(&mut header, &item.archive_path, &mut data)?;
                input.report_changes(&item.archive_path, skipped)?;
                tracker.inc_files(1);
            }
        }
    }
    Ok(())
}

/// Like `Builder::append_link`, which rewrites targets such as `a//b/./c/`.
fn append_symlink<W: Write>(
    builder: &mut Builder<W>,
    header: &mut tar::Header,
    name: &str,
    target: &Path,
) -> io::Result<()> {
    let target = target.as_os_str().as_encoded_bytes();
    let room = header.as_old().linkname.len();
    if target.len() > room {
        // GNU's extension: an entry with the whole target goes before the link.
        const LONG_NAME: &[u8] = b"././@LongLink";
        let mut long = tar::Header::new_gnu();
        long.as_old_mut().name[..LONG_NAME.len()].copy_from_slice(LONG_NAME);
        long.set_entry_type(tar::EntryType::GNULongLink);
        long.set_mode(0o644);
        long.set_uid(0);
        long.set_gid(0);
        long.set_mtime(0);
        // With a NUL at the end, as GNU tar writes it.
        long.set_size(target.len() as u64 + 1);
        long.set_cksum();
        builder.append(&long, target.chain(&[0u8][..]))?;
    }
    header.set_link_name_literal(&target[..target.len().min(room)])?;
    builder.append_data(header, name, io::empty())
}

fn tar_header(meta: &fs::Metadata, item: &InputItem) -> tar::Header {
    let mut header = tar::Header::new_gnu();
    header.set_metadata(meta);
    // The entry type has the file type.
    if let Some(mode) = item.mode {
        header.set_mode(mode & 0o777);
    }
    if let Some(modified) = item.modified {
        header.set_mtime(unix_seconds(modified));
    }
    header
}

pub fn extract_tar(
    archive_path: &Path,
    format: ArchiveFormat,
    selected: &[String],
    ex: &Extractor<'_>,
) -> Result<(), RustyRarError> {
    let vol_set = resolve_volume_set(archive_path)?;
    let reader = MultiVolumeReader::open(&vol_set)?;
    let has_extra_data = match format {
        ArchiveFormat::Gz => {
            ex.tracker.set_totals(1, vol_set.total_size);
            let name = gzip_inner_name(&vol_set.logical_archive_path);
            let mut decoder = GzReader::new(reader);
            let meta = EntryMeta {
                mode: None,
                modified: decoder.modified(),
            };
            let Some(mut out) = ex.file(&name, meta)? else {
                return Ok(());
            };
            io::copy(&mut ArchiveData(&mut decoder), &mut out).map_err(from_io)?;
            out.commit()?;
            decoder.has_extra_data
        }
        ArchiveFormat::Tar => extract_tar_stream(BufReader::new(reader), selected, ex)?,
        ArchiveFormat::TarGz => {
            let mut decoder = GzReader::new(reader);
            extract_tar_stream(&mut decoder, selected, ex)? || decoder.has_extra_data
        }
        ArchiveFormat::TarZst => {
            let decoder = zstd::stream::read::Decoder::new(BufReader::new(reader))?;
            extract_tar_stream(decoder, selected, ex)?
        }
        _ => return Err(RustyRarError::UnsupportedFormat(archive_path.display().to_string())),
    };
    if has_extra_data {
        let name = archive_path.file_name().unwrap_or_default().to_string_lossy();
        ex.report(&name, EXTRA_DATA);
    }
    Ok(())
}

/// Returns whether there is other data after the end.
fn extract_tar_stream<R: Read>(
    reader: R,
    selected: &[String],
    ex: &Extractor<'_>,
) -> Result<bool, RustyRarError> {
    // Entries that are not wanted are read too, if the archive is compressed. They do not count.
    let not_counted = ProgressTracker::noop("read");
    let mut archive = Archive::new(TrackedReader::new(reader, &not_counted, ex.cancel));
    for entry_res in archive.entries()? {
        ex.cancel.check()?;
        let mut entry = entry_res.map_err(reading_error)?;
        // Metadata, not a file.
        if entry.header().entry_type().is_pax_global_extensions() {
            continue;
        }
        let (raw_path, sparse) = name_of(&mut entry)?;
        if raw_path.is_empty() || raw_path == "." || raw_path == "./" {
            continue;
        }
        let norm = normalize_archive_entry_path(&raw_path)?;
        if norm.is_empty() || !matches_selection(&norm, selected) {
            continue;
        }

        let header = entry.header();
        let kind = header.entry_type();
        let meta = EntryMeta {
            mode: header.mode().ok(),
            modified: header
                .mtime()
                .ok()
                .and_then(|secs| SystemTime::UNIX_EPOCH.checked_add(Duration::from_secs(secs))),
        };
        if kind.is_dir() {
            ex.dir(&raw_path, meta)?;
        } else if kind.is_symlink() || kind.is_hard_link() {
            // A link without a target gets an empty one, which is reported.
            let target = entry.link_name().map_err(reading_error)?.unwrap_or_default();
            let target = target.to_string_lossy();
            if kind.is_symlink() {
                ex.symlink(&raw_path, &target)?;
            } else {
                ex.hardlink(&raw_path, &target)?;
            }
        } else if kind.is_character_special() || kind.is_block_special() || kind.is_fifo() {
            ex.skip(&raw_path, "devices and pipes are not extracted")?;
        } else {
            let content = tar_sparse::content(&mut entry, sparse, &norm)?;
            if let Some(mut out) = ex.file(&raw_path, meta)? {
                io::copy(&mut ArchiveData(content), &mut out).map_err(from_io)?;
                out.commit()?;
            }
        }
    }
    read_rest(archive.into_inner(), ex.cancel)
}

pub fn test_tar(
    archive_path: &Path,
    format: ArchiveFormat,
    tracker: &ProgressTracker,
    cancel: &CancelToken,
) -> Result<TestSummary, RustyRarError> {
    cancel.check()?;
    let vol_set = resolve_volume_set(archive_path)?;
    match format {
        ArchiveFormat::Gz => {
            let mut dec = GzReader::new(MultiVolumeReader::open(&vol_set)?);
            let mut sink = TrackedWriter::new(io::sink(), tracker, cancel);
            let bytes = io::copy(&mut dec, &mut sink).map_err(reading_error)?;
            tracker.inc_files(1);
            tracker.finish();
            return Ok(TestSummary {
                archive_path: vol_set.first_volume,
                format,
                files_tested: 1,
                bytes_verified: bytes,
                elapsed_ms: tracker.elapsed().as_millis() as u64,
                ok: true,
            });
        }
        ArchiveFormat::Tar => test_tar_stream(
            BufReader::new(MultiVolumeReader::open(&vol_set)?),
            &vol_set.first_volume,
            format,
            tracker,
            cancel,
        ),
        ArchiveFormat::TarGz => test_tar_stream(
            GzReader::new(MultiVolumeReader::open(&vol_set)?),
            &vol_set.first_volume,
            format,
            tracker,
            cancel,
        ),
        ArchiveFormat::TarZst => {
            let dec =
                zstd::stream::read::Decoder::new(BufReader::new(MultiVolumeReader::open(&vol_set)?))?;
            test_tar_stream(dec, &vol_set.first_volume, format, tracker, cancel)
        }
        _ => Err(RustyRarError::UnsupportedFormat(
            archive_path.display().to_string(),
        )),
    }
}

fn test_tar_stream<R: Read>(
    reader: R,
    archive_path: &Path,
    format: ArchiveFormat,
    tracker: &ProgressTracker,
    cancel: &CancelToken,
) -> Result<TestSummary, RustyRarError> {
    let mut archive = Archive::new(reader);
    let mut files = 0u64;
    let mut bytes = 0u64;
    for entry_res in archive.entries()? {
        cancel.check()?;
        let mut entry = entry_res.map_err(reading_error)?;
        // Metadata, not a file.
        if entry.header().entry_type().is_pax_global_extensions() {
            continue;
        }
        let (raw_path, sparse) = name_of(&mut entry)?;
        if raw_path.is_empty() || raw_path == "." || raw_path == "./" {
            continue;
        }
        let _ = normalize_archive_entry_path(&raw_path)?;
        tracker.set_current_file(&raw_path);
        if !entry.header().entry_type().is_dir() {
            let mut sink = TrackedWriter::new(io::sink(), tracker, cancel);
            let mut content = tar_sparse::content(&mut entry, sparse, &raw_path)?;
            bytes = bytes.saturating_add(io::copy(&mut content, &mut sink).map_err(reading_error)?);
            files += 1;
            tracker.inc_files(1);
        }
    }
    read_rest(archive.into_inner(), cancel)?;
    tracker.finish();
    Ok(TestSummary {
        archive_path: archive_path.to_path_buf(),
        format,
        files_tested: files,
        bytes_verified: bytes,
        elapsed_ms: tracker.elapsed().as_millis() as u64,
        ok: true,
    })
}

pub fn preview_tar_or_gz(
    archive_path: &Path,
    format: ArchiveFormat,
    entry_path: &str,
) -> Result<PreviewContent, RustyRarError> {
    let max_bytes = max_preview_bytes_for_entry(entry_path);
    let vol_set = resolve_volume_set(archive_path)?;
    match format {
        ArchiveFormat::Gz => {
            let dec = GzReader::new(MultiVolumeReader::open(&vol_set)?);
            let mut buf = Vec::new();
            dec.take((max_bytes + 1) as u64).read_to_end(&mut buf).map_err(reading_error)?;
            let total = buf.len() as u64;
            Ok(build_preview(entry_path, &buf, total))
        }
        ArchiveFormat::Tar => read_tar_entry_preview(
            BufReader::new(MultiVolumeReader::open(&vol_set)?),
            entry_path,
            max_bytes,
        ),
        ArchiveFormat::TarGz => read_tar_entry_preview(
            GzReader::new(MultiVolumeReader::open(&vol_set)?),
            entry_path,
            max_bytes,
        ),
        ArchiveFormat::TarZst => {
            let dec =
                zstd::stream::read::Decoder::new(BufReader::new(MultiVolumeReader::open(&vol_set)?))?;
            read_tar_entry_preview(dec, entry_path, max_bytes)
        }
        _ => Err(RustyRarError::UnsupportedFormat(
            archive_path.display().to_string(),
        )),
    }
}

fn read_tar_entry_preview<R: Read>(
    reader: R,
    target_path: &str,
    max_bytes: usize,
) -> Result<PreviewContent, RustyRarError> {
    let target_norm = normalize_archive_entry_path(target_path)?;
    let mut archive = Archive::new(reader);
    // Like when extracting, the last entry of a name wins, so all of the archive is read.
    let mut found = None;
    for entry_res in archive.entries()? {
        let mut entry = entry_res.map_err(reading_error)?;
        let (raw_path, sparse) = name_of(&mut entry)?;
        if let Ok(norm) = normalize_archive_entry_path(&raw_path) {
            if norm == target_norm && !entry.header().entry_type().is_dir() {
                let total = real_size(&entry, sparse.as_ref());
                let mut buf = Vec::new();
                let content = tar_sparse::content(&mut entry, sparse, &norm)?;
                content.take((max_bytes + 1) as u64).read_to_end(&mut buf).map_err(reading_error)?;
                found = Some((buf, total));
            }
        }
    }
    let (buf, total) =
        found.ok_or_else(|| RustyRarError::EntryNotFound(target_path.to_owned()))?;
    Ok(build_preview(&target_norm, &buf, total))
}

fn gzip_inner_name(path: &Path) -> String {
    let name = path
        .file_name()
        .and_then(|s| s.to_str())
        .unwrap_or("output");
    if let Some(stripped) = name.strip_suffix(".gz") {
        stripped.to_owned()
    } else {
        format!("{name}.out")
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    /// Fails once at the position `at`, with the error `kind`.
    struct Failing<'a> {
        data: &'a [u8],
        at: usize,
        kind: Option<io::ErrorKind>,
    }

    impl Read for Failing<'_> {
        fn read(&mut self, buf: &mut [u8]) -> io::Result<usize> {
            if self.at == 0
                && let Some(kind) = self.kind.take()
            {
                return Err(kind.into());
            }
            let len = if self.at > 0 { buf.len().min(self.at) } else { buf.len() };
            let n = self.data.read(&mut buf[..len])?;
            self.at = self.at.saturating_sub(n);
            Ok(n)
        }
    }

    /// The `tar` crate puts its own error around the one of the disk.
    #[test]
    fn a_disk_error_is_not_damage() {
        struct Disk<'a>(&'a [u8], i32);
        impl Read for Disk<'_> {
            fn read(&mut self, buf: &mut [u8]) -> io::Result<usize> {
                match self.0.read(buf)? {
                    0 => Err(io::Error::from_raw_os_error(self.1)),
                    count => Ok(count),
                }
            }
        }
        const EIO: i32 = 5;
        let mut tar = Builder::new(Vec::new());
        let mut header = tar::Header::new_gnu();
        header.set_size(2000);
        tar.append_data(&mut header, "a", &[7; 2000][..]).unwrap();
        let tar = tar.into_inner().unwrap();
        for len in [0, 100, 512, 1000, 3000] {
            let error = read_tar_entries(Disk(&tar[..len], EIO), &mut Listed::default()).unwrap_err();
            assert!(matches!(error, RustyRarError::Io(_)), "{len}: {error:?}");
            let read = |reader| read_tar_entry_preview(reader, "a", 5000);
            let error = read(Disk(&tar[..len], EIO)).unwrap_err();
            assert!(matches!(error, RustyRarError::Io(_)), "{len}: {error:?}");
        }
        for len in [100, 1000] {
            let error = read_tar_entry_preview(&tar[..len], "a", 5000).unwrap_err();
            assert!(matches!(error, RustyRarError::Damaged(_)), "{len}: {error:?}");
        }
    }

    /// The entries that are not wanted are read too, as the data is compressed.
    #[test]
    fn a_cancel_interrupts_the_skipping_of_an_entry() {
        struct Counter<'a>(&'a CancelToken, u64);
        impl Read for Counter<'_> {
            fn read(&mut self, buf: &mut [u8]) -> io::Result<usize> {
                self.1 += buf.len() as u64;
                if self.1 > 1 << 20 {
                    self.0.cancel();
                }
                buf.fill(0);
                Ok(buf.len())
            }
        }
        const SIZE: u64 = 64 << 20;
        let mut header = tar::Header::new_ustar();
        header.set_path("unwanted").unwrap();
        header.set_size(SIZE);
        header.set_cksum();
        let folder = tempfile::tempdir().unwrap();
        let (tracker, cancel) = (ProgressTracker::noop("extract"), CancelToken::new());
        let ex = Extractor::new(folder.path(), false, None, &tracker, &cancel).unwrap();
        let mut counter = Counter(&cancel, 0);
        let reader = header.as_bytes().chain(&mut counter);
        let result = extract_tar_stream(reader, &["wanted".to_owned()], &ex);
        assert!(result.is_err() && cancel.is_cancelled());
        assert!(counter.1 < SIZE / 8, "{} bytes were read", counter.1);
    }

    /// Two members with zeros between and after them.
    fn two_members() -> Vec<u8> {
        let member = |text: &[u8]| {
            let mut gz = GzEncoder::new(Vec::new(), Compression::fast());
            gz.write_all(text).unwrap();
            gz.finish().unwrap()
        };
        [&member(b"one ")[..], &[0; 3], &member(b"two"), &[0; 3]].concat()
    }

    fn open(data: &[u8], at: usize, kind: io::ErrorKind) -> GzReader<Failing<'_>> {
        GzReader::new(Failing { data, at, kind: Some(kind) })
    }

    #[test]
    fn an_interrupted_read_loses_no_gzip_data() {
        let data = two_members();
        for at in 0..=data.len() {
            let mut reader = open(&data, at, io::ErrorKind::Interrupted);
            let mut text = Vec::new();
            io::copy(&mut reader, &mut text).unwrap();
            assert_eq!(text, b"one two", "at {at}");
            assert!(!reader.has_extra_data, "at {at}");
        }
    }

    #[test]
    fn a_failed_gzip_reader_never_looks_finished() {
        let data = two_members();
        let fails_for_good = |mut reader: GzReader<_>, case: String| {
            assert!(io::copy(&mut reader, &mut io::sink()).is_err(), "{case}");
            for _ in 0..3 {
                assert!(reader.read(&mut [0; 8]).is_err(), "{case}");
            }
        };
        for at in 0..=data.len() {
            fails_for_good(open(&data, at, io::ErrorKind::TimedOut), format!("error at {at}"));
        }
        // The checksum of the first member.
        let mut damaged = data.clone();
        let end = data.windows(3).position(|w| w == [0x1f, 0x8b, 8]).unwrap();
        let second = data[end + 1..].windows(3).position(|w| w == [0x1f, 0x8b, 8]).unwrap() + 1;
        damaged[second - 3 - 8] ^= 1;
        let reader = open(&damaged, usize::MAX, io::ErrorKind::Other);
        fails_for_good(reader, "damaged".to_owned());
    }
}
