import Foundation

/// What the Finder extension asks the app to do, carried in a `rustyrar://` URL:
/// `rustyrar://run?cmd=…&kind=…&token=…&p=…`, one `p` for each path.
///
/// Any app or web page can open such a URL, so parsing refuses whatever is not exactly right.
public struct FinderRequest: Equatable {
    public var command: FinderCommand
    public var checksum: ChecksumKind?
    public var paths: [String]
    public var token: String?

    public init(command: FinderCommand, checksum: ChecksumKind? = nil, paths: [String], token: String? = nil) {
        self.command = command
        self.checksum = checksum
        self.paths = paths
        self.token = token
    }

    public var url: URL {
        var query = ["cmd=\(command.rawValue)"]
        if let checksum {
            query.append("kind=\(checksum.rawValue)")
        }
        if let token {
            let plain = CharacterSet(charactersIn: base64URLCharacters)
            query.append("token=\(token.addingPercentEncoding(withAllowedCharacters: plain) ?? "")")
        }
        query += paths.map { "p=\(encodePath($0))" }
        // Only ASCII that needs no escaping, or percent escapes.
        return URL(string: "rustyrar://run?" + query.joined(separator: "&"))!
    }

    public init?(url: URL) {
        guard let parts = URLComponents(url: url, resolvingAgainstBaseURL: true),
              parts.scheme?.lowercased() == "rustyrar", parts.host == "run", parts.path.isEmpty, parts.fragment == nil,
              parts.user == nil, parts.password == nil, parts.port == nil,
              let items = parts.queryItems
        else { return nil }

        var command: FinderCommand?
        var checksum: ChecksumKind?
        var token: String?
        var paths: [String] = []
        for item in items {
            guard let value = item.value else { return nil }
            switch item.name {
            case "cmd" where command == nil:
                guard let known = FinderCommand(rawValue: value) else { return nil }
                command = known
            case "kind" where checksum == nil:
                guard let known = ChecksumKind(rawValue: value) else { return nil }
                checksum = known
            case "token" where token == nil && !value.isEmpty:
                token = value
            case "p":
                guard let path = decodePath(value) else { return nil }
                paths.append(path)
            default:
                return nil
            }
        }
        guard let command, !paths.isEmpty, checksum == nil || command == .checksum else { return nil }
        self.init(command: command, checksum: checksum, paths: paths, token: token)
    }
}

private let base64URLCharacters = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_"

private func encodePath(_ path: String) -> String {
    Data(path.utf8).base64EncodedString()
        .replacingOccurrences(of: "+", with: "-")
        .replacingOccurrences(of: "/", with: "_")
        .replacingOccurrences(of: "=", with: "")
}

/// Nil unless the value is URL-safe base64 of an absolute path in UTF-8 without NUL.
private func decodePath(_ value: String) -> String? {
    guard value.utf8.allSatisfy({ base64URLCharacters.utf8.contains($0) }) else { return nil }
    var base64 = value
        .replacingOccurrences(of: "-", with: "+")
        .replacingOccurrences(of: "_", with: "/")
    base64 += String(repeating: "=", count: (4 - base64.utf8.count % 4) % 4)
    guard let data = Data(base64Encoded: base64), data.first == UInt8(ascii: "/"), !data.contains(0)
    else { return nil }
    let path = String(decoding: data, as: UTF8.self)
    // Invalid UTF-8 was replaced, so the bytes differ.
    return path.utf8.elementsEqual(data) ? path : nil
}
