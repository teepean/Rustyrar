import Foundation

/// Which Finder menu items the user wants. The app saves them; the extension can only read them.
public struct FinderMenuSettings: Equatable {
    public var enabled: Set<FinderCommand>
    public var useSubmenu: Bool
    public var showIcons: Bool

    // The turned-off commands are saved, so that commands added later are on.
    private static let disabledKey = "finderDisabledCommands"
    private static let submenuKey = "finderUseSubmenu"
    private static let iconsKey = "finderShowIcons"

    public init(enabled: Set<FinderCommand> = Set(FinderCommand.allCases), useSubmenu: Bool = true,
                showIcons: Bool = true) {
        self.enabled = enabled
        self.useSubmenu = useSubmenu
        self.showIcons = showIcons
    }

    /// Writes nothing. A missing or damaged value means the default.
    public init(defaults: UserDefaults) {
        let disabled = defaults.object(forKey: Self.disabledKey) as? [String] ?? []
        self.init(
            enabled: Set(FinderCommand.allCases).subtracting(disabled.compactMap(FinderCommand.init(rawValue:))),
            useSubmenu: defaults.object(forKey: Self.submenuKey) as? Bool ?? true,
            showIcons: defaults.object(forKey: Self.iconsKey) as? Bool ?? true
        )
    }

    public func save(to defaults: UserDefaults) {
        let disabled = FinderCommand.allCases.filter { !enabled.contains($0) }
        defaults.set(disabled.map(\.rawValue), forKey: Self.disabledKey)
        defaults.set(useSubmenu, forKey: Self.submenuKey)
        defaults.set(showIcons, forKey: Self.iconsKey)
    }
}
