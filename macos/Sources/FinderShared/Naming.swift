import Foundation
import UniformTypeIdentifiers

// The formats the engine reads; see `detect.rs` in rustyrar-core. It opens `.gzip` and `.bz` by their
// content. To macOS they are the same types as `.gz` and `.bz2`.
private let compoundSuffixes = [".tar.gz", ".tar.gzip", ".tar.zst", ".tar.bz2", ".tar.bz", ".tar.xz"]
private let archiveSuffixes = compoundSuffixes + [
    ".tgz", ".tzst", ".tbz2", ".tbz", ".txz",
    ".zip", ".7z", ".rar", ".tar", ".gz", ".gzip", ".zst", ".bz2", ".bz", ".xz", ".iso", ".cab", ".lha", ".lzh",
]

/// Judges by the name only: the extension cannot look into the files.
public func isArchive(_ url: URL) -> Bool {
    guard !url.hasDirectoryPath else { return false }
    let name = url.lastPathComponent.lowercased()
    // `.zstd` is read too, but the folder name treats it like any other extension.
    // `.partN.rar` is covered by `.rar`; `.001` and `.r00` begin split archives.
    return (archiveSuffixes + [".zstd", ".001", ".r00"]).contains { name.hasSuffix($0) && name.count > $0.count }
}

/// The folder for "Extract to": the name without its whole suffix. A copy of the engine's
/// `archive_folder_stem`, tested with the same names.
public func archiveFolderStem(_ url: URL) -> String {
    let name = stripVolumeSuffix(url.lastPathComponent)
    // Bytes, not `Character`s, as in the engine.
    let lower = name.utf8.map { (65...90).contains($0) ? $0 + 32 : $0 }
    var stem: String
    if let suffix = archiveSuffixes.first(where: { lower.count > $0.utf8.count && lower.suffix($0.utf8.count).elementsEqual($0.utf8) }) {
        stem = String(decoding: name.utf8.dropLast(suffix.utf8.count), as: UTF8.self)
    } else {
        // Rust's `file_stem`: cut at the last dot, unless that is the first character.
        // (`deletingPathExtension` keeps an "extension" with a space in it.)
        let scalars = name.unicodeScalars
        if let dot = scalars.lastIndex(of: "."), dot != scalars.startIndex {
            stem = String(scalars[..<dot])
        } else {
            stem = name
        }
    }
    let isHidden = stem.unicodeScalars.allSatisfy { $0 == "." || $0 == " " }
    return isHidden || stem.utf8.contains(UInt8(ascii: "/")) ? "archive" : stem
}

/// The name of the folder that "Extract to" makes, also for the title of the menu item.
public func extractFolderName(_ archive: URL) -> String { withoutPackageSuffix(archiveFolderStem(archive)) }

/// Finder shows a folder like `Foo.app` as an app, which does not work with the wrong files in it. In the Applications
/// folder it could also be an installed one.
public func withoutPackageSuffix(_ name: String) -> String {
    var name = name
    while let dot = name.unicodeScalars.lastIndex(of: "."), isPackageSuffix(String(name.unicodeScalars[dot...].dropFirst())) {
        name = String(name.unicodeScalars[..<dot])
    }
    return name.unicodeScalars.allSatisfy { $0 == "." || $0 == " " } ? "archive" : name
}

private func isPackageSuffix(_ suffix: String) -> Bool {
    if packageSuffixes.contains(suffix.lowercased()) { return true }
    // macOS makes up a type for what it does not know.
    guard !suffix.isEmpty, let type = UTType(filenameExtension: suffix, conformingTo: .package) else { return false }
    return !type.isDynamic
}

/// Also where macOS does not know the type.
private let packageSuffixes: Set<String> = [
    "app", "appex", "bundle", "framework", "xcframework", "pkg", "mpkg", "plugin", "prefpane", "kext", "dext", "systemextension", "xpc", "saver", "qlgenerator",
    "mdimporter", "component", "osax", "service", "workflow", "action", "scptd", "wdgt", "colorpicker", "driver", "sparsebundle",
]

/// `a.7z.001` is `a.7z`; `a.part2.rar` and `a.r00` are `a.rar`.
private func stripVolumeSuffix(_ name: String) -> String {
    func replacing(_ pattern: String, with template: String) -> String? {
        guard let match = name.range(of: pattern, options: [.regularExpression, .caseInsensitive]) else { return nil }
        return name.replacingCharacters(in: match, with: template)
    }
    // `(?s)` lets "." match a line break, and `\z` is the very end: `$` also matches before a last
    // line break. Part numbers start at 1, except in the old `.r00` names.
    return replacing("(?s)(?<=.)\\.(?=[0-9]{3,6}\\z)(?!0+\\z)[0-9]+\\z", with: "")
        ?? replacing("(?s)(?<=.)\\.part(?!0+\\.)[0-9]{1,6}(?=\\.rar\\z)", with: "")
        ?? replacing("(?s)(?<=.)\\.r[0-9]{2,3}\\z", with: ".rar")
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
    // Scalars: a `:` and a following combining mark are one `Character`.
    var scalars = String.UnicodeScalarView()
    for scalar in name.unicodeScalars {
        scalars.append(scalar == "/" || scalar == ":" ? "-" : scalar)
    }
    name = String(scalars)
    // A file name can have 255 bytes, and the extension and a number must still fit.
    while name.utf8.count > 240 {
        name.removeLast()
    }
    return name.isEmpty ? L("Archive") : name
}

private func withoutLeadingDots(_ name: String) -> String {
    String(name.unicodeScalars.drop { $0 == "." })
}

/// `directory/name`, or with " 2", " 3" and so on before the extension if that exists.
public func uniqueURL(in directory: URL, name: String, exists: (URL) -> Bool) -> URL {
    var url = directory.appending(exactName: name)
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
        url = directory.appending(exactName: "\(stem) \(number)\(suffix)")
        number += 1
    } while exists(url)
    return url
}
