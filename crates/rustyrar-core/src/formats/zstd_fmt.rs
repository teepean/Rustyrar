use std::io::{self, BufReader, Read, Seek, SeekFrom, Write};
use std::path::Path;
use std::time::{Duration, Instant};
use tar::Builder;
use zstd::zstd_safe::{self, CCtx, CParameter, InBuffer, OutBuffer, SafeResult};

use crate::extract_out::{EntryMeta, Extractor};
use crate::formats::{
    ArchiveData, InputFile, Inputs, Listed, collect_input_items, from_io,
    make_entry, reading_error, tar_fmt::write_tar_items,
};
use crate::model::{
    ArchiveFormat, ArchiveListing, CompressionLevel, OperationSummary, PreviewContent, TestSummary,
};
use crate::preview::{build_preview, max_preview_bytes_for_entry};
use crate::progress::{CancelToken, ProgressTracker, TrackedReader, TrackedWriter};
use crate::volume::{ArchiveSink, MultiVolumeReader, VolumeSet, resolve_volume_set};
use crate::{RustyRarError, THREAD_NAME};

pub fn list_zst(path: &Path, cancel: &CancelToken) -> Result<ArchiveListing, RustyRarError> {
    cancel.check()?;
    let vol_set = resolve_volume_set(path)?;
    list_from(MultiVolumeReader::open(&vol_set)?, &vol_set, cancel)
}

fn list_from(
    reader: impl Read + Seek,
    vol_set: &VolumeSet,
    cancel: &CancelToken,
) -> Result<ArchiveListing, RustyRarError> {
    let archive_size = vol_set.total_size;
    // If this fails, the listing is still good without the size. What was found until then is
    // enough to warn about a file that unpacks to very much.
    let mut found = Found::default();
    let is_known = content_size(reader, archive_size, cancel, &mut found).unwrap_or(false);
    let (size, hint) = match found.stated {
        Some(size) if is_known => (Some(size), None),
        stated => (None, Some(stated.unwrap_or(0).max(found.least)).filter(|hint| *hint > 0)),
    };
    cancel.check()?;
    let mut listed = Listed::default();
    if let Some(name) = listed.path(&zst_inner_name(&vol_set.logical_archive_path)) {
        let entry = make_entry(
            &name,
            false,
            size.unwrap_or(archive_size),
            Some(archive_size),
            None,
            false,
            Some("Zstandard".to_owned()),
            None,
        )?;
        listed.push(entry, size.is_none(), None);
    }
    Ok(ArchiveListing { size_hint: hint, ..listed.finish(vol_set, ArchiveFormat::Zst)? })
}

/// The largest content of a block.
const MAX_BLOCK: u64 = 128 * 1024;

/// What the headers of a file tell about its content, as far as they were read.
#[derive(Default)]
struct Found {
    /// What the frames state together, if each of them states a size.
    stated: Option<u64>,
    /// How much the blocks unpack to at least: those that are stored as they are, or as one byte
    /// that is repeated, and all of a frame whose size fits its blocks.
    least: u64,
}

/// The most time for the walk through a file. Mostly the number of reads is the limit.
const MAX_TIME: Duration = Duration::from_secs(10);
/// How often the disk is read. That is enough for 8 GB in blocks of the full 128 KB. Smaller ones
/// reach it earlier: each read has only as many as fit in `READ_LEN`, so with a window of 4 KB it is
/// enough for 1 GB that cannot be compressed.
const MAX_READS: u32 = 1 << 16;
/// As much as the system reads at once anyway, so that it takes no longer than a few bytes.
const READ_LEN: usize = 16 << 10;

/// Counts the reads, and the time for them.
struct Counted<R> {
    inner: R,
    reads: u32,
    time: Duration,
}

impl<R: Read> Read for Counted<R> {
    fn read(&mut self, buf: &mut [u8]) -> io::Result<usize> {
        let started = Instant::now();
        let result = self.inner.read(buf);
        self.reads += 1;
        self.time += started.elapsed();
        result
    }
}

impl<R: Seek> Seek for Counted<R> {
    fn seek(&mut self, to: SeekFrom) -> io::Result<u64> {
        self.inner.seek(to)
    }
}

/// Find the size of the content of a file with `len` bytes, from the headers of its frames. Returns
/// whether `found.stated` is that size: every frame tells it, with a size that its blocks can have,
/// and all of the file was looked at. Otherwise, and after an error, `found` is good for a hint.
///
/// The header has no checksum of its own, and more frames can follow. So this goes through the
/// headers of all blocks, without the data between them.
fn content_size(
    reader: impl Read + Seek,
    len: u64,
    cancel: &CancelToken,
    found: &mut Found,
) -> io::Result<bool> {
    const SKIPPABLE: [u8; 3] = [0x2a, 0x4d, 0x18];

    let reader = Counted { inner: reader, reads: 0, time: Duration::ZERO };
    let mut reader = BufReader::with_capacity(READ_LEN, reader);
    let is_too_much = |reader: &BufReader<Counted<_>>| {
        reader.get_ref().reads > MAX_READS || reader.get_ref().time > MAX_TIME
    };
    found.stated = Some(0);
    let mut is_known = true;
    let mut position = 0u64;
    // At least one frame.
    while position < len || position == 0 {
        cancel.check().map_err(io::Error::other)?;
        if is_too_much(&reader) {
            return Ok(false);
        }
        let magic: [u8; 4] = read_array(&mut reader)?;
        position += 4;
        if magic[0] & 0xf0 == 0x50 && magic[1..] == SKIPPABLE {
            let count = u32::from_le_bytes(read_array(&mut reader)?);
            reader.seek_relative(count.into())?;
            position += 4 + u64::from(count);
            continue;
        }
        if magic != [0x28, 0xb5, 0x2f, 0xfd] {
            return Ok(false);
        }
        let [descriptor] = read_array(&mut reader)?;
        let is_single_segment = descriptor & 0x20 != 0;
        let is_reserved = descriptor & 0x08 != 0;
        let has_checksum = descriptor & 0x04 != 0;
        let dictionary_id = [0, 1, 2, 4][usize::from(descriptor & 3)];
        let size_len = match descriptor >> 6 {
            0 => usize::from(is_single_segment),
            flag => 1 << flag,
        };
        if is_reserved {
            return Ok(false);
        }
        let skipped = dictionary_id + usize::from(!is_single_segment);
        let mut fields = [0; 5 + 8];
        reader.read_exact(&mut fields[..skipped + size_len])?;
        let mut number = [0; 8];
        number[..size_len].copy_from_slice(&fields[skipped..skipped + size_len]);
        // With two bytes the count starts at 256. Without any, the frame does not tell its size.
        let told = u64::from_le_bytes(number).saturating_add(if size_len == 2 { 256 } else { 0 });
        let told = Some(told).filter(|_| size_len > 0);
        position += (1 + skipped + size_len) as u64;
        found.stated = found.stated.zip(told).map(|(stated, told)| stated.saturating_add(told));
        is_known &= told.is_some();

        // What the blocks can unpack to.
        let before = found.least;
        let (mut least, mut most) = (0u64, 0u64);
        loop {
            cancel.check().map_err(io::Error::other)?;
            if is_too_much(&reader) {
                return Ok(false);
            }
            let [a, b, c] = read_array(&mut reader)?;
            let header = u32::from_le_bytes([a, b, c, 0]);
            let count = u64::from(header >> 3);
            let stored = match header >> 1 & 3 {
                // As it is, or one byte that is repeated.
                kind @ (0 | 1) if count <= MAX_BLOCK => {
                    (least, most) = (least + count, most + count);
                    found.least = before.saturating_add(least);
                    if kind == 0 { count } else { 1 }
                }
                2 if count <= MAX_BLOCK => {
                    most += MAX_BLOCK;
                    count
                }
                _ => return Ok(false),
            };
            reader.seek_relative(stored as i64)?;
            position += 3 + stored;
            if header & 1 != 0 {
                break;
            }
        }
        if has_checksum {
            reader.seek_relative(4)?;
            position += 4;
        }
        // A frame that tells a size that its blocks cannot have is not believed, but the frames
        // after it still count.
        match told.filter(|told| (least..=most).contains(told)) {
            Some(told) => found.least = before.saturating_add(told),
            None => is_known = false,
        }
    }
    // It is possible to go beyond the end without noticing it.
    Ok(is_known && position == len)
}

fn read_array<const N: usize>(reader: &mut impl Read) -> io::Result<[u8; N]> {
    let mut bytes = [0; N];
    reader.read_exact(&mut bytes)?;
    Ok(bytes)
}

/// Compresses what is written to it.
///
/// The library takes in the input much faster than it can compress it, which its own threads do.
/// So most of the time can pass in `finish`, and it must be possible to cancel that. The encoder of
/// the `zstd` crate has no way to do so, and does not tell how far it is.
struct Compressor<'a> {
    /// `None` once it is given away.
    context: Option<CCtx<'static>>,
    sink: Option<ArchiveSink>,
    /// The size of the input files.
    total: u64,
    /// How much of them is compressed.
    position: u64,
    tracker: &'a ProgressTracker,
    cancel: &'a CancelToken,
}

impl<'a> Compressor<'a> {
    fn new(
        sink: ArchiveSink,
        level: CompressionLevel,
        threads: u32,
        total: u64,
        tracker: &'a ProgressTracker,
        cancel: &'a CancelToken,
    ) -> io::Result<Self> {
        let mut context = CCtx::try_create().ok_or(io::ErrorKind::OutOfMemory)?;
        check(context.set_parameter(CParameter::CompressionLevel(level.zstd_level())))?;
        check(context.set_parameter(CParameter::ChecksumFlag(true)))?;
        // Without them it works too, but slower.
        let _ = context.set_parameter(CParameter::NbWorkers(threads));
        Ok(Self { context: Some(context), sink: Some(sink), total, position: 0, tracker, cancel })
    }

    /// Do one step, and write what comes out of it. Returns the result of the library.
    fn step(
        &mut self,
        work: impl FnOnce(&mut CCtx<'static>, &mut OutBuffer<'_, [u8]>) -> SafeResult,
    ) -> io::Result<usize> {
        self.cancel.check().map_err(io::Error::other)?;
        let (Some(context), Some(sink)) = (&mut self.context, &mut self.sink) else {
            return Err(io::Error::other("the archive is finished"));
        };
        // Small, because at the end the library only returns when it is full.
        let mut buffer = [0; 16 * 1024];
        let mut output = OutBuffer::around(&mut buffer[..]);
        let left = check(work(context, &mut output))?;
        let len = output.pos();
        // Of all that was taken in, a TAR also has headers, which are not in the total.
        let progress = context.get_frame_progression();
        let (done, taken) = (u128::from(progress.consumed), u128::from(progress.ingested.max(1)));
        let position = (u128::from(self.tracker.bytes_done()) * done / taken) as u64;
        sink.write_all(&buffer[..len])?;
        self.position = self.position.max(position);
        self.tracker.set_archive_position(self.position, self.total);
        Ok(left)
    }

    fn finish(mut self) -> io::Result<ArchiveSink> {
        while self.step(|context, output| context.end_stream(output))? > 0 {}
        self.tracker.set_archive_position(self.total, self.total);
        self.sink.take().ok_or_else(|| io::Error::other("the archive is finished"))
    }
}

impl Write for Compressor<'_> {
    fn write(&mut self, data: &[u8]) -> io::Result<usize> {
        let mut input = InBuffer::around(data);
        while input.pos() == 0 && !data.is_empty() {
            self.step(|context, output| context.compress_stream(output, &mut input))?;
        }
        Ok(input.pos())
    }

    /// Only `finish` writes everything. To do it earlier would make the archive larger.
    fn flush(&mut self) -> io::Result<()> {
        Ok(())
    }
}

impl Drop for Compressor<'_> {
    /// The threads of the library cannot be interrupted, and to free its memory is to wait until
    /// each has done its part. After a cancel that can take many seconds, so nobody waits for it.
    fn drop(&mut self) {
        let context = self.context.take();
        if self.sink.is_some() {
            let thread = std::thread::Builder::new().name(THREAD_NAME.to_owned());
            // If there is no thread, it is freed here.
            let _ = thread.spawn(move || drop(context));
        }
    }
}

fn check(result: SafeResult) -> io::Result<usize> {
    result.map_err(|code| io::Error::other(zstd_safe::get_error_name(code)))
}

/// Multi-threaded Zstandard compression.
///
/// - When creating `.tar.zst` (or `.zst` from multiple inputs or a directory), streams a tar container
///   through a multi-threaded `Compressor`.
/// - When compressing a single file to `.zst`, writes a standard single-stream `.zst` frame using
///   Zstandard's native worker thread pool (`multithread(threads)`).
pub fn create_zst(
    inputs: &[std::path::PathBuf],
    output_path: &Path,
    format: ArchiveFormat,
    level: CompressionLevel,
    threads: usize,
    volume_size: Option<u64>,
    overwrite: bool,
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

        let sink = ArchiveSink::create(output_path, volume_size, overwrite)?;
        let mut encoder = Compressor::new(sink, level, worker_count, total, tracker, cancel)?;

        let mut reader = TrackedReader::new(BufReader::new(&mut input), tracker, cancel);
        io::copy(&mut reader, &mut encoder)?;
        input.report_changes(&name, &mut skipped)?;
        tracker.inc_files(1);
        let sink = encoder.finish()?;
        let (final_path, volume_count) = sink.commit(cancel, &mut skipped)?;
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
            unmarked_files: 0,
        });
    }

    let Inputs { items, total_bytes, mut skipped } = collect_input_items(inputs, output_path, volume_size.is_some())?;
    let file_count = items.iter().filter(|i| !i.is_dir()).count() as u64;
    tracker.set_totals(file_count, total_bytes);

    let sink = ArchiveSink::create(output_path, volume_size, overwrite)?;
    let encoder = Compressor::new(sink, level, worker_count, total_bytes, tracker, cancel)?;

    let mut builder = Builder::new(encoder);
    write_tar_items(&mut builder, &items, &mut skipped, tracker, cancel)?;
    let encoder = builder.into_inner()?;
    let sink = encoder.finish()?;
    let (final_path, volume_count) = sink.commit(cancel, &mut skipped)?;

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
        unmarked_files: 0,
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
        skipped: Vec::new(),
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

#[cfg(test)]
mod tests {
    use super::*;

    /// One frame with equal blocks that are stored as they are, made while it is read.
    struct Frame {
        blocks: u64,
        block_len: u32,
        position: u64,
    }

    const HEAD: u64 = 13;

    impl Frame {
        fn len(&self) -> u64 {
            HEAD + self.blocks * (3 + u64::from(self.block_len))
        }

        /// The start of the frame, or the header of a block, and its place.
        fn part(&self, index: u64) -> (u64, Vec<u8>) {
            let Some(block) = index.checked_sub(1) else {
                let size = self.blocks * u64::from(self.block_len);
                return (0, [&[0x28, 0xb5, 0x2f, 0xfd, 0xe0][..], &size.to_le_bytes()].concat());
            };
            let is_last = block + 1 == self.blocks;
            let header = (self.block_len << 3 | u32::from(is_last)).to_le_bytes();
            (HEAD + block * (3 + u64::from(self.block_len)), header[..3].to_vec())
        }
    }

    impl Read for Frame {
        fn read(&mut self, buf: &mut [u8]) -> io::Result<usize> {
            let count = self.len().saturating_sub(self.position).min(buf.len() as u64);
            let end = self.position + count;
            buf.fill(0);
            let whole = 3 + u64::from(self.block_len);
            let first = self.position.saturating_sub(HEAD) / whole;
            for index in (first..=self.blocks).take_while(|index| self.part(*index).0 < end) {
                let (start, bytes) = self.part(index);
                for (at, byte) in (start..end).zip(bytes) {
                    if let Some(at) = at.checked_sub(self.position) {
                        buf[at as usize] = byte;
                    }
                }
            }
            self.position = end;
            Ok(count as usize)
        }
    }

    impl Seek for Frame {
        fn seek(&mut self, to: SeekFrom) -> io::Result<u64> {
            self.position = match to {
                SeekFrom::Start(position) => Some(position),
                SeekFrom::Current(count) => self.position.checked_add_signed(count),
                SeekFrom::End(count) => self.len().checked_add_signed(count),
            }
            .ok_or(io::ErrorKind::InvalidInput)?;
            Ok(self.position)
        }
    }

    #[test]
    fn the_walk_through_a_large_file_ends() {
        for (blocks, block_len, is_known) in [
            // 300 MB from an encoder with a window of 4 KB.
            (75_000, 4 << 10, true),
            (60_000, 128 << 10, true),
            (70_000, 20 << 10, false),
            (70_000, 128 << 10, false),
        ] {
            let frame = Frame { blocks, block_len, position: 0 };
            let (len, size) = (frame.len(), blocks * u64::from(block_len));
            let mut found = Found::default();
            let known = content_size(frame, len, &CancelToken::new(), &mut found).unwrap();
            assert_eq!((known, found.stated), (is_known, Some(size)), "{blocks} blocks of {block_len}");
            // The blocks that were looked at, of which each read has only some.
            assert!(found.least <= size && (found.least == size) == is_known, "{}", found.least);
        }
    }

    /// A frame of blocks of 128 KB of the same byte, each stored in 4 bytes. `stated` is the size in
    /// its header, if it has one.
    fn repeated(blocks: u32, stated: Option<u64>) -> Vec<u8> {
        let mut data = vec![0x28, 0xb5, 0x2f, 0xfd];
        match stated {
            // Eight bytes for the size, and a window of 128 KB.
            Some(size) => data.extend([&[0xc0, 0x38][..], &size.to_le_bytes()].concat()),
            None => data.extend([0x00, 0x38]),
        }
        for block in 0..blocks {
            let header = (MAX_BLOCK as u32) << 3 | 2 | u32::from(block + 1 == blocks);
            data.extend([&header.to_le_bytes()[..3], b"x"].concat());
        }
        data
    }

    fn listing_of(data: Vec<u8>) -> ArchiveListing {
        let folder = tempfile::tempdir().unwrap();
        let path = folder.path().join("a.zst");
        std::fs::write(&path, &data).unwrap();
        list_from(io::Cursor::new(data), &resolve_volume_set(&path).unwrap(), &CancelToken::new()).unwrap()
    }

    /// 4 bytes can be 128 KB. Without a size in the header, or with a file that is cut off, the
    /// blocks that were seen still tell how much there is at least.
    #[test]
    fn a_size_that_is_not_known_still_reaches_the_bomb_warning() {
        let whole = 3000 * MAX_BLOCK;
        // The library reads these frames like this.
        assert_eq!(zstd::decode_all(&repeated(3, None)[..]).unwrap(), vec![b'x'; 3 << 17]);
        assert_eq!(zstd::decode_all(&repeated(3, Some(3 << 17))[..]).unwrap().len(), 3 << 17);

        let known = listing_of(repeated(3000, Some(whole)));
        assert_eq!((known.total_uncompressed, known.size_hint, known.sizes_incomplete), (whole, None, false));
        assert!(crate::ops::zip_bomb_ratio(&known).is_some());

        let cut = |mut data: Vec<u8>| {
            data.truncate(data.len() - 4 * 1000);
            data
        };
        for (case, data, hint) in [
            ("no size", repeated(3000, None), whole),
            ("no size, cut off", cut(repeated(3000, None)), 2000 * MAX_BLOCK),
            ("cut off", cut(repeated(3000, Some(whole))), whole),
            ("more than stated, cut off", cut(repeated(3000, Some(5))), 2000 * MAX_BLOCK),
            ("a wrong size", repeated(3000, Some(5)), whole),
            ("data after it", [repeated(3000, Some(whole)), b"more".to_vec()].concat(), whole),
            ("two frames", [repeated(1000, None), repeated(2000, Some(2000 * MAX_BLOCK))].concat(), whole),
        ] {
            let listing = listing_of(data);
            assert_eq!(listing.size_hint, Some(hint), "{case}");
            // It is only a hint: the size that is shown stays unknown.
            assert!(listing.sizes_incomplete && listing.entries[0].size_unknown, "{case}");
            assert_eq!(listing.entries[0].size, listing.archive_size, "{case}");
            assert!(crate::ops::zip_bomb_ratio(&listing).is_some(), "{case}");
        }
        // A small file is no bomb, whatever is unknown about it.
        let small = listing_of(repeated(3, None));
        assert_eq!(small.size_hint, Some(3 << 17));
        assert!(crate::ops::zip_bomb_ratio(&small).is_none());
    }

    /// The size in the header is not certain then, but it is still good enough for a warning.
    #[test]
    fn a_size_that_is_only_stated_reaches_the_bomb_warning() {
        let folder = tempfile::tempdir().unwrap();
        let path = folder.path().join("a.zst");
        std::fs::write(&path, b"x").unwrap();
        for (blocks, is_stated) in [(70_000, true), (100, false)] {
            let frame = Frame { blocks, block_len: 128 << 10, position: 0 };
            let size = blocks * (128 << 10);
            // The archive is said to be small. Otherwise it would be no bomb.
            let mut vol_set = resolve_volume_set(&path).unwrap();
            vol_set.total_size = frame.len();
            let mut listing = list_from(frame, &vol_set, &CancelToken::new()).unwrap();
            assert_eq!(listing.size_hint, is_stated.then_some(size));
            assert_eq!((listing.sizes_incomplete, listing.entries[0].size_unknown), (is_stated, is_stated));
            listing.archive_size = 1 << 20;
            let is_bomb = crate::ops::zip_bomb_ratio(&listing).is_some();
            assert_eq!(is_bomb, is_stated, "{blocks}");
        }
    }
}
