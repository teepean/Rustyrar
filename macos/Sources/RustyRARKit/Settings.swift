import Combine
import FinderShared
import Foundation

public enum AfterExtracting: String, CaseIterable, Sendable {
    case nothing, showInFinder
}

/// What the General page of Settings sets.
public struct GeneralSettings: Equatable, Sendable {
    private static let formatKey = "defaultFormat"
    private static let levelKey = "defaultLevel"
    private static let afterExtractingKey = "afterExtracting"

    /// What the compress sheet starts with. "Add to name.7z" and "name.zip" in Finder do not use the level.
    public var format: ArchiveFormat { didSet { if level == .ultra, format != .sevenZ { level = .maximum } } }
    public var level: CompressionLevel
    public var afterExtracting: AfterExtracting

    public init(format: ArchiveFormat = .sevenZ, level: CompressionLevel = .normal, afterExtracting: AfterExtracting = .nothing) {
        self.format = format
        self.level = level
        self.afterExtracting = afterExtracting
    }

    /// Writes nothing. A missing or damaged value means the default.
    public init(defaults: UserDefaults) {
        func saved<Value: RawRepresentable>(_ key: String) -> Value? where Value.RawValue == String {
            (defaults.object(forKey: key) as? String).flatMap(Value.init)
        }
        self.init(level: saved(Self.levelKey) ?? .normal, afterExtracting: saved(Self.afterExtractingKey) ?? .nothing)
        // Those for a single file are not offered.
        if let format: ArchiveFormat = saved(Self.formatKey), ArchiveFormat.general.contains(format) { setFormat(format) }
    }

    /// In a function, because `didSet` is not called from `init`.
    private mutating func setFormat(_ format: ArchiveFormat) { self.format = format }

    public func save(to defaults: UserDefaults) {
        defaults.set(format.rawValue, forKey: Self.formatKey)
        defaults.set(level.rawValue, forKey: Self.levelKey)
        defaults.set(afterExtracting.rawValue, forKey: Self.afterExtractingKey)
    }
}

/// What the General and Finder pages of the settings window show. Each change is saved at once.
@MainActor public final class SettingsModel: ObservableObject {
    @Published public var general: GeneralSettings { didSet { if general != oldValue { general.save(to: defaults) } } }
    /// The Finder extension reads it each time its menu opens.
    @Published public var menu: FinderMenuSettings { didSet { if menu != oldValue { menu.save(to: defaults) } } }
    /// Only macOS can change it.
    @Published public private(set) var isExtensionOn: Bool

    private let defaults: UserDefaults
    private let readExtension: () -> Bool

    public init(defaults: UserDefaults, isExtensionOn: @escaping () -> Bool) {
        self.defaults = defaults
        readExtension = isExtensionOn
        general = GeneralSettings(defaults: defaults)
        menu = FinderMenuSettings(defaults: defaults)
        self.isExtensionOn = isExtensionOn()
    }

    /// The user may come back from System Settings.
    public func refresh() { isExtensionOn = readExtension() }

    // ---- General ----

    public var formats: [ArchiveFormat] { ArchiveFormat.general }
    /// Empty for a TAR.
    public var levels: [CompressionLevel] { general.format.levels }

    // ---- The Finder menu ----

    public var isMenuEmpty: Bool { menu.enabled.isEmpty }
    public func selectAll() { menu.enabled = Set(FinderCommand.allCases) }
    /// Of the whole page.
    public func restoreMenuDefaults() { menu = FinderMenuSettings() }
}
