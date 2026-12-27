import Foundation

// The formats the engine reads; see `detect.rs` in rustyrar-core.
private let compoundSuffixes = [".tar.gz", ".tar.zst", ".tar.bz2", ".tar.xz"]
private let archiveSuffixes = compoundSuffixes + [
    ".tgz", ".tzst", ".tbz2", ".tbz", ".txz",
    ".zip", ".7z", ".rar", ".tar", ".gz", ".zst", ".bz2", ".xz", ".iso", ".cab", ".lha", ".lzh",
]

/// Judges by the name only: the extension cannot look into the files.
public func isArchive(_ url: URL) -> Bool {
    guard !url.hasDirectoryPath else { return false }
    let name = url.lastPathComponent.lowercased()
    // `.zstd` is read too, but the folder name treats it like any other extension.
    // `.partN.rar` is covered by `.rar`; `.001` and `.r00` begin split archives.
    return (archiveSuffixes + [".zstd", ".001", ".r00"]).contains { name.hasSuffix($0) && name.count > $0.count }
}

/// The folder for "Extract to": the name without its whole suffix, as the engine's
/// `archive_folder_stem` gives it.
func archiveFolderStem(_ url: URL) -> String {
    let name = stripVolumeSuffix(url.lastPathComponent)
    let lower = name.lowercased()
    if let suffix = archiveSuffixes.first(where: { lower.hasSuffix($0) && name.count > $0.count }) {
        return String(name.dropLast(suffix.count))
    }
    return (name as NSString).deletingPathExtension
}

/// `a.7z.001` is `a.7z`; `a.part2.rar` and `a.r00` are `a.rar`.
private func stripVolumeSuffix(_ name: String) -> String {
    func replacing(_ pattern: String, with template: String) -> String? {
        guard let match = name.range(of: pattern, options: [.regularExpression, .caseInsensitive]) else { return nil }
        return name.replacingCharacters(in: match, with: template)
    }
    // Part numbers start at 1, except in the old `.r00` names.
    return replacing("(?<=.)\\.(?=[0-9]{3,6}$)(?!0+$)[0-9]+$", with: "")
        ?? replacing("(?<=.)\\.part(?!0+\\.)[0-9]{1,6}(?=\\.rar$)", with: "")
        ?? replacing("(?<=.)\\.r[0-9]{2,3}$", with: ".rar")
        ?? name
}

/// The name, without extension, of a new archive holding these items. Never empty, never hidden,
/// and without `/` and `:`.
public func archiveBaseName(for urls: [URL], isDirectory: (URL) -> Bool) -> String {
    var name = ""
    if urls.count == 1, let url = urls.first {
        name = url.lastPathComponent
        if !isDirectory(url) {
            name = withoutLeadingDots((name as NSString).deletingPathExtension)
        }
    } else if let first = urls.first {
        // Items from different folders are named after the first one's.
        name = first.deletingLastPathComponent().lastPathComponent
    }
    // The top folder of the startup disk is called "/".
    name = name == "/" ? "" : withoutLeadingDots(name)
    name = String(name.map { $0 == "/" || $0 == ":" ? "-" : $0 })
    // A file name can have 255 bytes, and the extension and a number must still fit.
    while name.utf8.count > 240 {
        name.removeLast()
    }
    return name.isEmpty ? L("Archive") : name
}

private func withoutLeadingDots(_ name: String) -> String {
    String(name.drop { $0 == "." })
}

/// `directory/name`, or with " 2", " 3" and so on before the extension if that exists.
public func uniqueURL(in directory: URL, name: String, exists: (URL) -> Bool) -> URL {
    var url = directory.appendingPathComponent(name)
    guard exists(url) else { return url }

    let lower = name.lowercased()
    var suffix = compoundSuffixes.first { lower.hasSuffix($0) && name.count > $0.count }
        .map { String(name.suffix($0.count)) } ?? ""
    if suffix.isEmpty, !(name as NSString).pathExtension.isEmpty {
        suffix = "." + (name as NSString).pathExtension
    }
    let stem = name.dropLast(suffix.count)

    var number = 2
    repeat {
        url = directory.appendingPathComponent("\(stem) \(number)\(suffix)")
        number += 1
    } while exists(url)
    return url
}
