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
    /// Set if the paths are only some of those of a large request.
    public var part: Part?

    /// `part=<id>.<number>.<count>` in the URL.
    public struct Part: Equatable {
        /// The same in all parts of a request.
        public var id: String
        /// From 1 to `count`.
        public var number: Int
        public var count: Int

        static let maxCount = 10_000

        init(id: String, number: Int, count: Int) {
            self.id = id
            self.number = number
            self.count = count
        }

        init?(_ text: String) {
            let fields = text.split(separator: ".", omittingEmptySubsequences: false)
            guard fields.count == 3, (1...64).contains(fields[0].utf8.count),
                  let number = Int(fields[1]), let count = Int(fields[2]),
                  (2...Self.maxCount).contains(count), (1...count).contains(number)
            else { return nil }
            self.init(id: String(fields[0]), number: number, count: count)
        }
    }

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
        if let part {
            query.append("part=\(part.id).\(part.number).\(part.count)")
        }
        query += paths.map { "p=\(encodePath($0))" }
        // Only ASCII that needs no escaping, or percent escapes.
        return URL(string: "rustyrar://run?" + query.joined(separator: "&"))!
    }

    /// Starts the app so that it makes the token, and asks for nothing. Any app can open it.
    public static let prepareURL = URL(string: "rustyrar://prepare")!

    public static func isPrepareURL(_ url: URL) -> Bool { url.absoluteString == prepareURL.absoluteString }

    /// For when another app than ours could get the URL: with the token, it could do as it likes.
    public static func withoutToken(_ url: URL) -> URL {
        guard var request = FinderRequest(url: url) else { return url }
        request.token = nil
        return request.url
    }

    /// The bytes of paths that one URL may carry.
    public static let partLimit = 200_000

    /// The URL, or several if there are very many paths. `RequestHandler` puts them together again.
    public func urls(limit: Int = partLimit) -> [URL] {
        var groups: [[String]] = [[]]
        var size = 0
        for path in paths {
            // Base64, and "&p=".
            let length = path.utf8.count * 4 / 3 + 5
            if size + length > limit, !groups[groups.count - 1].isEmpty {
                groups.append([])
                size = 0
            }
            groups[groups.count - 1].append(path)
            size += length
        }
        guard groups.count > 1, groups.count <= Part.maxCount else { return [url] }
        let id = UUID().uuidString
        return groups.enumerated().map { index, paths in
            var request = self
            request.paths = paths
            request.part = Part(id: id, number: index + 1, count: groups.count)
            return request.url
        }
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
        var part: Part?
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
            case "part" where part == nil:
                guard let known = Part(value) else { return nil }
                part = known
            case "p":
                guard let path = decodePath(value) else { return nil }
                paths.append(path)
            default:
                return nil
            }
        }
        guard let command, !paths.isEmpty, checksum == nil || command == .checksum else { return nil }
        self.init(command: command, checksum: checksum, paths: paths, token: token)
        self.part = part
    }
}

/// Reads the token until it is there, or gives up. For the first use, when the app is only just starting.
@MainActor public func firstToken(limit: Duration = .seconds(5), every: Duration = .milliseconds(100),
                                  read: @MainActor () -> String?) async -> String? {
    let end = ContinuousClock.now + limit
    while true {
        if let token = read() { return token }
        guard ContinuousClock.now < end else { return nil }
        try? await Task.sleep(for: every)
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
