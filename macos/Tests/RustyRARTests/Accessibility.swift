import AppKit
import XCTest

/// What VoiceOver finds in the content of a window, in its order. Each control must say what it is for.
@MainActor func checkedControls(in window: NSWindow, atLeast count: Int, file: StaticString = #filePath, line: UInt = #line) throws -> [(role: String, label: String)] {
    let roles: Set<NSAccessibility.Role> = [.button, .checkBox, .radioButton, .popUpButton, .menuButton, .textField, .radioGroup, .disclosureTriangle]
    var found: [(role: String, label: String)] = []
    func look(_ element: Any) {
        // SwiftUI's elements do not have the protocol, but its methods.
        guard let element = element as? NSObject else { return }
        func text(_ key: String) -> String? {
            guard element.responds(to: Selector((key))) else { return nil }
            let value = element.value(forKey: key)
            return value as? String ?? (value as? NSAttributedString)?.string
        }
        // Its arrows are of no interest, and have no names.
        if text("accessibilityRole") == NSAccessibility.Role.scrollBar.rawValue { return }
        if let role = text("accessibilityRole"), roles.contains(.init(rawValue: role)) {
            found.append((role, ["accessibilityLabel", "accessibilityTitle"].compactMap(text).first { !$0.isEmpty } ?? ""))
        }
        if element.responds(to: Selector(("accessibilityChildren"))) { (element.value(forKey: "accessibilityChildren") as? [Any])?.forEach(look) }
    }
    // As VoiceOver does. Without it, SwiftUI has no elements. Only for this process.
    NSApp.setValue(true, forKey: "accessibilityEnhancedUserInterface")
    defer { NSApp.setValue(false, forKey: "accessibilityEnhancedUserInterface") }
    look(try XCTUnwrap(window.contentView))
    print("AX \(window.title): " + found.map { "\($0.role) \"\($0.label)\"" }.joined(separator: ", "))
    XCTAssertGreaterThanOrEqual(found.count, count, window.title, file: file, line: line)
    for control in found { XCTAssertFalse(control.label.isEmpty, "\(window.title): a \(control.role) has no label", file: file, line: line) }
    return found
}
