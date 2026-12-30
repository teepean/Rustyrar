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
        /// Not extracted, because an extraction would ask first. The file has the reason for the user.
        case explained(EntryNode, URL)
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
    /// While `reading`: it has not begun, because an extraction may just be replacing the archive.
    @Published public private(set) var isPostponed = false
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
    /// Parts of a disc image that the engine can't use.
    public private(set) var unreadParts: [UnreadPart] = []

    private let engine: ArchiveEngine
    private let temporary: TemporaryFolders
    private let askPassword: @MainActor (PasswordQuestion) async -> String?
    private let confirmLarge: @MainActor (ExtractWarning) async -> Bool
    private let confirmOpen: @MainActor (EntryNode) async -> OpenAnswer
    private let openFile: @MainActor (URL) -> Bool
    private let showFile: @MainActor (URL) -> Void
    private let freeSpace: @Sendable (URL) -> UInt64?
    private let searchDelay: Duration

    private var history = History()
    /// For the jobs of this window.
    public let passwords = KnownPasswords()
    /// So many items can be dragged at once.
    public private(set) var dragLimit = ArchiveBrowser.mostDragged
    private var zipBombRatio: UInt64?
    private var stamp: FileStamp?
    private var watch: FileWatch?
    private let turns = Turns()

    private var reading: Task<Void, Never>?
    private var arrival: Arrival?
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
    public private(set) var isClosed = false

    /// - Parameters:
    ///   - askPassword: nil if the user gives none. The question goes away when its task is cancelled.
    ///   - confirmLarge: asks before a copy is opened that a job would ask about too. False means no.
    ///   - confirmOpen: asks before a copy is opened that could run something.
    ///   - openFile: false if no app can open it.
    ///   - showFile: shows the copy in Finder instead.
    public convenience init(archive: URL, engine: ArchiveEngine, temporary: TemporaryFolders, order: RowOrder,
                            askPassword: @escaping @MainActor (PasswordQuestion) async -> String?,
                            confirmLarge: @escaping @MainActor (ExtractWarning) async -> Bool,
                            confirmOpen: @escaping @MainActor (EntryNode) async -> OpenAnswer,
                            openFile: @escaping @MainActor (URL) -> Bool, showFile: @escaping @MainActor (URL) -> Void) {
        self.init(archive: archive, engine: engine, temporary: temporary, order: order, askPassword: askPassword,
                  confirmLarge: confirmLarge, confirmOpen: confirmOpen, openFile: openFile, showFile: showFile,
                  freeSpace: { RustyRARKit.freeSpace(at: $0) }, searchDelay: .milliseconds(200))
    }

    init(archive: URL, engine: ArchiveEngine, temporary: TemporaryFolders, order: RowOrder = RowOrder(),
         askPassword: @escaping @MainActor (PasswordQuestion) async -> String?,
         confirmLarge: @escaping @MainActor (ExtractWarning) async -> Bool,
         confirmOpen: @escaping @MainActor (EntryNode) async -> OpenAnswer,
         openFile: @escaping @MainActor (URL) -> Bool, showFile: @escaping @MainActor (URL) -> Void,
         freeSpace: @escaping @Sendable (URL) -> UInt64?, searchDelay: Duration) {
        self.archive = archive
        self.engine = engine
        self.temporary = temporary
        self.order = order
        self.askPassword = askPassword
        self.confirmLarge = confirmLarge
        self.confirmOpen = confirmOpen
        self.openFile = openFile
        self.showFile = showFile
        self.freeSpace = freeSpace
        self.searchDelay = searchDelay
        folderName = (try? engine.destination(of: archive, target: .toFolder).lastPathComponent) ?? ""
    }

    // ---- Reading the archive ----

    /// Also for reading it again.
    /// - Parameter arrival: from `NeededArchives.hold`. The archive is read when nothing is replacing it any more.
    public func load(after arrival: Arrival? = nil) {
        guard !isClosed else { return }
        if let arrival, arrival.mayHaveToWait { self.arrival = arrival }
        reading?.cancel()
        stopCopies()
        state = .reading
        trouble = nil
        message = nil
        watch = nil
        reading = Task { [weak self, engine, archive, arrival = self.arrival] in
            if let arrival {
                // Both end when the window closes.
                if (try? await arrival.isBlocked()) == true, !Task.isCancelled { self?.isPostponed = true }
                try? await arrival.untilFree()
                guard let self, !Task.isCancelled else { return }
                self.arrival = nil
                isPostponed = false
            }
            var attempt = self?.passwords.all.first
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
        if let password { passwords.rememberFirst(password) }
        stamp = content.stamp
        unsafePaths = content.listing.unsafePaths
        unsafeCount = content.listing.unsafeCount
        unreadParts = content.listing.unreadParts
        zipBombRatio = content.listing.zipBombRatio
        dragLimit = Self.dragLimit(content.listing.format, max(content.tree.size.known, content.listing.archiveSize))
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
        passwords.close()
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

    /// Why the row can't be opened, looked at or dragged. Nil if it can.
    public func refusal(of node: EntryNode) -> String? { rows.tree.sameName(node)?.reason(displayName(node.name)) }

    /// Everything if there are no nodes. Nil, with a message, if the engine would extract something else than what
    /// was selected.
    public func extraction(of nodes: [EntryNode], to target: ExtractTarget) async -> JobWork? {
        // There can be very many.
        let tree = rows.tree
        let found = try? await inBackground {
            let nodes = tree.topmost(nodes)
            return (paths: nodes.map(tree.path), misleading: tree.misleading(nodes))
        }
        guard let found, isUsable else { return nil }
        if let node = found.misleading {
            message = tree.sameName(node)?.reason(displayName(node.name))
            return nil
        }
        return .extract(ExtractRequest(archivePath: archive, target: target, selectedEntries: found.paths))
    }

    public var test: JobWork { .test(archive) }

    static let mostDragged = 500

    /// Each dragged item is a job of its own. In these formats, each one unpacks all that comes before it, so
    /// together they must not unpack more than about 10 GB.
    static func dragLimit(_ format: ArchiveFormat, _ size: UInt64) -> Int {
        switch format {
        case .sevenZ, .rar, .tarGz, .tarZst, .tarBz2, .tarXz, .cab: return Int(min(max(10_000_000_000 / max(size, 1), 10), UInt64(mostDragged)))
        case .zip, .tar, .gz, .zst, .bz2, .xz, .iso, .lha: return mostDragged
        }
    }

    /// For an entry that is dragged somewhere, alone or together with others.
    public func promise(of node: EntryNode, in drag: Drag = Drag()) -> EntryPromise {
        drag.size.add(rows.tree.size(of: node))
        return EntryPromise(self, refusal(of: node),
                     DeliverRequest(archivePath: archive, entry: rows.tree.path(of: node), destination: archive, kind: node.kind,
                                    size: rows.tree.size(of: node), zipBombRatio: zipBombRatio, drag: drag))
    }

    /// The archive has data of macOS that no row shows.
    public var hidesMacFiles: Bool { rows.tree.hidesSomething }

    fileprivate var canDeliver: Bool { trouble == nil && !isRefused }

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
        case .extracting(let old), .ready(let old, _), .failed(let old), .explained(let old, _): if old == node { return }
        case .none: if node == nil { return }
        }
        endPreview()
        guard let node, !node.isFolder, node.entry?.linkKind != .symbolic, isUsable else { return }
        if let refusal = refusal(of: node) {
            message = refusal
            preview = .failed(node)
            return
        }
        preview = .extracting(node)
        let activity = begin(node)
        previewing = (activity, Task { [weak self] in
            let result = await self?.copy(node, .preview, activity)
            guard let self, let result, !Task.isCancelled else {
                if case .success(let file)? = result { self?.discard(file.folder) }
                if case .failure(let reason as NotShown)? = result { self?.discard(reason.note.folder) }
                return
            }
            end(activity)
            previewing = nil
            switch result {
            case .success(let file):
                previewFolder = file.folder
                preview = .ready(node, file.url)
            case .failure(let reason as NotShown):
                previewFolder = reason.note.folder
                preview = .explained(node, reason.note.url)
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
        if let refusal = refusal(of: node) { return message = refusal }
        let activity = begin(node)
        openings[activity] = (node, Task { [weak self] in
            let result = await self?.copy(node, .opened, activity)
            guard let self, let result, !Task.isCancelled else {
                if case .success(let file)? = result { self?.discard(file.folder) }
                return
            }
            end(activity)
            switch result {
            case .success(let file):
                // Until then, the same file is not opened a second time.
                let answer = await permission(for: file, node)
                guard !Task.isCancelled else { return discard(file.folder) }
                openings[activity] = nil
                switch answer {
                case .cancel: return discard(file.folder)
                case .showInFinder: showFile(file.url)
                case .open:
                    guard openFile(file.url) else {
                        discard(file.folder)
                        message = fill(L("No app was found that can open \"%@\"."), displayName(node.name))
                        return
                    }
                }
                if !hasToldAboutCopies {
                    hasToldAboutCopies = true
                    showsCopyNote = true
                }
            case .failure(let error):
                openings[activity] = nil
                tell(error, node)
            }
        })
    }

    /// Asks the user if opening the copy could run something. All ways to open a file come through here.
    private func permission(for file: Copy, _ node: EntryNode) async -> OpenAnswer {
        // If that can't be found out, the user decides too.
        guard (try? await onDisk { try couldRun(file.url) }) ?? true else { return .open }
        await turns.take()
        defer { turns.give() }
        guard !Task.isCancelled, !isClosed else { return .cancel }
        return await confirmOpen(node)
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
        let text = error is NotUsed ? L("\"%@\" was not opened.") : L("\"%@\" could not be extracted.")
        message = fill(text, displayName(node.name)) + "\n" + error.localizedDescription
    }

    /// The copy was made, but is not what it should be.
    private struct NotUsed: LocalizedError {
        let errorDescription: String?
    }

    private struct Copy: Sendable {
        let folder: URL
        let url: URL
    }

    /// Quick Look gets a note instead of the entry.
    private struct NotShown: Error { let note: Copy }

    /// Nothing is asked for Quick Look, as moving through the rows would cause question after question.
    private func explain(_ reason: String) async throws -> NotShown {
        let folder = try await onDisk { [temporary] in try temporary.make(for: .preview) }
        let note = folder.appending(exactName: "note.txt")
        // With the mark at the start, no reader takes it for another encoding.
        let text = "\u{FEFF}" + quickLookText(reason)
        do {
            try await onDisk {
                guard FileManager.default.createFile(atPath: note.exactPath, contents: Data(text.utf8)) else {
                    throw EngineError(code: "io", message: "")
                }
            }
        } catch {
            discard(folder)
            throw error
        }
        return NotShown(note: Copy(folder: folder, url: note))
    }

    /// The same rule as for jobs. Before anything is extracted.
    private func confirm(_ node: EntryNode, _ purpose: TemporaryFolders.Purpose) async throws {
        let need = SpaceNeed(TotalSize(known: node.size ?? 0, isComplete: node.size != nil), zipBombRatio: zipBombRatio)
        let free = try await onDisk { [freeSpace, temporary] in freeSpace(temporary.own(purpose)) }
        try Task.checkCancellation()
        guard let warning = need.warning(free: free) else { return }
        if purpose == .preview { throw try await explain(warning.quickLookReason) }
        await turns.take()
        defer { turns.give() }
        try Task.checkCancellation()
        guard !isClosed, await confirmLarge(warning) else { throw CancellationError() }
        try Task.checkCancellation()
    }

    private func copy(_ node: EntryNode, _ purpose: TemporaryFolders.Purpose, _ activity: Activity.ID) async -> Result<Copy, Error> {
        do {
            guard await findTrouble() == nil else { throw CancellationError() }
            try Task.checkCancellation()
            try await confirm(node, purpose)
            let folder = try await onDisk { [temporary] in try temporary.make(for: purpose) }
            do {
                // Nobody could be warned about a size that is not known.
                let guardian = node.size == nil ? try await onDisk { [freeSpace] in SpaceGuard(folder, freeSpace) } : nil
                let entry = rows.tree.path(of: node)
                let copy = try await withPassword(for: node) { [engine, archive] password in
                    let job = EngineJob()
                    do {
                        return try await engine.extractEntry(archive, entry: entry, password: password, to: folder, job: job) { event in
                            if guardian?.isLow() == true { job.cancel() }
                            DispatchQueue.main.async { MainActor.assumeIsolated { [weak self] in self?.show(event, activity) } }
                        }
                    } catch where guardian?.hasStopped == true && !Task.isCancelled {
                        throw EngineError(code: "io", message: L("The disk is almost full."))
                    }
                }
                // What the engine did not read of the whole archive says nothing against this file. But all else does, such
                // as the mark of a download, without which macOS would not ask before it runs a program.
                if let skipped = copy.skipped.first(where: { !$0.isAbout(archive) || entry == $0.path }) { throw NotUsed(errorDescription: displayName(skipped.reason)) }
                guard try await onDisk({ [kind = node.kind] in try isKind(kind, copy.path) }) else { throw NotUsed(errorDescription: anotherKindText) }
                if purpose == .preview, try await onDisk({ try couldRun(copy.path) }) {
                    guard let text = try await onDisk({ try harmlessText(copy.path, in: folder) }) else {
                        throw try await explain(L("This file is not shown here, because it could run something when it is opened."))
                    }
                    return .success(Copy(folder: folder, url: text))
                }
                return .success(Copy(folder: folder, url: copy.path))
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
        var untried = passwords.all.isEmpty ? [nil] : passwords.all.map(Optional.some)
        var tried: Set<String> = []
        var isAnswer = false
        while true {
            let attempt = untried.isEmpty ? nil : untried.removeFirst()
            do {
                let value = try await work(attempt)
                try Task.checkCancellation()
                if let attempt { passwords.remember(attempt) }
                return value
            } catch let error as EngineError where isAboutPassword(error) {
                if let attempt { tried.insert(attempt) }
                guard untried.isEmpty else { continue }
                // One that was entered for another entry meanwhile.
                let newer = passwords.all.first { !tried.contains($0) }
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
}

/// Can live longer than its window, as the system keeps the last drag. So it does not have the passwords.
@MainActor public final class EntryPromise {
    private weak var browser: ArchiveBrowser?
    private let refusal: String?
    private var request: DeliverRequest

    fileprivate init(_ browser: ArchiveBrowser, _ refusal: String?, _ request: DeliverRequest) {
        self.browser = browser
        self.refusal = refusal
        self.request = request
    }

    /// Puts the entry at `place`, and returns when that is done or has failed.
    public func keep(at place: URL, in queue: JobQueue) async -> Error? {
        if let refusal { return promiseError(refusal) }
        if let browser, !browser.canDeliver { return promiseError(L("The archive has changed or is not there any more.")) }
        request.destination = place
        let job = queue.add(.deliver(request), known: browser?.passwords)
        if let error = promiseError(for: await queue.end(of: job)) { return error }
        // "Keep Both". The other app expects the item at `place`, where the older file still is. With an error it does
        // not use that one: `NSFilePromiseReceiver` says that the URL is to be ignored then.
        guard let real = queue.jobs.last(where: { $0.id == job })?.result?.summary?.outputPath, real != place else { return nil }
        return promiseError(fill(L("\"%@\" was there already, so the item from the archive is beside it as \"%@\"."),
                                 displayName(place.lastPathComponent), displayName(real.lastPathComponent)))
    }
}

func isAboutPassword(_ error: EngineError) -> Bool { ["password_required", "invalid_password"].contains(error.code) }

private struct Content: Sendable {
    let listing: ArchiveListing
    let tree: EntryTree
    let stamp: FileStamp?
    /// While it was read.
    let hasChanged: Bool
}

private func read(_ archive: URL, _ engine: ArchiveEngine, _ password: String?,
                  _ order: ArchiveBrowser.RowOrder) async throws -> Content {
    let before = try await onDisk { try FileStamp(archive) }
    let listing = try await engine.list(archive, password: password)
    let after = try await onDisk { try FileStamp(archive) }
    let tree = try await inBackground {
        try EntryTree(checking: listing.entries).sorted(checkingBy: order.key, ascending: order.ascending)
    }
    return Content(listing: listing, tree: tree, stamp: before, hasChanged: before != after)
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
