//! Notes about links in a new archive that lead nowhere without the disk they come from.

use std::collections::HashMap;
use std::path::{Component, Path};

use crate::formats::{InputItem, ItemKind, archive_name, report};
use crate::model::SkippedEntry;

/// More links than any system follows on one path.
pub(crate) const MAX_LINKS: usize = 40;

/// Report every link that is absolute, leads out of `items`, or has a target that is not among them.
/// The link is stored all the same.
pub(super) fn report_links(items: &[InputItem], skipped: &mut Vec<SkippedEntry>) {
    let is_link = |item: &&InputItem| matches!(item.kind, ItemKind::Symlink(_));
    if !items.iter().any(|item| is_link(&item)) {
        return;
    }
    let kinds: HashMap<&str, &ItemKind> =
        items.iter().map(|item| (item.archive_path.as_str(), &item.kind)).collect();
    for item in items.iter().filter(is_link) {
        let ItemKind::Symlink(target) = &item.kind else { continue };
        let shown = target.display();
        let reason = match follow(&item.archive_path, target, &kinds) {
            End::Inside => continue,
            End::Outside => format!(
                "the link is stored, but its target '{shown}' is outside the archive, so the link \
                 is left out when RustyRAR extracts it"
            ),
            End::Missing => {
                format!("the link is stored, but its target '{shown}' is not in the archive")
            }
            End::Circle => format!("the link is stored, but its target '{shown}' leads in a circle"),
        };
        report(skipped, &item.archive_path, reason);
    }
}

enum End {
    Inside,
    Outside,
    Missing,
    Circle,
}

/// Where the link `name` leads, step by step and through other links, as the system would go.
fn follow(name: &str, target: &Path, kinds: &HashMap<&str, &ItemKind>) -> End {
    /// The parts of a relative path, last one first, with the names that they have in an archive.
    fn steps(path: &Path) -> Option<Vec<String>> {
        let parts = path.components().rev().map(|part| match part {
            Component::RootDir | Component::Prefix(_) => None,
            Component::ParentDir => Some("..".to_owned()),
            Component::CurDir => Some(".".to_owned()),
            Component::Normal(name) => Some(archive_name(Path::new(name)).0),
        });
        parts.collect()
    }

    let mut at: Vec<String> = name.split('/').map(str::to_owned).collect();
    at.pop();
    let Some(mut todo) = steps(target) else {
        return End::Outside;
    };
    let mut links = 0;
    while let Some(step) = todo.pop() {
        match step.as_str() {
            "." => {}
            ".." => {
                if at.pop().is_none() {
                    return End::Outside;
                }
            }
            _ => {
                at.push(step);
                match kinds.get(at.join("/").as_str()) {
                    None => return End::Missing,
                    Some(ItemKind::Symlink(next)) => {
                        links += 1;
                        if links > MAX_LINKS {
                            return End::Circle;
                        }
                        let Some(next) = steps(next) else {
                            return End::Outside;
                        };
                        at.pop();
                        todo.extend(next);
                    }
                    Some(ItemKind::File) if !todo.is_empty() => return End::Missing,
                    Some(_) => {}
                }
            }
        }
    }
    // The folder that everything is extracted to is no entry.
    if at.is_empty() { End::Missing } else { End::Inside }
}

#[cfg(all(test, unix))]
mod tests {
    use crate::formats::collect_input_items;
    use std::fs;
    use std::os::unix::fs::symlink;
    use std::path::{Path, PathBuf};
    use tempfile::TempDir;

    /// The path and the reason of each note for `inputs`, which are in `dir`.
    fn notes(dir: &Path, inputs: &[&str]) -> Vec<(String, String)> {
        let inputs: Vec<PathBuf> = inputs.iter().map(|name| dir.join(name)).collect();
        let found = collect_input_items(&inputs, &dir.join("a.zip"), false).unwrap();
        found.skipped.into_iter().map(|note| (note.path, note.reason)).collect()
    }

    fn with_files(names: &[&str]) -> TempDir {
        let tmp = TempDir::new().unwrap();
        for name in names {
            let path = tmp.path().join(name);
            fs::create_dir_all(path.parent().unwrap()).unwrap();
            fs::write(path, "data").unwrap();
        }
        tmp
    }

    #[test]
    fn ordinary_links_have_no_note() {
        let tmp = with_files(&[
            "A.framework/Versions/A/A",
            "A.framework/Versions/A/Resources/Info.plist",
            "web/node_modules/tool/bin/run.js",
            "web/back\\slash.txt",
        ]);
        let link = |target: &str, name: &str| {
            let path = tmp.path().join(name);
            fs::create_dir_all(path.parent().unwrap()).unwrap();
            symlink(target, path).unwrap();
        };
        link("A", "A.framework/Versions/Current");
        link("Versions/Current/A", "A.framework/A");
        link("Versions/Current/Resources", "A.framework/Resources");
        link("../tool/bin/run.js", "web/node_modules/.bin/run");
        link("./tool/", "web/node_modules/same");
        link("..", "web/node_modules/up");
        link("back\\slash.txt", "web/renamed");
        // Out of the folder and back into it, or into another input.
        link("../../web/node_modules", "web/node_modules/again");
        link("../A.framework/Resources/Info.plist", "web/other");
        let found = notes(tmp.path(), &["A.framework", "web"]);
        // This one is about its name.
        assert_eq!(found.len(), 1, "{found:?}");
        assert!(found[0].1.starts_with("stored as"), "{found:?}");
    }

    #[test]
    fn links_that_need_something_else_have_one() {
        let tmp = with_files(&["src/a.txt", "beside.txt"]);
        let src = tmp.path().join("src");
        let inside = src.join("a.txt").to_str().unwrap().to_owned();
        let (outside, missing) = ("is outside the archive", "is not in the archive");
        let all = [
            ("absolute", "/etc/hosts", outside),
            ("absolute-inside", inside.as_str(), outside),
            ("below-a-file", "a.txt/x", missing),
            ("beside", "../beside.txt", missing),
            ("circle", "circle", "leads in a circle"),
            ("circle-1", "circle-2", "leads in a circle"),
            ("circle-2", "./circle-1", "leads in a circle"),
            ("gone", "gone.txt", missing),
            ("top", "..", missing),
            ("up", "../../../x", outside),
            ("via", "up/y", outside),
        ];
        for (name, target, _) in all {
            symlink(target, src.join(name)).unwrap();
        }
        let mut found = notes(tmp.path(), &["src"]);
        found.sort();
        assert_eq!(found.len(), all.len(), "{found:?}");
        for ((path, reason), (name, target, text)) in found.iter().zip(all) {
            assert_eq!(*path, format!("src/{name}"));
            assert!(reason.contains(&format!("'{target}' {text}")), "{path}: {reason}");
        }
        // A link that is packed without its target, and with it.
        symlink("beside.txt", tmp.path().join("link")).unwrap();
        assert_eq!(notes(tmp.path(), &["link"]).len(), 1);
        assert_eq!(notes(tmp.path(), &["link", "beside.txt"]), []);
    }
}
