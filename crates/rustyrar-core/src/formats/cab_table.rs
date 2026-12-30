//! Checks the file table of a CAB, which has no checksum and which libarchive trusts. With a wrong
//! size in it, a file would come out cut off, and with a wrong count, files would be missing.

use std::fs::File;
use std::io::{self, BufRead, BufReader, Read, Seek, SeekFrom};
use std::path::Path;

use crate::RustyRarError;
use crate::progress::CancelToken;

/// Longer than any name the format allows.
const MAX_NAME: u64 = 1024;

/// A part of the data in the archive, with the files in it.
struct Folder {
    /// Where its first block is.
    start: u32,
    blocks: u16,
    /// The place of each file in the unpacked data, and its size.
    files: Vec<(u32, u32)>,
}

fn damaged(reason: &str) -> RustyRarError {
    RustyRarError::Damaged(format!("CAB archive error: {reason}"))
}

fn from_io(error: io::Error) -> RustyRarError {
    match error.kind() {
        io::ErrorKind::UnexpectedEof => damaged("the file is cut off"),
        _ => error.into(),
    }
}

/// Refuse a CAB that continues in another file. With `with_data`, also one whose files do not add
/// up to the data that it has.
pub(crate) fn check(
    path: &Path,
    with_data: bool,
    cancel: &CancelToken,
) -> Result<(), RustyRarError> {
    let file = File::open(path)?;
    let size = file.metadata()?.len();
    let mut reader = BufReader::new(file);
    let (folders, data_reserve) = read_table(&mut reader, cancel)?;
    if !with_data {
        return Ok(());
    }
    // A block has a header of 8 bytes. Folders do not share blocks, so there cannot be more.
    let mut blocks_left = size / 8;
    for mut folder in folders {
        let mut unpacked = 0u64;
        reader.seek(SeekFrom::Start(folder.start.into()))?;
        for _ in 0..folder.blocks {
            cancel.check()?;
            blocks_left = blocks_left
                .checked_sub(1)
                .ok_or_else(|| damaged("it has too many blocks"))?;
            let head: [u8; 8] = read(&mut reader)?;
            // Empty in a block that continues in another cabinet.
            match u16_at(&head, 6) {
                0 => return Err(several_files()),
                len => unpacked += u64::from(len),
            }
            reader.seek_relative(i64::from(data_reserve) + i64::from(u16_at(&head, 4)))?;
        }
        // The files follow each other without gaps.
        folder.files.sort_unstable();
        let mut end = 0u64;
        for (offset, len) in folder.files {
            if len > 0 && u64::from(offset) != end {
                return Err(damaged("the list of files does not fit the data"));
            }
            end += u64::from(len);
        }
        if end != unpacked {
            return Err(damaged("the list of files does not fit the data"));
        }
    }
    Ok(())
}

/// Returns the folders, and how many bytes a program has reserved in the header of each block.
fn read_table(
    reader: &mut BufReader<File>,
    cancel: &CancelToken,
) -> Result<(Vec<Folder>, u8), RustyRarError> {
    const PREVIOUS: u16 = 1;
    const NEXT: u16 = 2;
    const RESERVE: u16 = 4;
    let head: [u8; 36] = read(reader)?;
    if !head.starts_with(b"MSCF") {
        return Err(damaged("the start of the file is damaged"));
    }
    let files_at = u32_at(&head, 16);
    let (folder_count, file_count) = (u16_at(&head, 26), u16_at(&head, 28));
    let (flags, number) = (u16_at(&head, 30), u16_at(&head, 34));
    if flags & (PREVIOUS | NEXT) != 0 {
        return Err(several_files());
    }
    // It can be complete, but libarchive refuses it as "multivolume".
    if number != 0 {
        return Err(RustyRarError::UnsupportedFormat(format!(
            "CAB that is marked as number {} of a set, which macOS cannot read",
            u32::from(number) + 1
        )));
    }
    let (mut folder_reserve, mut data_reserve) = (0, 0);
    if flags & RESERVE != 0 {
        let reserve: [u8; 4] = read(reader)?;
        (folder_reserve, data_reserve) = (reserve[2], reserve[3]);
        reader.seek_relative(u16_at(&reserve, 0).into())?;
    }
    let mut folders = Vec::new();
    for _ in 0..folder_count {
        let folder: [u8; 8] = read(reader)?;
        reader.seek_relative(folder_reserve.into())?;
        folders.push(Folder {
            start: u32_at(&folder, 0),
            blocks: u16_at(&folder, 4),
            files: Vec::new(),
        });
    }
    reader.seek(SeekFrom::Start(files_at.into()))?;
    for _ in 0..file_count {
        cancel.check()?;
        let file: [u8; 16] = read(reader)?;
        let folder = u16_at(&file, 8);
        // These numbers stand for a folder of the cabinet before or after.
        if folder >= 0xfffd {
            return Err(several_files());
        }
        let folder = folders
            .get_mut(usize::from(folder))
            .ok_or_else(|| damaged("the list of files is damaged"))?;
        folder.files.push((u32_at(&file, 4), u32_at(&file, 0)));
        let mut name = Vec::new();
        reader
            .take(MAX_NAME)
            .read_until(0, &mut name)
            .map_err(from_io)?;
        if name.last() != Some(&0) {
            return Err(damaged("the list of files is damaged"));
        }
    }
    Ok((folders, data_reserve))
}

fn several_files() -> RustyRarError {
    RustyRarError::UnsupportedFormat("CAB that is split into several files".to_owned())
}

fn read<const N: usize>(reader: &mut impl Read) -> Result<[u8; N], RustyRarError> {
    let mut bytes = [0; N];
    reader.read_exact(&mut bytes).map_err(from_io)?;
    Ok(bytes)
}

fn u16_at(bytes: &[u8], at: usize) -> u16 {
    u16::from_le_bytes([bytes[at], bytes[at + 1]])
}

fn u32_at(bytes: &[u8], at: usize) -> u32 {
    u32::from_le_bytes([bytes[at], bytes[at + 1], bytes[at + 2], bytes[at + 3]])
}
