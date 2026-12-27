import Cocoa
import FinderShared
import FinderSync

/// Shows the RustyRAR menu in Finder and sends what was chosen to the app. Finder keeps this
/// process alive, and starts another for each Open and Save dialog, so it only works when a menu opens.
///
/// Finder shows copies of the menu items. It does not keep their target or `representedObject`, and
/// there is contradictory information about `tag` and even `title`. The action is what every Finder
/// extension relies on, so each command has an action of its own. The files are asked for again in
/// the action, where `selectedItemURLs()` is documented to be valid.
final class FinderSync: FIFinderSync {
    private static let appIdentifier = "dev.rustyrar.native"

    private lazy var icon: NSImage? = {
        guard let url = Bundle.main.url(forResource: "MenuIcon", withExtension: "png"),
              let image = NSImage(contentsOf: url)
        else { return nil }
        image.size = NSSize(width: 16, height: 16)
        // In the colour of the text, also in a dark menu and in the selected line.
        image.isTemplate = true
        return image
    }()

    override init() {
        super.init()
        let center = NSWorkspace.shared.notificationCenter
        for (name, event) in [(NSWorkspace.didMountNotification, "mount"), (NSWorkspace.didUnmountNotification, "unmount"),
                              (NSWorkspace.didRenameVolumeNotification, "rename")] {
            center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in self?.watchVolumes(after: event) }
        }
        watchVolumes(after: "start")
    }

    // ---- Where the menu appears ----

    private var watched: Set<URL> = []

    /// Finder may not count other volumes as being inside of `/`, so each is named.
    private func watchVolumes(after event: String) {
        let volumes = mountedVolumes()
        // If the system does not tell, what was known stays.
        if volumes == nil, !watched.isEmpty { return }
        let folders = watchedFolders(for: volumes ?? [])
        guard folders != watched else { return }
        watched = folders
        FIFinderSyncController.default().directoryURLs = folders
        NSLog("RustyRAR: %ld folders are watched after: %@", folders.count, event)
    }

    // ---- The menu ----

    override func menu(for menuKind: FIMenuKind) -> NSMenu? {
        guard menuKind == .contextualMenuForItems,
              let files = FIFinderSyncController.default().selectedItemURLs(), !files.isEmpty
        else { return nil }

        // Read each time, so that a change in Settings counts at once. Without this, the process could go on with
        // what it has read before.
        CFPreferencesAppSynchronize(Self.appIdentifier as CFString)
        let settings = appDefaults.map(FinderMenuSettings.init(defaults:)) ?? FinderMenuSettings()
        let nodes = menuModel(for: files, isDirectory: { isDirectory($0, among: files.count) }, settings: settings)
        guard !nodes.isEmpty else { return nil }
        let menu = makeMenu(nodes)
        if settings.showIcons {
            menu.items.filter { !$0.isSeparatorItem }.forEach { $0.image = icon }
        }
        return menu
    }

    private var appDefaults: UserDefaults? { UserDefaults(suiteName: Self.appIdentifier) }

    /// Finder's URLs of folders end with a slash. The disk is only asked about a single item, whose
    /// name the menu shows, because a slow disk would hold up the menu.
    private func isDirectory(_ file: URL, among count: Int) -> Bool {
        if file.hasDirectoryPath { return true }
        var info = stat()
        return count == 1 && lstat(file.exactPath, &info) == 0 && info.st_mode & S_IFMT == S_IFDIR
    }

    private func makeMenu(_ nodes: [MenuNode], title: String = "") -> NSMenu {
        let menu = NSMenu(title: title)
        for node in nodes {
            switch node {
            case .separator:
                menu.addItem(.separator())
            case .item(let title, let command, let checksum):
                let item = NSMenuItem(title: title, action: action(command, checksum), keyEquivalent: "")
                item.target = self
                menu.addItem(item)
            case .submenu(let title, let children):
                let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
                item.submenu = makeMenu(children, title: title)
                menu.addItem(item)
            }
        }
        return menu
    }

    // ---- The actions ----

    // The names start with `rustyRAR`, so that they can't be mixed up with those of other extensions.

    private func action(_ command: FinderCommand, _ checksum: ChecksumKind?) -> Selector {
        switch command {
        case .open: return #selector(rustyRAROpen(_:))
        case .extractFiles: return #selector(rustyRARExtractFiles(_:))
        case .extractHere: return #selector(rustyRARExtractHere(_:))
        case .extractToFolder: return #selector(rustyRARExtractToFolder(_:))
        case .test: return #selector(rustyRARTest(_:))
        case .add: return #selector(rustyRARAdd(_:))
        case .email: return #selector(rustyRAREmail(_:))
        case .add7z: return #selector(rustyRARAdd7z(_:))
        case .email7z: return #selector(rustyRAREmail7z(_:))
        case .addZip: return #selector(rustyRARAddZip(_:))
        case .emailZip: return #selector(rustyRAREmailZip(_:))
        case .checksum:
            switch checksum {
            case .crc32: return #selector(rustyRARCRC32(_:))
            case .md5: return #selector(rustyRARMD5(_:))
            case .sha1: return #selector(rustyRARSHA1(_:))
            case .sha256: return #selector(rustyRARSHA256(_:))
            case .sha512: return #selector(rustyRARSHA512(_:))
            case nil: return #selector(rustyRARAllChecksums(_:))
            }
        }
    }

    @objc func rustyRAROpen(_ sender: Any?) { send(.open) }
    @objc func rustyRARExtractFiles(_ sender: Any?) { send(.extractFiles) }
    @objc func rustyRARExtractHere(_ sender: Any?) { send(.extractHere) }
    @objc func rustyRARExtractToFolder(_ sender: Any?) { send(.extractToFolder) }
    @objc func rustyRARTest(_ sender: Any?) { send(.test) }
    @objc func rustyRARAdd(_ sender: Any?) { send(.add) }
    @objc func rustyRAREmail(_ sender: Any?) { send(.email) }
    @objc func rustyRARAdd7z(_ sender: Any?) { send(.add7z) }
    @objc func rustyRAREmail7z(_ sender: Any?) { send(.email7z) }
    @objc func rustyRARAddZip(_ sender: Any?) { send(.addZip) }
    @objc func rustyRAREmailZip(_ sender: Any?) { send(.emailZip) }
    @objc func rustyRARCRC32(_ sender: Any?) { send(.checksum, .crc32) }
    @objc func rustyRARMD5(_ sender: Any?) { send(.checksum, .md5) }
    @objc func rustyRARSHA1(_ sender: Any?) { send(.checksum, .sha1) }
    @objc func rustyRARSHA256(_ sender: Any?) { send(.checksum, .sha256) }
    @objc func rustyRARSHA512(_ sender: Any?) { send(.checksum, .sha512) }
    @objc func rustyRARAllChecksums(_ sender: Any?) { send(.checksum) }

    private func send(_ command: FinderCommand, _ checksum: ChecksumKind? = nil) {
        guard let files = FIFinderSyncController.default().selectedItemURLs(), !files.isEmpty else {
            NSLog("RustyRAR: Finder gave no selection")
            return
        }
        var request = FinderRequest(command: command, checksum: checksum, paths: files.map(\.exactPath), token: readToken())
        guard request.token == nil else { return open(request.urls()[...], with: Self.app) }
        // The first use: the app makes the token when it starts. If that takes too long, the request
        // goes without it, and the app asks the user.
        open([FinderRequest.prepareURL], with: Self.app) {
            Task { @MainActor in
                request.token = await firstToken { self.readToken() }
                self.open(request.urls()[...], with: Self.app)
            }
        }
    }

    private func readToken() -> String? {
        // Otherwise this process could go on with what it has read before.
        CFPreferencesAppSynchronize(Self.appIdentifier as CFString)
        return appDefaults?.string(forKey: "finderToken")
    }

    /// The app that this extension is in. Another copy of RustyRAR could own `rustyrar://`.
    private static let app: URL? = {
        // RustyRAR.app/Contents/PlugIns/RustyRARFinderSync.appex
        let app = Bundle.main.bundleURL.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        return app.pathExtension == "app" ? app : nil
    }()

    /// Opens one after the other: the app must be running before the next part of a large request.
    /// `then` follows when the last has been accepted, or when macOS refused.
    private func open(_ urls: ArraySlice<URL>, with app: URL?, isRetry: Bool = false, then: @escaping () -> Void = {}) {
        guard let url = urls.first else { return then() }
        let configuration = NSWorkspace.OpenConfiguration()
        // The app shows its window without taking the keyboard away from Finder.
        configuration.activates = false
        configuration.addsToRecentItems = false
        let done = { (_: NSRunningApplication?, error: Error?) in
            DispatchQueue.main.async {
                if let error = error as NSError? {
                    // Without the message, which can have the URL in it.
                    NSLog("RustyRAR: the request could not be sent: %@ %ld", error.domain, error.code)
                    if app != nil, !isRetry {
                        // The app may have been about to quit.
                        DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
                            self.open(urls, with: app, isRetry: true, then: then)
                        }
                    } else if app != nil {
                        // Perhaps macOS finds an app in its own way. It may be another one, so without
                        // the token, and ours then asks the user.
                        self.open(urls.map(FinderRequest.withoutToken)[...], with: nil, then: then)
                    } else {
                        then()
                    }
                } else {
                    self.open(urls.dropFirst(), with: app, then: then)
                }
            }
        }
        if let app {
            NSWorkspace.shared.open([url], withApplicationAt: app, configuration: configuration, completionHandler: done)
        } else {
            NSWorkspace.shared.open(url, configuration: configuration, completionHandler: done)
        }
    }
}
