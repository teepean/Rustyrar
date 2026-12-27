use std::io::{self, BufReader, Read};
use std::path::Path;
use tar::Builder;

use crate::extract_out::{EntryMeta, Extractor};
use crate::formats::{
    ArchiveData, InputFile, Inputs, build_listing_from_volumes, collect_input_items, from_io,
    make_entry, reading_error, tar_fmt::write_tar_items,
};
use crate::model::{
    ArchiveFormat, ArchiveListing, CompressionLevel, OperationSummary, PreviewContent, TestSummary,
};
use crate::preview::{build_preview, max_preview_bytes_for_entry};
use crate::progress::{CancelToken, ProgressTracker, TrackedReader, TrackedWriter};
use crate::volume::{ArchiveSink, MultiVolumeReader, resolve_volume_set};
use crate::RustyRarError;

pub fn list_zst(path: &Path) -> Result<ArchiveListing, RustyRarError> {
    let vol_set = resolve_volume_set(path)?;
    let archive_size = vol_set.total_size;
    let inner_name = zst_inner_name(&vol_set.logical_archive_path);
    let entry = make_entry(
        &inner_name,
        false,
        archive_size,
        Some(archive_size),
        None,
        false,
        Some("Zstandard".to_owned()),
        None,
    )?;
    build_listing_from_volumes(&vol_set, ArchiveFormat::Zst, vec![entry])
}

/// Multi-threaded Zstandard compression.
///
/// - When creating `.tar.zst` (or `.zst` from multiple inputs or a directory), streams a tar container
///   through a multi-threaded `zstd::Encoder`.
/// - When compressing a single file to `.zst`, writes a standard single-stream `.zst` frame using
///   Zstandard's native worker thread pool (`multithread(threads)`).
pub fn create_zst(
    inputs: &[std::path::PathBuf],
    output_path: &Path,
    format: ArchiveFormat,
    level: CompressionLevel,
    threads: usize,
    volume_size: Option<u64>,
    tracker: &ProgressTracker,
    cancel: &CancelToken,
) -> Result<OperationSummary, RustyRarError> {
    cancel.check()?;

    let worker_count = if threads == 0 {
        std::thread::available_parallelism()
            .map(|n| n.get() as u32)
            .unwrap_or(4)
    } else {
        threads as u32
    };

    let use_tar = format == ArchiveFormat::TarZst || inputs.len() > 1 || inputs[0].is_dir();

    if !use_tar {
        let src = &inputs[0];
        let mut input = InputFile::open(src)?;
        let total = input.size();
        let name = src.file_name().unwrap_or_default().to_string_lossy().into_owned();
        let mut skipped = Vec::new();
        tracker.set_totals(1, total);
        tracker.set_current_file(&name);

        let sink = ArchiveSink::create(output_path, volume_size)?;
        let mut encoder = zstd::stream::write::Encoder::new(sink, level.zstd_level())?;
        encoder.include_checksum(true)?;
        let _ = encoder.multithread(worker_count);

        let mut reader = TrackedReader::new(BufReader::new(&mut input), tracker, cancel);
        io::copy(&mut reader, &mut encoder)?;
        input.report_changes(&name, &mut skipped)?;
        let sink = encoder.finish()?;
        let (final_path, volume_count) = sink.commit()?;
        tracker.inc_files(1);
        tracker.finish();

        let snap = tracker.snapshot();
        return Ok(OperationSummary {
            output_path: final_path,
            format: ArchiveFormat::Zst,
            files_processed: 1,
            bytes_processed: total,
            elapsed_ms: snap.elapsed_ms,
            average_speed_mb_s: snap.speed_mb_s,
            volume_count,
            skipped,
        });
    }

    let Inputs { items, total_bytes, mut skipped } = collect_input_items(inputs, output_path)?;
    let file_count = items.iter().filter(|i| !i.is_dir()).count() as u64;
    tracker.set_totals(file_count, total_bytes);

    let sink = ArchiveSink::create(output_path, volume_size)?;
    let mut encoder = zstd::stream::write::Encoder::new(sink, level.zstd_level())?;
    encoder.include_checksum(true)?;
    let _ = encoder.multithread(worker_count);

    let mut builder = Builder::new(encoder);
    write_tar_items(&mut builder, &items, &mut skipped, tracker, cancel)?;
    let encoder = builder.into_inner()?;
    let sink = encoder.finish()?;
    let (final_path, volume_count) = sink.commit()?;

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

pub fn extract_zst(archive_path: &Path, ex: &Extractor<'_>) -> Result<(), RustyRarError> {
    let vol_set = resolve_volume_set(archive_path)?;
    ex.tracker.set_totals(1, vol_set.total_size);
    // The format stores neither a mode nor a date.
    let name = zst_inner_name(&vol_set.logical_archive_path);
    let Some(mut out) = ex.file(&name, EntryMeta::default())? else {
        return Ok(());
    };
    let decoder =
        zstd::stream::read::Decoder::new(BufReader::new(MultiVolumeReader::open(&vol_set)?))?;
    io::copy(&mut ArchiveData(decoder), &mut out).map_err(from_io)?;
    out.commit()
}

pub fn test_zst(
    archive_path: &Path,
    tracker: &ProgressTracker,
    cancel: &CancelToken,
) -> Result<TestSummary, RustyRarError> {
    cancel.check()?;
    let vol_set = resolve_volume_set(archive_path)?;
    let mut dec =
        zstd::stream::read::Decoder::new(BufReader::new(MultiVolumeReader::open(&vol_set)?))?;
    let mut sink = TrackedWriter::new(io::sink(), tracker, cancel);
    let bytes = io::copy(&mut dec, &mut sink).map_err(reading_error)?;
    tracker.inc_files(1);
    tracker.finish();
    Ok(TestSummary {
        archive_path: vol_set.first_volume,
        format: ArchiveFormat::Zst,
        files_tested: 1,
        bytes_verified: bytes,
        elapsed_ms: tracker.elapsed().as_millis() as u64,
        ok: true,
    })
}

pub fn preview_zst(archive_path: &Path, entry_path: &str) -> Result<PreviewContent, RustyRarError> {
    let max_bytes = max_preview_bytes_for_entry(entry_path);
    let vol_set = resolve_volume_set(archive_path)?;
    let dec =
        zstd::stream::read::Decoder::new(BufReader::new(MultiVolumeReader::open(&vol_set)?))?;
    let mut buf = Vec::new();
    dec.take((max_bytes + 1) as u64).read_to_end(&mut buf).map_err(reading_error)?;
    let total = buf.len() as u64;
    Ok(build_preview(entry_path, &buf, total))
}

fn zst_inner_name(path: &Path) -> String {
    let name = path
        .file_name()
        .and_then(|s| s.to_str())
        .unwrap_or("output");
    let lower = name.to_ascii_lowercase();
    for suffix in [".zst", ".zstd"] {
        if lower.ends_with(suffix) && name.len() > suffix.len() {
            return name[..name.len() - suffix.len()].to_owned();
        }
    }
    format!("{name}.out")
}
