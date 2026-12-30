/// The texts in the one window for messages that URLs have caused.
public struct NoticeList {
    static let limit = 50
    public private(set) var texts: [String] = []
    private var isTrusted = false

    public init() {}

    /// Messages about our own requests are all kept. One that any app or web page can cause is
    /// replaced by the next, and never takes the place of ours. Returns whether the texts changed.
    public mutating func add(_ text: String, isTrusted: Bool) -> Bool {
        if !isTrusted, self.isTrusted { return false }
        let before = texts
        if isTrusted, self.isTrusted {
            if !texts.contains(text) { texts.append(text) }
            if texts.count > Self.limit { texts.removeFirst() }
        } else {
            texts = [text]
            self.isTrusted = isTrusted
        }
        return texts != before
    }
}
