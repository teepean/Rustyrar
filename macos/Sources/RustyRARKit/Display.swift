import FinderShared
import Foundation
import UniformTypeIdentifiers

// How the rows of the archive window look. Names and all other texts of an archive come from strangers.

/// A name on one line, without marks that change its direction, and not too long to draw.
public func displayName(_ name: String) -> String {
    let limit = 400
    let count = name.unicodeScalars.count
    var scalars = String.UnicodeScalarView()
    if count > limit {
        scalars += name.unicodeScalars.prefix(limit / 2)
        scalars.append("…")
        scalars += name.unicodeScalars.suffix(limit / 2)
    } else {
        scalars = name.unicodeScalars
    }
    // The marks for a direction, which `singleLine` leaves.
    let marks: Set<UInt32> = [0x061C, 0x200E, 0x200F]
    return singleLine(String(String.UnicodeScalarView(scalars.map { marks.contains($0.value) ? " " : $0 })))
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

/// "128 items, 240 MB"
public func statusText(items: Int, size: TotalSize) -> String {
    let count = items == 1 ? L("1 item") : fill(L("%@ items"), items.formatted())
    // With nothing known, there is nothing to tell.
    if !size.isComplete, size.known == 0 { return count }
    return count + ", " + (size.isComplete ? sizeText(size.known) : fill(L("at least %@"), sizeText(size.known)))
}
