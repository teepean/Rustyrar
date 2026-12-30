//! What adding to a ZIP and to a 7Z archive have in common.

use std::collections::HashMap;
use std::fs;
use std::io;
use std::path::{Path, PathBuf};

use crate::RustyRarError;
use crate::download_mark;
use crate::formats::{Inputs, collect_input_items, report};
use crate::progress::ProgressTracker;
use crate::security::normalize_archive_entry_path;
use crate::volume::{ArchiveSink, Unchanged};

/// The new entries for the archive at `path`, which has the entries `old`, given as name and whether
/// it is a folder. A name that is there already is an error, as one of the two would be lost when the
/// archive is extracted. Only a folder joins the one that is there.
pub(super) fn new_items<'a>(
    path: &Path,
    inputs: &[PathBuf],
    old: impl Iterator<Item = (&'a str, bool)>,
) -> Result<Inputs, RustyRarError> {
    let mut found = collect_input_items(inputs, path, false)?;
    let archive = fs::canonicalize(path)?;
    for item in &found.items {
        // One that is in a folder is left out by the search.
        if item.disk_path.file_name() == path.file_name()
            && fs::canonicalize(&item.disk_path).is_ok_and(|p| p == archive)
        {
            return Err(RustyRarError::InvalidInput(
                "an archive cannot be added to itself".to_owned(),
            ));
        }
    }
    for input in inputs {
        let is_real_dir = fs::symlink_metadata(input).is_ok_and(|meta| meta.is_dir());
        if is_real_dir && fs::canonicalize(input).is_ok_and(|dir| archive.starts_with(dir)) {
            let name = path.file_name().unwrap_or_default().to_string_lossy();
            report(&mut found.skipped, &name, "is the archive itself");
        }
    }

    // Every folder on the way to an entry is one too.
    let mut names: HashMap<String, Known> = HashMap::new();
    for (name, is_dir) in old {
        // An unsafe one is never extracted.
        let Ok(name) = normalize_archive_entry_path(name) else {
            continue;
        };
        for (at, _) in name.match_indices('/') {
            names.entry(name[..at].to_owned()).or_insert(Known::Parent);
        }
        let known = names.entry(name).or_insert(Known::Parent);
        *known = match (*known, is_dir) {
            (Known::File, _) | (_, false) => Known::File,
            (_, true) => Known::Dir,
        };
    }
    let mut clash = None;
    found.items.retain(|item| {
        let name = item.archive_path.as_str();
        let parents = name.match_indices('/').map(|(at, _)| &name[..at]);
        let below_file = parents
            .into_iter()
            .find(|p| names.get(*p) == Some(&Known::File));
        if let Some(file) = below_file {
            clash.get_or_insert(file.to_owned());
        }
        match names.get(name) {
            None => true,
            Some(Known::Parent) if item.is_dir() => true,
            Some(Known::Dir) if item.is_dir() => false,
            Some(_) => {
                clash.get_or_insert(name.to_owned());
                true
            }
        }
    });
    if let Some(name) = clash {
        return Err(RustyRarError::InvalidInput(format!(
            "'{name}' is already in the archive, and nothing was added"
        )));
    }
    if found.items.is_empty() {
        return Err(RustyRarError::InvalidInput(
            "there is nothing to add: the archive has these folders already".to_owned(),
        ));
    }
    Ok(found)
}

#[derive(Clone, Copy, PartialEq)]
enum Known {
    File,
    Dir,
    /// A folder that is only part of the path of an entry.
    Parent,
}

pub(super) fn encrypted() -> RustyRarError {
    RustyRarError::InvalidInput("cannot add entries to an encrypted archive".to_owned())
}

/// Why an archive cannot be changed without losing something of it.
pub(super) fn not_kept(what: &str) -> RustyRarError {
    RustyRarError::UnsupportedFormat(format!(
        "cannot add entries to this archive: {what} would be lost or damaged"
    ))
}

/// The new archive differs from what it should be. The old one is still in its place.
pub(super) fn not_the_same() -> RustyRarError {
    RustyRarError::Other(
        "the new archive does not have everything of the old one, which stays as it was".to_owned(),
    )
}

/// The place for the new archive, beside the old one, with its mode and its mark.
pub(super) fn create_sink(path: &Path, old: Unchanged) -> Result<ArchiveSink, RustyRarError> {
    let mut sink = ArchiveSink::create(path, None, true)?;
    sink.replace_only(old);
    Ok(sink)
}

/// Put the mark of the old archive on the new one.
pub(super) fn pass_on_mark(
    volumes: &[PathBuf],
    sink: &mut ArchiveSink,
    name: &Path,
    tracker: &ProgressTracker,
    skipped: &mut Vec<crate::model::SkippedEntry>,
) -> io::Result<()> {
    if !download_mark::pass_on(volumes, sink.temp()?) {
        tracker.set_unmarked_files(1);
        if cfg!(not(windows)) {
            report(skipped, &name.to_string_lossy(), download_mark::LOST);
        }
    }
    Ok(())
}
