import FinderShared
import Foundation
import UniformTypeIdentifiers

// How the rows of the archive window look. Names and all other texts of an archive come from strangers.

/// A name on one line, without marks that change its direction, and not too long to draw. A long gap, which could
/// push the real end of the name away, is "…".
public func displayName(_ name: String) -> String {
    let limit = 400, widestGap = 3
    var scalars = String.UnicodeScalarView(), gap = String.UnicodeScalarView()
    func closeGap() {
        scalars += gap.count > widestGap ? " … ".unicodeScalars : gap
        gap = String.UnicodeScalarView()
    }
    for scalar in name.unicodeScalars {
        // What has no width can only be a part of a gap, and else belongs to an emoji or a word.
        if isBlank(scalar) || !gap.isEmpty && scalar.properties.isDefaultIgnorableCodePoint {
            if gap.count <= widestGap { gap.append(scalar) }
        } else {
            closeGap()
            scalars.append(scalar)
        }
    }
    closeGap()
    if scalars.count > limit {
        var short = String.UnicodeScalarView(scalars.prefix(limit / 2))
        short.append("…")
        short += scalars.suffix(limit / 2)
        scalars = short
    }
    // The marks for a direction, which `singleLine` leaves.
    let marks: Set<UInt32> = [0x061C, 0x200E, 0x200F]
    return singleLine(String(String.UnicodeScalarView(scalars.map { marks.contains($0.value) ? " " : $0 })))
}

private func isBlank(_ scalar: Unicode.Scalar) -> Bool {
    guard !scalar.isASCII else { return scalar.value <= 0x20 || scalar.value == 0x7F }
    // The Braille pattern without dots and the Hangul fillers look like spaces, but are none for Unicode.
    return scalar.properties.isWhitespace || [0x2800, 0x3164, 0x115F, 0x1160, 0xFFA0].contains(scalar.value)
}

public func sizeText(_ bytes: UInt64) -> String {
    ByteCountFormatter.string(fromByteCount: Int64(clamping: bytes), countStyle: .file)
}

extension EntryNode {
    /// "a.txt → target" for a link.
    public var displayName: String {
        let name = RustyRARKit.displayName(name)
        guard isLink else { return name }
        return name + " → " + (entry?.linkTarget.map(RustyRARKit.displayName) ?? L("link"))
    }

    /// For the icon, and nil for a name without a usable extension.
    public var fileType: UTType? {
        let suffix = (name as NSString).pathExtension
        guard !isFolder, (1...20).contains(suffix.utf8.count) else { return nil }
        return UTType(filenameExtension: suffix)
    }

    public var kindText: String {
        if isFolder { return L("Folder") }
        if isLink { return L("Link") }
        return fileType?.localizedDescription ?? L("File")
    }

    /// Empty if the archive does not tell.
    public func text(for column: SortKey) -> String {
        switch column {
        case .name: return displayName
        case .size: return isFolder ? "—" : size.map(sizeText) ?? ""
        case .packed: return packedSize.map(sizeText) ?? ""
        case .modified: return entry?.modified.map(dateText) ?? ""
        case .ratio: return ratio.map { "\(Int($0.rounded()))%" } ?? ""
        case .crc: return crc32.map { String(format: "%08X", $0) } ?? ""
        case .method: return method.map(RustyRARKit.displayName) ?? ""
        }
    }

    /// What VoiceOver reads for the row.
    public var spokenText: String {
        let size = isFolder ? "" : self.size.map(sizeText) ?? L("unknown size")
        return [displayName, kindText, size].filter { !$0.isEmpty }.joined(separator: ", ")
    }
}

extension SameName {
    /// Beside the name of the row.
    public var note: String {
        switch self {
        case .replaced: return L("replaced by a later item")
        case .fileAndFolder: return L("same name twice")
        }
    }

    func reason(_ name: String) -> String {
        switch self {
        case .replaced:
            return fill(L("This \"%@\" can't be extracted, because the archive has a later item with the same name that replaces it."), name)
        case .fileAndFolder:
            return fill(L("\"%@\" can't be extracted on its own, because the archive has both a file and a folder with this name."), name)
        }
    }
}

// The engine gives a time without a zone, so it is shown as it is. Formatters are made once, as that is slow.
private func formatter(_ change: (DateFormatter) -> Void) -> DateFormatter {
    let formatter = DateFormatter()
    formatter.timeZone = TimeZone(identifier: "GMT")
    change(formatter)
    return formatter
}
private let engineDate = formatter {
    $0.locale = Locale(identifier: "en_US_POSIX")
    $0.dateFormat = "yyyy-MM-dd HH:mm:ss"
}
private let shownDate = formatter {
    $0.dateStyle = .medium
    $0.timeStyle = .short
}

/// The text of the engine itself if it is not as expected.
func dateText(_ text: String) -> String {
    engineDate.date(from: text).map(shownDate.string) ?? displayName(text)
}

extension ExtractWarning {
    /// Why Quick Look does not show the file.
    var quickLookReason: String {
        switch self {
        case .zipBomb: return L("This file is not shown here, because the archive unpacks to so much more than its own size that it may be harmful.")
        case .large(let bytes): return fill(L("This file is not shown here, because it is very large (%@)."), sizeText(bytes))
        case .lowSpace(let needed, let free):
            return fill(L("This file is not shown here. It needs %@ on the disk, and %@ is free."), sizeText(needed), sizeText(free))
        }
    }
}

/// Shown by Quick Look instead of the file.
func quickLookText(_ reason: String) -> String { reason + "\n\n" + L("To open it anyway, double-click it in the archive window.") }

/// "128 items, 240 MB"
public func statusText(items: Int, size: TotalSize) -> String {
    let count = items == 1 ? L("1 item") : fill(L("%@ items"), items.formatted())
    // With nothing known, there is nothing to tell.
    if !size.isComplete, size.known == 0 { return count }
    return count + ", " + (size.isComplete ? sizeText(size.known) : fill(L("at least %@"), sizeText(size.known)))
}
