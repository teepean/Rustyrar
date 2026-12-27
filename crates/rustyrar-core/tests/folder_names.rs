use std::path::Path;

use rustyrar_core::{ExtractTarget, archive_folder_stem, resolve_extract_destination};

/// The Finder menu reads the same file.
#[test]
fn folder_names_are_the_same_as_in_the_mac_menu() {
    let cases: Vec<(String, String)> =
        serde_json::from_str(include_str!("fixtures/folder_names.json")).unwrap();
    let wrong: Vec<_> = cases
        .iter()
        .map(|(name, folder)| (name, folder, archive_folder_stem(Path::new(name))))
        .filter(|(_, folder, found)| *folder != found)
        .collect();
    assert!(wrong.is_empty(), "(name, expected, found): {wrong:?}");
}

#[test]
fn extracting_to_a_folder_never_leaves_the_parent() {
    for name in ["...zip", "..zip", "..a.001", "...001"] {
        let destination =
            resolve_extract_destination(&Path::new("parent").join(name), &ExtractTarget::ToFolder);
        assert_eq!(destination, Path::new("parent").join("archive"), "{name}");
    }
}
