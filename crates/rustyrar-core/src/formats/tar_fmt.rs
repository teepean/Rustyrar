use flate2::Compression;
use flate2::bufread::GzDecoder;
use flate2::write::GzEncoder;
use std::fs::{self, File};
use std::io::{self, BufRead, BufReader, Read, Write};
use std::path::Path;
use std::time::{Duration, SystemTime};
use tar::{Archive, Builder};

use crate::extract_out::{EntryMeta, Extractor};
use crate::formats::{
    WholeEntry, build_listing_from_volumes, collect_input_items, format_unix_timestamp, make_entry,
    matches_selection,
};
use crate::model::{
    ArchiveEntry, ArchiveFormat, ArchiveListing, CompressionLevel, OperationSummary, PreviewContent,
    TestSummary,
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
    member: Option<GzDecoder<io::Chain<&'static [u8], R>>>,
    /// Whether data other than zeros was found after the last member.
    has_extra_data: bool,
}

impl<R: BufRead> GzReader<R> {
    pub fn new(reader: R) -> Self {
        Self {
            member: Some(GzDecoder::new([].as_slice().chain(reader))),
            has_extra_data: false,
        }
    }

    /// The date in the header of the current member.
    fn modified(&self) -> Option<SystemTime> {
        self.member.as_ref()?.header()?.mtime_as_datetime()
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

impl<R: BufRead> Read for GzReader<R> {
    fn read(&mut self, buf: &mut [u8]) -> io::Result<usize> {
        if buf.is_empty() {
            return Ok(0);
        }
        while let Some(member) = &mut self.member {
            let n = member.read(buf)?;
            // At its end the checksum of the member was right.
            if n > 0 || !self.next_member()? {
                return Ok(n);
            }
        }
        Ok(0)
    }
}

/// Reads what follows the end marker of a TAR. The checksum of the compressed data comes last.
fn read_rest(mut reader: impl Read, cancel: &CancelToken) -> Result<(), RustyRarError> {
    const STEP: u64 = 1024 * 1024;
    while io::copy(&mut reader.by_ref().take(STEP), &mut io::sink())? > 0 {
        cancel.check()?;
    }
    Ok(())
}

pub fn list_tar(path: &Path, format: ArchiveFormat) -> Result<ArchiveListing, RustyRarError> {
    let vol_set = resolve_volume_set(path)?;
    let entries = match format {
        ArchiveFormat::Tar => read_tar_entries(BufReader::new(MultiVolumeReader::open(&vol_set)?))?,
        ArchiveFormat::TarGz => {
            read_tar_entries(GzReader::new(BufReader::new(MultiVolumeReader::open(&vol_set)?)))?
        }
        ArchiveFormat::TarZst => {
            let dec =
                zstd::stream::read::Decoder::new(BufReader::new(MultiVolumeReader::open(&vol_set)?))?;
            read_tar_entries(dec)?
        }
        ArchiveFormat::Gz => {
            let archive_size = vol_set.total_size;
            let inner_name = gzip_inner_name(&vol_set.logical_archive_path);
            let e = make_entry(
                &inner_name,
                false,
                archive_size,
                Some(archive_size),
                None,
                false,
                Some("GZip".to_owned()),
                None,
            )?;
            vec![e]
        }
        _ => return Err(RustyRarError::UnsupportedFormat(path.display().to_string())),
    };

    build_listing_from_volumes(&vol_set, format, entries)
}

fn read_tar_entries<R: Read>(reader: R) -> Result<Vec<ArchiveEntry>, RustyRarError> {
    let mut archive = Archive::new(reader);
    let mut out = Vec::new();

    for entry_res in archive.entries()? {
        let entry = entry_res?;
        if entry.header().entry_type().is_pax_global_extensions() {
            continue;
        }
        let raw_path = entry.path()?.to_string_lossy().into_owned();
        if raw_path.is_empty() || raw_path == "." || raw_path == "./" {
            continue;
        }
        let header = entry.header();
        let kind = header.entry_type();
        let is_dir = kind.is_dir();
        let size = header.size().unwrap_or(0);
        let modified = header.mtime().ok().and_then(format_unix_timestamp);

        let norm = normalize_archive_entry_path(&raw_path)?;
        if norm.is_empty() {
            continue;
        }
        out.push(make_entry(
            &norm,
            is_dir,
            size,
            None,
            modified,
            false,
            Some("TAR".to_owned()),
            None,
        )?);
    }

    Ok(out)
}

pub fn create_tar_or_gz(
    inputs: &[std::path::PathBuf],
    output_path: &Path,
    format: ArchiveFormat,
    level: CompressionLevel,
    volume_size: Option<u64>,
    tracker: &ProgressTracker,
    cancel: &CancelToken,
) -> Result<OperationSummary, RustyRarError> {
    cancel.check()?;

    match format {
        ArchiveFormat::Gz => {
            if inputs.len() != 1 || !inputs[0].is_file() {
                return Err(RustyRarError::InvalidInput(
                    "single-stream .gz requires exactly one input file (use .tar.gz for folders or multiple files)"
                        .to_owned(),
                ));
            }
            let src = &inputs[0];
            let total = fs::metadata(src)?.len();
            tracker.set_totals(1, total);
            tracker.set_current_file(src.file_name().unwrap_or_default().to_string_lossy());

            let sink = ArchiveSink::create(output_path, volume_size)?;
            let mut encoder = GzEncoder::new(sink, Compression::new(level.gzip_level()));
            let mut reader = TrackedReader::new(BufReader::new(File::open(src)?), tracker, cancel);
            io::copy(&mut reader, &mut encoder)?;
            let sink = encoder.finish()?;
            let (final_path, volume_count) = sink.commit()?;
            tracker.inc_files(1);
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
                skipped: Vec::new(),
            })
        }
        ArchiveFormat::Tar | ArchiveFormat::TarGz => {
            let (items, total_bytes) = collect_input_items(inputs, output_path)?;
            let file_count = items.iter().filter(|i| !i.is_dir).count() as u64;
            tracker.set_totals(file_count, total_bytes);

            let sink = ArchiveSink::create(output_path, volume_size)?;
            let (final_path, volume_count) = if format == ArchiveFormat::TarGz {
                let encoder = GzEncoder::new(sink, Compression::new(level.gzip_level()));
                let mut builder = Builder::new(encoder);
                write_tar_items(&mut builder, &items, tracker, cancel)?;
                let encoder = builder.into_inner()?;
                let sink = encoder.finish()?;
                sink.commit()?
            } else {
                let mut builder = Builder::new(sink);
                write_tar_items(&mut builder, &items, tracker, cancel)?;
                let sink = builder.into_inner()?;
                sink.commit()?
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
                skipped: Vec::new(),
            })
        }
        _ => Err(RustyRarError::UnsupportedFormat(output_path.display().to_string())),
    }
}

pub fn write_tar_items<W: Write>(
    builder: &mut Builder<W>,
    items: &[crate::formats::InputItem],
    tracker: &ProgressTracker,
    cancel: &CancelToken,
) -> Result<(), RustyRarError> {
    for item in items {
        cancel.check()?;
        tracker.set_current_file(&item.archive_path);
        if item.is_dir {
            builder.append_dir(&item.archive_path, &item.disk_path)?;
        } else {
            let mut file = TrackedReader::new(File::open(&item.disk_path)?, tracker, cancel);
            let meta = fs::metadata(&item.disk_path)?;
            let mut header = tar::Header::new_gnu();
            header.set_metadata(&meta);
            header.set_size(meta.len());
            header.set_cksum();
            builder.append_data(&mut header, &item.archive_path, &mut file)?;
            tracker.inc_files(1);
        }
    }
    Ok(())
}

pub fn extract_tar(
    archive_path: &Path,
    format: ArchiveFormat,
    selected: &[String],
    ex: &Extractor<'_>,
) -> Result<(), RustyRarError> {
    let vol_set = resolve_volume_set(archive_path)?;
    let reader = BufReader::new(MultiVolumeReader::open(&vol_set)?);
    let report_extra_data = |gz: &GzReader<_>| {
        if gz.has_extra_data {
            let name = archive_path.file_name().unwrap_or_default().to_string_lossy();
            ex.report(&name, "extra data after the end of the archive was ignored");
        }
    };
    match format {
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
            io::copy(&mut decoder, &mut out)?;
            out.commit()?;
            report_extra_data(&decoder);
            Ok(())
        }
        ArchiveFormat::Tar => extract_tar_stream(reader, selected, ex),
        ArchiveFormat::TarGz => {
            let mut decoder = GzReader::new(reader);
            extract_tar_stream(&mut decoder, selected, ex)?;
            report_extra_data(&decoder);
            Ok(())
        }
        ArchiveFormat::TarZst => {
            extract_tar_stream(zstd::stream::read::Decoder::new(reader)?, selected, ex)
        }
        _ => Err(RustyRarError::UnsupportedFormat(
            archive_path.display().to_string(),
        )),
    }
}

fn extract_tar_stream<R: Read>(
    reader: R,
    selected: &[String],
    ex: &Extractor<'_>,
) -> Result<(), RustyRarError> {
    let mut archive = Archive::new(reader);
    for entry_res in archive.entries()? {
        ex.cancel.check()?;
        let mut entry = entry_res?;
        // Metadata, not a file.
        if entry.header().entry_type().is_pax_global_extensions() {
            continue;
        }
        let raw_path = entry.path()?.to_string_lossy().into_owned();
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
            let target = entry.link_name()?.unwrap_or_default();
            let target = target.to_string_lossy();
            if kind.is_symlink() {
                ex.symlink(&raw_path, &target)?;
            } else {
                ex.hardlink(&raw_path, &target)?;
            }
        } else if kind.is_character_special() || kind.is_block_special() || kind.is_fifo() {
            ex.skip(&raw_path, "devices and pipes are not extracted")?;
        } else if let Some(mut out) = ex.file(&raw_path, meta)? {
            let size = entry.size();
            io::copy(&mut WholeEntry::new(&mut entry, size), &mut out)?;
            out.commit()?;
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
            let mut dec = GzReader::new(BufReader::new(MultiVolumeReader::open(&vol_set)?));
            let mut sink = TrackedWriter::new(io::sink(), tracker, cancel);
            let bytes = io::copy(&mut dec, &mut sink)?;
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
            GzReader::new(BufReader::new(MultiVolumeReader::open(&vol_set)?)),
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
        let mut entry = entry_res?;
        // Metadata, not a file.
        if entry.header().entry_type().is_pax_global_extensions() {
            continue;
        }
        let raw_path = entry.path()?.to_string_lossy().into_owned();
        if raw_path.is_empty() || raw_path == "." || raw_path == "./" {
            continue;
        }
        let _ = normalize_archive_entry_path(&raw_path)?;
        tracker.set_current_file(&raw_path);
        if !entry.header().entry_type().is_dir() {
            let mut sink = TrackedWriter::new(io::sink(), tracker, cancel);
            bytes = bytes.saturating_add(io::copy(&mut entry, &mut sink)?);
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
            let dec = GzReader::new(BufReader::new(MultiVolumeReader::open(&vol_set)?));
            let mut buf = Vec::new();
            dec.take((max_bytes + 1) as u64).read_to_end(&mut buf)?;
            let total = buf.len() as u64;
            Ok(build_preview(entry_path, &buf, total))
        }
        ArchiveFormat::Tar => read_tar_entry_preview(
            BufReader::new(MultiVolumeReader::open(&vol_set)?),
            entry_path,
            max_bytes,
        ),
        ArchiveFormat::TarGz => read_tar_entry_preview(
            GzReader::new(BufReader::new(MultiVolumeReader::open(&vol_set)?)),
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
    for entry_res in archive.entries()? {
        let entry = entry_res?;
        let raw_path = entry.path()?.to_string_lossy().into_owned();
        if let Ok(norm) = normalize_archive_entry_path(&raw_path) {
            if norm == target_norm && !entry.header().entry_type().is_dir() {
                let total = entry.header().size().unwrap_or(0);
                let mut buf = Vec::new();
                entry.take((max_bytes + 1) as u64).read_to_end(&mut buf)?;
                return Ok(build_preview(&norm, &buf, total));
            }
        }
    }
    Err(RustyRarError::EntryNotFound(target_path.to_owned()))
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
