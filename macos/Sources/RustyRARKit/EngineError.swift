import FinderShared
import Foundation

/// An error of the engine. `rustyrar.h` lists the codes. The message is English, and never has a
/// password in it.
public struct EngineError: Error, Equatable {
    public let code: String
    public let message: String
    /// Files of the user that a failed or cancelled extraction could not put back. The user must know where they are.
    public let leftFiles: [LeftFile]

    public init(code: String, message: String, leftFiles: [LeftFile] = []) {
        self.code = code
        self.message = message
        self.leftFiles = leftFiles
    }

    /// The one place that says it to the user, with the detail of the engine on a second line.
    public var userText: String {
        let text: String
        switch code {
        case "password_required": text = L("This archive needs a password.")
        case "invalid_password": text = L("Wrong password, or the archive is damaged.")
        case "cancelled": text = L("Cancelled.")
        case "already_exists": text = L("A file with the same name is in the way.")
        case "unsupported": text = L("This archive, or something in it, is not supported.")
        case "unsafe_path": text = L("The archive has an item with a name or path that is not allowed.")
        case "damaged": text = L("The archive is damaged.")
        case "io": text = L("A disk or file could not be read or written.")
        case "invalid_request": text = L("Something that is needed is missing, or can't be used.")
        default: text = L("Something went wrong.")
        }
        return message.isEmpty ? text : text + "\n" + message
    }
}

extension EngineError: LocalizedError {
    public var errorDescription: String? { userText }
}

/// A file that was to be replaced, and does not have its old name now.
public struct LeftFile: Decodable, Equatable, Sendable {
    public let path: URL
    /// Nil if only an empty file of the extraction may be left at `path`.
    public let now: URL?
    /// From the engine, in English.
    public let reason: String

    private enum Keys: String, CodingKey { case path, now, reason }

    public init(path: URL, now: URL?, reason: String) {
        self.path = path
        self.now = now
        self.reason = reason
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: Keys.self)
        path = URL(exactPath: try container.decode(String.self, forKey: .path))
        now = try container.decodeIfPresent(String.self, forKey: .now).map(URL.init(exactPath:))
        reason = try container.decode(String.self, forKey: .reason)
    }

    /// Where the user finds it.
    var place: URL { now ?? path }

    var userText: String {
        let text = now == nil ? fill(L("An empty file may be left here: %@"), singleLine(path.exactPath))
            : notPutBackText(path.lastPathComponent, place)
        return reason.isEmpty ? text : text + " (" + singleLine(reason) + ")"
    }
}

/// Puts the values where the template has `%@`. Not `String(format:)`: a bad translation must not
/// crash, and a file name with a `%` must stay as it is.
public func fill(_ template: String, _ values: String...) -> String {
    let parts = template.components(separatedBy: "%@")
    return parts.enumerated().map { index, part in
        index == 0 ? part : (index <= values.count ? values[index - 1] : "%@") + part
    }.joined()
}
