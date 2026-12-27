import FinderShared
import Foundation

/// What an archive window shows and does, without its views.
@MainActor public final class ArchiveBrowser: ObservableObject {
    public enum State: Equatable, Sendable {
        case reading
        /// The user gave no password for the names.
        case locked
        case failed(String)
        case open
    }

    /// What has happened to the archive since it was read.
    public enum Trouble: Equatable, Sendable {
        case changed, missing
    }

    public struct Rows: Sendable {
        public let tree: EntryTree
        /// What was searched for, and nil if nothing was.
        public let found: [EntryNode]?
    }

    public struct PasswordQuestion: Equatable, Sendable {
        /// The entry that has another password, or needs the first one. Nil for the whole archive.
        public var entry: String?
        public var wrong: Bool
    }

    public enum Preview: Equatable, Sendable {
        case none
        case extracting(EntryNode)
        case ready(EntryNode, URL)
        case failed(EntryNode)
    }

    /// A copy that is being made.
    public struct Activity: Identifiable, Equatable, Sendable {
        public let id = UUID()
        public let name: String
        /// 0 to 100. Nil while not known.
        public internal(set) var percent: Double?
    }

    public struct RowOrder: Equatable, Sendable {
        public var key: SortKey
        public var ascending: Bool

        public init(key: SortKey = .name, ascending: Bool = true) {
            self.key = key
            self.ascending = ascending
        }
    }

    public let archive: URL
    /// The folder that "Extract to" makes.
    public let folderName: String
    @Published public private(set) var state = State.reading
    @Published public private(set) var trouble: Trouble?
    @Published public private(set) var rows = Rows(tree: EntryTree(entries: []), found: nil) {
        didSet { version += 1 }
    }
    /// The folder that is shown. Nil for the top.
    @Published public private(set) var folder: EntryNode? {
        didSet { version += 1 }
    }
    /// Changes with `visible`.
    public private(set) var version = 0
    @Published public private(set) var query = ""
    @Published public private(set) var order: RowOrder
    /// Sorting or searching.
    @Published public private(set) var isUpdating = false
    @Published public private(set) var preview = Preview.none
    @Published public private(set) var activities: [Activity] = []
    /// Why a preview or a copy could not be made.
    @Published public var message: String?
    /// The user works with a copy. Set once, when the first one opens.
    @Published public var showsCopyNote = false
    public private(set) var unsafePaths: [String] = []
    public private(set) var unsafeCount = 0

    private let engine: ArchiveEngine
    private let temporary: TemporaryFolders
    private let askPassword: @MainActor (PasswordQuestion) async -> String?
    private let openFile: @MainActor (URL) -> Bool
    private let freeSpace: @Sendable (URL) -> UInt64?
    private let searchDelay: Duration

    private var history = History()
    private var password: String?
    /// Those of single entries. The last one that worked is first.
    private var otherPasswords: [String] = []
    private var zipBombRatio: UInt64?
    private var stamp: FileStamp?
    private var watch: FileWatch?
    private let turns = Turns()

    private var reading: Task<Void, Never>?
    private var updating: Task<Void, Never>?
    private var isLooking = false
    private var looksAgain = false
    /// Checks are counted, as a later one can be done first.
    private var lastCheck = 0
    private var newestAnswer = 0
    private var previewing: (activity: Activity.ID, task: Task<Void, Never>)?
    private var previewFolder: URL?
    private var openings: [Activity.ID: (node: EntryNode, task: Task<Void, Never>)] = [:]
    private var hasToldAboutCopies = false
    private var isClosed = false

    /// - Parameters:
    ///   - askPassword: nil if the user gives none. The question goes away when its task is cancelled.
    ///   - openFile: false if no app can open it.
    public convenience init(archive: URL, engine: ArchiveEngine, temporary: TemporaryFolders, order: RowOrder,
                            askPassword: @escaping @MainActor (PasswordQuestion) async -> String?,
                            openFile: @escaping @MainActor (URL) -> Bool) {
        self.init(archive: archive, engine: engine, temporary: temporary, order: order, askPassword: askPassword,
                  openFile: openFile, freeSpace: { RustyRARKit.freeSpace(at: $0) }, searchDelay: .milliseconds(200))
    }

    init(archive: URL, engine: ArchiveEngine, temporary: TemporaryFolders, order: RowOrder = RowOrder(),
         askPassword: @escaping @MainActor (PasswordQuestion) async -> String?,
         openFile: @escaping @MainActor (URL) -> Bool,
         freeSpace: @escaping @Sendable (URL) -> UInt64?, searchDelay: Duration) {
        self.archive = archive
        self.engine = engine
        self.temporary = temporary
        self.order = order
        self.askPassword = askPassword
        self.openFile = openFile
        self.freeSpace = freeSpace
        self.searchDelay = searchDelay
        folderName = (try? engine.destination(of: archive, target: .toFolder).lastPathComponent) ?? ""
    }

    // ---- Reading the archive ----

    /// Also for reading it again.
    public func load() {
        guard !isClosed else { return }
        reading?.cancel()
        stopCopies()
        state = .reading
        trouble = nil
        message = nil
        watch = nil
        reading = Task { [weak self, engine, archive] in
            var attempt = self?.password
            while true {
                let order = self?.order ?? RowOrder()
                do {
                    // Nothing here keeps the window alive: an older engine reads to the end, and then its
                    // answer is not needed any more.
                    let content = try await read(archive, engine, attempt, order)
                    guard let self, !Task.isCancelled else { return }
                    return show(content, attempt)
                } catch let error as EngineError where isAboutPassword(error) {
                    guard let ask = self?.ask, !Task.isCancelled else { return }
                    let answer = await ask(PasswordQuestion(entry: nil, wrong: error.code == "invalid_password"))
                    guard let self, !Task.isCancelled else { return }
                    guard let answer else { return state = .locked }
                    attempt = answer
                } catch {
                    let isGone = try? await onDisk { try FileStamp(archive) == nil }
                    guard let self, !Task.isCancelled else { return }
                    return state = .failed(isGone == true ? missingText(archive) : error.localizedDescription)
                }
            }
        }
    }

    private func show(_ content: Content, _ password: String?) {
        let place = folder.map(rows.tree.path)
        self.password = password
        stamp = content.stamp
        unsafePaths = content.listing.unsafePaths
        unsafeCount = content.listing.unsafeCount
        zipBombRatio = content.zipBombRatio
        rows = Rows(tree: content.tree, found: nil)
        folder = place.flatMap(content.tree.folder)
        history = History()
        state = .open
        if content.hasChanged { trouble = .changed }
        watch = FileWatch(archive) { [weak self] in self?.look() }
        // The order or the search may have changed meanwhile.
        update()
    }

    /// Ends all work and forgets the passwords.
    public func close() {
        guard !isClosed else { return }
        isClosed = true
        reading?.cancel()
        updating?.cancel()
        stopCopies()
        watch = nil
        password = nil
        otherPasswords = []
        // Freeing very many rows takes a moment.
        let old = rows
        rows = Rows(tree: EntryTree(entries: []), found: nil)
        folder = nil
        history = History()
        Task.detached { withExtendedLifetime(old) {} }
    }

    /// Looks whether the archive is still the one that was read. Safe to call often.
    public func look() {
        guard state == .open, !isClosed else { return }
        // One at a time, as a disk that does not answer would collect them.
        guard !isLooking else { return looksAgain = true }
        isLooking = true
        Task {
            await findTrouble()
            isLooking = false
            // The answer may be from just before the last change.
            if looksAgain {
                looksAgain = false
                look()
            }
        }
    }

    /// Always looks at the disk after the call. One that is under way may have looked before the change.
    @discardableResult
    private func findTrouble() async -> Trouble? {
        let known = stamp
        lastCheck += 1
        let check = lastCheck
        let now = (try? await onDisk { [archive] in try FileStamp(archive) }) ?? nil
        // Read again in the meantime, so this was about the old one. Or a later check knows better.
        guard state == .open, stamp == known, check > newestAnswer else { return trouble }
        newestAnswer = check
        let found: Trouble? = now == nil ? .missing : now == known ? nil : .changed
        if trouble != found { trouble = found }
        return found
    }

    // ---- Moving around ----

    /// The rows without those in folders that are open in place.
    public var visible: [EntryNode] { rows.found ?? rows.tree.children(of: folder) }

    public var canGoBack: Bool { state == .open && !history.back.isEmpty }
    public var canGoForward: Bool { state == .open && !history.forward.isEmpty }
    public var canGoUp: Bool { state == .open && folder != nil }

    public func enter(_ node: EntryNode) {
        guard node.isFolder, state == .open, rows.tree.contains(node) else { return }
        history.leave(folder)
        go(to: node)
    }

    public func goBack() {
        guard canGoBack else { return }
        go(to: history.goBack(from: folder))
    }

    public func goForward() {
        guard canGoForward else { return }
        go(to: history.goForward(from: folder))
    }

    /// Returns the folder that was left, to select it.
    @discardableResult
    public func goUp() -> EntryNode? {
        guard canGoUp, let left = folder else { return nil }
        history.leave(left)
        go(to: rows.tree.parent(of: left))
        return left
    }

    private func go(to node: EntryNode?) {
        folder = node
        search("")
    }

    // ---- Sorting and searching ----

    public func sort(by key: SortKey, ascending: Bool) {
        let new = RowOrder(key: key, ascending: ascending)
        guard new != order else { return }
        order = new
        update()
    }

    public func search(_ text: String) {
        guard text != query else { return }
        query = text
        if text.isEmpty {
            // At once, and the same tree is still there.
            rows = Rows(tree: rows.tree, found: nil)
        }
        update(after: text.isEmpty ? .zero : searchDelay)
    }

    /// The last call wins.
    private func update(after delay: Duration = .zero) {
        updating?.cancel()
        guard state == .open else { return }
        isUpdating = true
        let tree = rows.tree, order = order, query = query
        updating = Task { [weak self] in
            if delay > .zero { try? await Task.sleep(for: delay) }
            guard !Task.isCancelled else { return }
            let new = try? await inBackground {
                let sorted = try tree.sorted(checkingBy: order.key, ascending: order.ascending)
                return Rows(tree: sorted, found: query.isEmpty ? nil : try sorted.search(checking: query))
            }
            guard let self, let new, !Task.isCancelled else { return }
            rows = new
            isUpdating = false
        }
    }

    // ---- Jobs ----

    /// Whether anything can be extracted, copied or tested.
    public var isUsable: Bool { state == .open && trouble == nil && !isRefused }

    /// The engine refuses everything from an archive with an unsafe path, also the harmless entries. This is
    /// the only condition for that. The text about it is `unsafeText` in the app.
    private var isRefused: Bool { unsafeCount > 0 }

    /// Everything if there are no nodes.
    public func extraction(of nodes: [EntryNode], to target: ExtractTarget) -> JobWork {
        let paths = rows.tree.topmost(nodes).map(rows.tree.path)
        return .extract(ExtractRequest(archivePath: archive, target: target, password: password, selectedEntries: paths))
    }

    public var test: JobWork { .test(archive, password: Secret(wrappedValue: password)) }

    /// For an entry that is dragged somewhere.
    public func promise(of node: EntryNode) -> EntryPromise {
        EntryPromise(self, DeliverRequest(archivePath: archive, entry: rows.tree.path(of: node), destination: archive,
                                          neededBytes: rows.tree.size(of: node).known, zipBombRatio: zipBombRatio))
    }

    fileprivate func filled(_ request: DeliverRequest) -> DeliverRequest? {
        guard trouble == nil, !isRefused else { return nil }
        var request = request
        request.password = password
        return request
    }

    /// "128 items, 240 MB", and what is found or selected.
    public func status(selected: Int) -> String {
        let all = statusText(items: rows.tree.count, size: rows.tree.size)
        func part(_ count: Int, _ text: String) -> String { fill(text, count.formatted(), rows.tree.count.formatted()) }
        if selected > 0 { return part(selected, L("%@ of %@ selected")) }
        if let found = rows.found { return part(found.count, L("%@ of %@ found")) }
        return all
    }

    // ---- Copies of entries ----

    /// Extracts the entry for Quick Look, and cancels the one before. Only files have a preview.
    public func preview(_ node: EntryNode?) {
        switch preview {
        case .extracting(let old), .ready(let old, _), .failed(let old): if old == node { return }
        case .none: if node == nil { return }
        }
        endPreview()
        guard let node, !node.isFolder, node.entry?.linkKind != .symbolic, isUsable else { return }
        preview = .extracting(node)
        let activity = begin(node)
        previewing = (activity, Task { [weak self] in
            let result = await self?.copy(node, activity)
            guard let self, let result, !Task.isCancelled else {
                if case .success(let file)? = result { self?.discard(file.folder) }
                return
            }
            end(activity)
            previewing = nil
            switch result {
            case .success(let file):
                previewFolder = file.folder
                preview = .ready(node, file.url)
            case .failure(let error):
                preview = .failed(node)
                tell(error, node)
            }
        })
    }

    public func endPreview() {
        if let previewing {
            previewing.task.cancel()
            end(previewing.activity)
        }
        previewing = nil
        if let previewFolder { discard(previewFolder) }
        previewFolder = nil
        if preview != .none { preview = .none }
    }

    /// Opens a copy in the app for it.
    public func open(_ node: EntryNode) {
        guard !node.isFolder, isUsable, !openings.values.contains(where: { $0.node == node }) else { return }
        let activity = begin(node)
        openings[activity] = (node, Task { [weak self] in
            let result = await self?.copy(node, activity)
            guard let self, let result, !Task.isCancelled else {
                if case .success(let file)? = result { self?.discard(file.folder) }
                return
            }
            end(activity)
            openings[activity] = nil
            switch result {
            case .success(let file):
                guard openFile(file.url) else {
                    discard(file.folder)
                    message = fill(L("No app was found that can open \"%@\"."), displayName(node.name))
                    return
                }
                if !hasToldAboutCopies {
                    hasToldAboutCopies = true
                    showsCopyNote = true
                }
            case .failure(let error): tell(error, node)
            }
        })
    }

    /// Cancels every copy that is being made.
    public func stopCopies() {
        endPreview()
        openings.values.forEach { $0.task.cancel() }
        // At once: a disk that does not answer could take for ever.
        openings = [:]
        activities = []
    }

    private func begin(_ node: EntryNode) -> Activity.ID {
        message = nil
        let activity = Activity(name: displayName(node.name))
        activities.append(activity)
        return activity.id
    }

    private func end(_ activity: Activity.ID) { activities.removeAll { $0.id == activity } }

    private func discard(_ folder: URL) {
        Task.detached { [temporary] in try? await onDisk { temporary.remove(folder) } }
    }

    private func tell(_ error: Error, _ node: EntryNode) {
        // Said by the trouble itself, or the user gave no password.
        guard trouble == nil, !(error is CancellationError) else { return }
        message = fill(L("\"%@\" could not be extracted."), displayName(node.name)) + "\n" + error.localizedDescription
    }

    private struct Copy: Sendable {
        let folder: URL
        let url: URL
    }

    private func copy(_ node: EntryNode, _ activity: Activity.ID) async -> Result<Copy, Error> {
        do {
            guard await findTrouble() == nil else { throw CancellationError() }
            try Task.checkCancellation()
            let folder = try await onDisk { [temporary] in try temporary.make() }
            do {
                let free = try await onDisk { [freeSpace] in freeSpace(folder) }
                if let size = node.size, let free, size > free {
                    throw EngineError(code: "io", message: fill(L("It needs %@, and %@ is free."), sizeText(size), sizeText(free)))
                }
                let entry = rows.tree.path(of: node)
                let url = try await withPassword(for: node) { [engine, archive] password in
                    try await engine.extractEntry(archive, entry: entry, password: password, to: folder, job: EngineJob()) { event in
                        DispatchQueue.main.async { MainActor.assumeIsolated { [weak self] in self?.show(event, activity) } }
                    }.path
                }
                return .success(Copy(folder: folder, url: url))
            } catch {
                discard(folder)
                throw error
            }
        } catch {
            // The archive may be the reason.
            if !Task.isCancelled { await findTrouble() }
            return .failure(error)
        }
    }

    private func show(_ event: ProgressEvent, _ activity: Activity.ID) {
        guard let index = activities.firstIndex(where: { $0.id == activity }) else { return }
        let percent = event.phase == nil && event.percent > 0 ? min(event.percent, 100) : nil
        if activities[index].percent != percent { activities[index].percent = percent }
    }

    // ---- Passwords ----

    /// One question at a time.
    private func ask(_ question: PasswordQuestion) async -> String? {
        await turns.take()
        defer { turns.give() }
        guard !Task.isCancelled, !isClosed else { return nil }
        return await askPassword(question)
    }

    /// Tries the known passwords and then asks. The first one is kept, also if this entry has another.
    private func withPassword<Value>(for node: EntryNode, _ work: (String?) async throws -> Value) async throws -> Value {
        var untried = [password] + otherPasswords.map(Optional.some)
        var tried: Set<String> = []
        var isAnswer = false
        while true {
            let attempt = untried.isEmpty ? nil : untried.removeFirst()
            do {
                let value = try await work(attempt)
                try Task.checkCancellation()
                if let attempt { remember(attempt) }
                return value
            } catch let error as EngineError where isAboutPassword(error) {
                if let attempt { tried.insert(attempt) }
                guard untried.isEmpty else { continue }
                // One that was entered for another entry meanwhile.
                let newer = ([password].compactMap { $0 } + otherPasswords).first { !tried.contains($0) }
                if let newer {
                    untried = [newer]
                    continue
                }
                let question = PasswordQuestion(entry: node.name, wrong: isAnswer)
                guard let answer = await ask(question) else { throw CancellationError() }
                isAnswer = true
                untried = [answer]
            }
        }
    }

    private func remember(_ working: String) {
        guard !isClosed, working != password else { return }
        guard password != nil else { return password = working }
        otherPasswords.removeAll { $0 == working }
        otherPasswords.insert(working, at: 0)
        // Each one that is tried costs time.
        if otherPasswords.count > 5 { otherPasswords.removeLast() }
    }
}

/// Can live longer than its window, as the system keeps the last drag. So it does not have the password.
@MainActor public final class EntryPromise {
    private weak var browser: ArchiveBrowser?
    private var request: DeliverRequest

    fileprivate init(_ browser: ArchiveBrowser, _ request: DeliverRequest) {
        self.browser = browser
        self.request = request
    }

    /// Puts the entry at `place`, and returns when that is done or has failed.
    public func keep(at place: URL, in queue: JobQueue) async -> Error? {
        request.destination = place
        var work = request
        if let browser {
            guard let filled = browser.filled(request) else {
                return promiseError(for: .failed(L("The archive has changed or is not there any more.")))
            }
            work = filled
        }
        return promiseError(for: await queue.end(of: queue.add(.deliver(work))))
    }
}

private func isAboutPassword(_ error: EngineError) -> Bool { ["password_required", "invalid_password"].contains(error.code) }

private struct Content: Sendable {
    let listing: ArchiveListing
    let tree: EntryTree
    let zipBombRatio: UInt64?
    let stamp: FileStamp?
    /// While it was read.
    let hasChanged: Bool
}

private func read(_ archive: URL, _ engine: ArchiveEngine, _ password: String?,
                  _ order: ArchiveBrowser.RowOrder) async throws -> Content {
    let before = try await onDisk { try FileStamp(archive) }
    let listing = try await engine.list(archive, password: password)
    let after = try await onDisk { try FileStamp(archive) }
    let (tree, ratio) = try await inBackground {
        (try EntryTree(checking: listing.entries).sorted(checkingBy: order.key, ascending: order.ascending), listing.knownZipBombRatio)
    }
    return Content(listing: listing, tree: tree, zipBombRatio: ratio, stamp: before, hasChanged: before != after)
}

/// Computes on another thread, and is cancelled with the task that waits for it.
func inBackground<Value: Sendable>(_ work: @escaping @Sendable () throws -> Value) async throws -> Value {
    let task = Task.detached(priority: .userInitiated) { try work() }
    return try await withTaskCancellationHandler { try await task.value } onCancel: { task.cancel() }
}

/// Tells one state of a file from another.
struct FileStamp: Equatable, Sendable {
    private let numbers: [Int64]

    /// Nil if there is no such file.
    init?(_ file: URL) throws {
        var info = stat()
        guard stat(file.exactPath, &info) == 0 else {
            if errno == ENOENT || errno == ENOTDIR { return nil }
            throw EngineError(code: "io", message: String(cString: strerror(errno)))
        }
        numbers = [Int64(info.st_dev), Int64(bitPattern: info.st_ino), info.st_size, Int64(info.st_mtimespec.tv_sec), Int64(info.st_mtimespec.tv_nsec)]
    }
}

/// Tells when something happens to a file. It does not keep its disk from being ejected.
final class FileWatch: @unchecked Sendable {
    private let lock = NSLock()
    private var source: DispatchSourceFileSystemObject?

    init(_ file: URL, _ onEvent: @escaping @MainActor () -> Void) {
        // Opening can wait for the disk.
        diskThreads.async { [weak self] in
            let descriptor = open(file.exactPath, O_EVTONLY)
            guard descriptor >= 0 else { return }
            let source = DispatchSource.makeFileSystemObjectSource(
                fileDescriptor: descriptor, eventMask: [.delete, .rename, .write, .extend, .revoke], queue: .main)
            source.setEventHandler { MainActor.assumeIsolated { onEvent() } }
            source.setCancelHandler { Darwin.close(descriptor) }
            source.resume()
            guard let self else { return source.cancel() }
            self.lock.withLock { self.source = source }
            // Something may have happened before this.
            DispatchQueue.main.async { MainActor.assumeIsolated { onEvent() } }
        }
    }

    deinit { source?.cancel() }
}

/// The folders for Back and Forward. Nil is the top.
struct History: Equatable {
    private(set) var back: [EntryNode?] = []
    private(set) var forward: [EntryNode?] = []

    mutating func leave(_ folder: EntryNode?) {
        back.append(folder)
        forward = []
    }

    /// Only if `back` is not empty.
    mutating func goBack(from folder: EntryNode?) -> EntryNode? {
        forward.append(folder)
        return back.removeLast()
    }

    mutating func goForward(from folder: EntryNode?) -> EntryNode? {
        back.append(folder)
        return forward.removeLast()
    }
}
