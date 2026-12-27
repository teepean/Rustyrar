import FinderShared
import Foundation

// The commands whose windows do not exist yet. This is the only place that knows about them: when
// a window is there, its command becomes available here, and the function below opens it.

extension FinderCommand {
    /// The others tell the user so, and nothing is read for them.
    var isAvailable: Bool {
        switch self {
        case .open, .extractHere, .extractToFolder, .test, .add7z, .addZip: return true
        case .extractFiles, .add, .email, .email7z, .emailZip, .checksum: return false
        }
    }
}

extension AppDelegate {
    /// For Open Archive and Extract Files….
    func openWindow(for command: FinderCommand, _ files: [URL]) {
        if command == .open { openArchives(files) } else { tellNotReady() }
    }

    /// For Add to Archive… and Compress and Email…, for Add in an archive window, where there are no files yet,
    /// and for files that were dropped.
    func showCompress(_ files: [URL], thenEmail: Bool) { tellNotReady() }
}
