import Foundation

public indirect enum MenuNode: Equatable {
    /// `checksum` is nil for every command but `.checksum`, where nil means all kinds.
    case item(title: String, command: FinderCommand, checksum: ChecksumKind?)
    case separator
    case submenu(title: String, children: [MenuNode])
}

/// The Finder menu for the selected items, modelled on 7-Zip's Windows menu.
public func menuModel(for urls: [URL], isDirectory: (URL) -> Bool, settings: FinderMenuSettings) -> [MenuNode] {
    guard !urls.isEmpty else { return [] }

    func item(_ command: FinderCommand, _ title: String) -> [MenuNode] {
        settings.enabled.contains(command) ? [.item(title: title, command: command, checksum: nil)] : []
    }

    var extract: [MenuNode] = []
    if urls.allSatisfy({ !isDirectory($0) && isArchive($0) }) {
        let folder = urls.count == 1 ? menuName(extractFolderName(urls[0])) : "*"
        if urls.count == 1 {
            extract += item(.open, L("Open Archive"))
        }
        extract += item(.extractFiles, L("Extract Files…"))
        extract += item(.extractHere, L("Extract Here"))
        extract += item(.extractToFolder, filled(L("Extract to \"%@/\""), folder))
        extract += item(.test, L("Test Archive"))
    }

    let base = archiveBaseName(for: urls, isDirectory: isDirectory)
    let sevenZip = menuName(base, suffix: ".7z")
    let zip = menuName(base, suffix: ".zip")
    let compress = item(.add, L("Add to Archive…"))
        + item(.email, L("Compress and Email…"))
        + item(.add7z, filled(L("Add to \"%@\""), sevenZip))
        + item(.email7z, filled(L("Compress to \"%@\" and Email"), sevenZip))
        + item(.addZip, filled(L("Add to \"%@\""), zip))
        + item(.emailZip, filled(L("Compress to \"%@\" and Email"), zip))

    var menu = extract + (extract.isEmpty || compress.isEmpty ? [] : [.separator]) + compress
    if settings.useSubmenu && !menu.isEmpty {
        menu = [.submenu(title: "RustyRAR", children: menu)]
    }

    // Its own menu also without the RustyRAR one, as in 7-Zip.
    if settings.enabled.contains(.checksum) {
        let kinds: [(String, ChecksumKind?)] = [
            ("CRC-32", .crc32), ("MD5", .md5), ("SHA-1", .sha1), ("SHA-256", .sha256), ("SHA-512", .sha512),
            (L("All"), nil),
        ]
        menu.append(.submenu(title: "CRC SHA", children: kinds.map {
            .item(title: $0.0, command: .checksum, checksum: $0.1)
        }))
    }
    return menu
}

/// All items with their titles for an archive and a file of this name, in the order of the menu. For Settings.
public func menuItems(named name: String) -> [(command: FinderCommand, title: String)] {
    let nodes = menuModel(for: [URL(exactPath: "/" + name + ".zip")], isDirectory: { _ in false }, settings: FinderMenuSettings(useSubmenu: false))
    return nodes.compactMap { node in
        switch node {
        case .item(let title, let command, _): return (command, title)
        // The only one that is left.
        case .submenu(let title, _): return (.checksum, title)
        case .separator: return nil
        }
    }
}

private func filled(_ template: String, _ name: String) -> String {
    // Not `String(format:)`: a bad translation must not crash.
    template.replacingOccurrences(of: "%@", with: name)
}

/// A file name on one line, without characters that change how the text around it looks.
public func singleLine(_ name: String) -> String {
    var scalars = String.UnicodeScalarView()
    for scalar in name.unicodeScalars {
        switch scalar.properties.generalCategory {
        case .control, .lineSeparator, .paragraphSeparator:
            scalars.append(" ")
        default:
            // Characters that reorder the text around them.
            let reorders = (0x202A...0x202E).contains(scalar.value) || (0x2066...0x2069).contains(scalar.value)
            scalars.append(reorders ? " " : scalar)
        }
    }
    return String(scalars)
}

/// A file name as shown in a menu title: one line, and not too long.
private func menuName(_ name: String, suffix: String = "") -> String {
    let line = singleLine(name)
    let limit = 40
    guard line.count > limit else { return line + suffix }
    return line.prefix(limit / 2) + "…" + line.suffix(limit / 2 - 1) + suffix
}
