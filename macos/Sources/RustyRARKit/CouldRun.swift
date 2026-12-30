import FinderShared
import Foundation
import UniformTypeIdentifiers

// Only the mark of a download makes macOS ask before it runs something. Archives from a USB stick, a network share or
// `curl` have none, so the app asks itself before it opens a copy from an archive.

/// What the user wants to do with a file that could run something.
public enum OpenAnswer: Sendable {
    case cancel, showInFinder, open
}

/// Whether opening the file could run something: a program, a script, or something that makes another app run one.
func couldRun(_ file: URL) throws -> Bool {
    let suffix = file.pathExtension.lowercased()
    var info = stat()
    // A link that leads nowhere can't be opened.
    guard stat(file.exactPath, &info) == 0, let path = realpath(file.exactPath, nil) else {
        return couldRun(nil, suffix: suffix, isExecutable: false)
    }
    defer { free(path) }
    // macOS opens what a link leads to, but its own name must not mislead either.
    let real = URL(exactPath: String(cString: path))
    let type = try real.resourceValues(forKeys: [.contentTypeKey]).contentType
    let isExecutable = info.st_mode & S_IFMT == S_IFREG && info.st_mode & 0o111 != 0
    return couldRun(type, suffix: real.pathExtension.lowercased(), isExecutable: isExecutable) || couldRun(nil, suffix: suffix, isExecutable: false)
}

/// - Parameters:
///   - type: what macOS takes the file for. Nil if that is not known.
///   - suffix: of the name, in lower case.
func couldRun(_ type: UTType?, suffix: String, isExecutable: Bool) -> Bool {
    if riskySuffixes.contains(suffix) { return true }
    let named = suffix.isEmpty ? nil : UTType(filenameExtension: suffix)
    if [type, named].contains(where: { $0.map(isRisky) ?? false }) { return true }
    guard isExecutable else { return false }
    // Archives from Windows or a FAT disk can mark every file as executable. A picture or a document that macOS knows
    // opens in its app all the same. Anything else can be a program, which runs in Terminal.
    guard let type, !type.isDynamic else { return true }
    return [.item, .content, .data].contains(type)
}

private func isRisky(_ type: UTType) -> Bool { riskyTypes.contains { type.conforms(to: $0) } }

private let riskyTypes: [UTType] = [
    .executable, .script, .application, .applicationExtension, .diskImage, .internetLocation, .bundle,
] + [
    // Those that say nothing about it to macOS.
    "com.apple.installer-package-archive", "com.apple.terminal.settings", "com.apple.terminal.session", "com.apple.mobileconfig", "com.apple.configprofile",
    "com.apple.provisionprofile", "com.apple.automator-workflow", "com.apple.shortcut", "com.apple.shortcuts.workflow-file", "com.apple.safari.extension",
    "org.chromium.extension", "com.sun.java-archive", "com.sun.java-web-start", "com.microsoft.internet-shortcut", "com.microsoft.msi-installer", "com.microsoft.bat",
].compactMap { UTType($0) }

/// Also where macOS does not know the type, as that depends on its version and on the other apps.
private let riskySuffixes: Set<String> = [
    // Scripts.
    "command", "tool", "sh", "bash", "zsh", "csh", "tcsh", "ksh", "fish", "scpt", "scptd", "applescript", "py", "pyw", "pyc", "pyz", "rb", "pl", "php", "tcl", "js", "jxa",
    // For Terminal, Automator, Shortcuts and other programs that run what is in them.
    "terminal", "term", "workflow", "wflow", "action", "shortcut", "alfredworkflow", "kmmacros",
    // Programs, installers, and additions to programs.
    "app", "jar", "jnlp", "class", "pkg", "mpkg", "dist", "distz", "osax", "prefpane", "saver", "qlgenerator", "plugin", "bundle", "kext", "appex", "safariextz", "crx", "xpi", "vsix",
    // Settings that change what the Mac does.
    "mobileconfig", "configprofile", "mobileprovision", "provisionprofile",
    // Links, which can also lead to a program.
    "webloc", "inetloc", "fileloc", "afploc", "atloc", "ftploc", "nslloc", "vncloc", "url", "desktop",
    // Connections to other computers, which can start a program there or share the disks of this one.
    "ica", "rdp",
    "dmg", "iso", "img", "cdr", "smi", "toast", "sparseimage", "sparsebundle", "udif",
    // For Windows, as some Macs have a program that runs these.
    "exe", "msi", "bat", "cmd", "com", "scr", "pif", "ps1", "vbs", "vbe", "jse", "wsf", "hta", "lnk",
]

/// For Quick Look. Its panel has a button that opens the file, and nothing asks then. So a file that could run something
/// is shown as plain text. Nil if it is none.
func harmlessText(_ file: URL, in folder: URL) throws -> URL? {
    guard try isKind(.file, file) else { return nil }
    let handle = try FileHandle(forReadingFrom: file)
    defer { try? handle.close() }
    guard !(try handle.read(upToCount: 1 << 16) ?? Data()).contains(0) else { return nil }
    let text = folder.appending(exactName: "text.txt")
    guard chmod(file.exactPath, 0o600) == 0, rename(file.exactPath, text.exactPath) == 0 else {
        throw EngineError(code: "io", message: String(cString: strerror(errno)))
    }
    return text
}
