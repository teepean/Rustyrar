import AppKit
import FinderShared
import RustyRARKit
import SwiftUI
import XCTest
@testable import RustyRAR

/// Nothing may come up on the screen of whoever runs the tests.
@MainActor final class FrontTests: XCTestCase {
    private var sources: URL { URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("../../Sources/RustyRAR").standardizedFileURL }

    /// So nothing gets past the switch in there.
    func testOnlyOneFileShowsSomething() throws {
        let calls = try NSRegularExpression(pattern: #"(?<!func |super\.)(makeKeyAndOrderFront|orderFront\w*|beginSheet\w*|deminiaturize|runModal|popUp|setIsVisible|showExtensionManagementInterface)\(|NSApp\.activate\(|\.begin\s*[({]|NSWorkspace\.shared\.(open|activateFileViewerSelecting|selectFile)\("#)
        var seen = 0
        for case let file as URL in try XCTUnwrap(FileManager.default.enumerator(at: sources, includingPropertiesForKeys: nil)) where file.pathExtension == "swift" {
            let text = try String(contentsOf: file, encoding: .utf8)
            let found = calls.matches(in: text, range: NSRange(text.startIndex..., in: text)).compactMap { Range($0.range, in: text).map { String(text[$0]) } }
            seen += found.count
            if file.lastPathComponent != "Front.swift" { XCTAssertEqual(found, [], file.lastPathComponent) }
        }
        XCTAssertGreaterThan(seen, 10)
    }

    /// Each way ends before it reaches the window. `refuse` is replaced here only, as it would end the tests.
    func testNothingIsShownInTests() async throws {
        _ = NSApplication.shared
        XCTAssertTrue(Front.isInTests)
        let usual = Front.refuse
        defer { Front.refuse = usual }
        var refused: [String] = []
        Front.refuse = { refused.append($0) }
        let window = RecordingWindow(contentRect: .zero, styleMask: [.titled], backing: .buffered, defer: true), sheet = RecordingWindow(contentRect: .zero, styleMask: [.titled], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        sheet.isReleasedWhenClosed = false
        for show in [{ Front.show(window, needsAnswer: true) }, { Front.show(window, needsAnswer: false) }, { Front.open(window) }, { Front.raise(window) }, { Front.showQuietly(window) },
                     { Front.restore(window) }, { Front.sheet(sheet, over: window) }, { Front.showQuickLook() }, { Front.showAbout([:]) },
                     { _ = Front.openInItsApp(URL(exactPath: "/nowhere")) }, { Front.reveal([URL(exactPath: "/nowhere")]) }, { Front.revealInside(URL(exactPath: "/nowhere")) },
                     { Front.openExtensionSettings() }] as [() -> Void] {
            let count = refused.count
            show()
            XCTAssertEqual(refused.count, count + 1)
        }
        // Those that wait for the user end as if it had been cancelled.
        let answer = await ask(Question(title: "Q", buttons: ["OK"])), overWindow = await ask(Question(title: "Q", buttons: ["OK"]), over: window)
        XCTAssertNil(answer)
        XCTAssertNil(overWindow)
        for host in [nil, window] {
            let form = FormWindow.make("Form") { _, _ in EmptyView() }, isAgreed = await form.run(over: host)
            XCTAssertFalse(isAgreed)
            XCTAssertFalse(form.isVisible)
        }
        let files = await chooseFilesToCompress(over: nil), folder = await chooseFolder("", over: window)
        XCTAssertNil(files)
        XCTAssertNil(folder)
        XCTAssertGreaterThanOrEqual(refused.count, 13 + 6)
        XCTAssertEqual(window.calls + sheet.calls, [])
        XCTAssertFalse(NSApp.windows.contains(where: \.isVisible))
    }
}

/// Notes what would show it, and does nothing.
private final class RecordingWindow: NSWindow {
    var calls: [String] = []
    override var isMiniaturized: Bool { true }
    override func makeKeyAndOrderFront(_ sender: Any?) { calls.append(#function) }
    override func orderFront(_ sender: Any?) { calls.append(#function) }
    override func orderFrontRegardless() { calls.append(#function) }
    override func deminiaturize(_ sender: Any?) { calls.append(#function) }
    override func beginSheet(_ sheet: NSWindow, completionHandler: ((NSApplication.ModalResponse) -> Void)?) { calls.append(#function) }
}
