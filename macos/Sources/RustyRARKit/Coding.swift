import FinderShared
import Foundation

/// A path, or a list of them, that is a plain path in the JSON of the engine. A `URL` would be
/// written as `file://…`.
@propertyWrapper
public struct EnginePath<Value: EnginePathValue>: Codable, Equatable, Sendable {
    public var wrappedValue: Value

    public init(wrappedValue: Value) {
        self.wrappedValue = wrappedValue
    }

    public init(from decoder: Decoder) throws {
        wrappedValue = Value(enginePath: try decoder.singleValueContainer().decode(Value.Coded.self))
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(wrappedValue.enginePath)
    }
}

public protocol EnginePathValue: Equatable, Sendable {
    associatedtype Coded: Codable
    init(enginePath: Coded)
    var enginePath: Coded { get }
}

extension URL: EnginePathValue {
    public init(enginePath: String) { self.init(exactPath: enginePath) }
    public var enginePath: String { exactPath }
}

extension [URL]: EnginePathValue {
    public init(enginePath: [String]) { self = enginePath.map(URL.init(exactPath:)) }
    public var enginePath: [String] { map(\.exactPath) }
}

/// A password that does not show when a request is printed or dumped.
@propertyWrapper
public struct Secret: Codable, Equatable, Sendable, CustomStringConvertible, CustomReflectable {
    public var wrappedValue: String?

    public init(wrappedValue: String?) {
        self.wrappedValue = wrappedValue
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        wrappedValue = container.decodeNil() ? nil : try container.decode(String.self)
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(wrappedValue)
    }

    public var description: String { wrappedValue == nil ? "none" : "hidden" }
    public var customMirror: Mirror { Mirror(self, children: []) }
}

extension KeyedDecodingContainer {
    /// Found by the compiler for a `Secret`, so that its field can be left out.
    func decode(_ type: Secret.Type, forKey key: Key) throws -> Secret {
        try decodeIfPresent(type, forKey: key) ?? Secret(wrappedValue: nil)
    }
}
