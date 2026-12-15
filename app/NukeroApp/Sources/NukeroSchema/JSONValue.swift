import CoreFoundation
import Foundation

/// Preserves exact JSON value distinctions: `bool` vs `int` vs `double` and explicit `null`.
///
/// Foundation's `JSONSerialization` represents booleans as `NSNumber` (matching `CFBooleanGetTypeID`),
/// and `JSONDecoder` can coerce `1.0` into `Int`. `JSONValue` keeps these distinct so differential
/// parity checks against Python JSON outputs catch type drift.
public enum JSONValue: Equatable, Sendable {
    case null
    case bool(Bool)
    case int(Int64)
    case double(Double)
    case string(String)
    case array([JSONValue])
    case object([String: JSONValue])

    public var isNull: Bool {
        if case .null = self { return true }
        return false
    }

    public var boolValue: Bool? {
        if case .bool(let v) = self { return v }
        return nil
    }

    public var intValue: Int? {
        if case .int(let v) = self { return Int(exactly: v) }
        return nil
    }

    public var int64Value: Int64? {
        if case .int(let v) = self { return v }
        return nil
    }

    public var doubleValue: Double? {
        switch self {
        case .double(let v): return v
        case .int(let v): return Double(v)
        default: return nil
        }
    }

    public var stringValue: String? {
        if case .string(let v) = self { return v }
        return nil
    }

    public var arrayValue: [JSONValue]? {
        if case .array(let v) = self { return v }
        return nil
    }

    public var objectValue: [String: JSONValue]? {
        if case .object(let v) = self { return v }
        return nil
    }

    public subscript(key: String) -> JSONValue? {
        guard case .object(let dict) = self else { return nil }
        return dict[key]
    }

    public subscript(index: Int) -> JSONValue? {
        guard case .array(let arr) = self, arr.indices.contains(index) else { return nil }
        return arr[index]
    }

    /// Parses UTF-8 JSON bytes preserving bool / int / double / null distinctions.
    public static func parse(data: Data) throws -> JSONValue {
        let raw = try JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed])
        return try fromFoundation(raw)
    }

    public static func parse(string: String) throws -> JSONValue {
        try parse(data: Data(string.utf8))
    }

    /// Converts a Foundation `JSONSerialization` object into `JSONValue`.
    public static func fromFoundation(_ raw: Any) throws -> JSONValue {
        if raw is NSNull {
            return .null
        }
        if let str = raw as? String {
            return .string(str)
        }
        if let num = raw as? NSNumber {
            if CFGetTypeID(num) == CFBooleanGetTypeID() {
                return .bool(num.boolValue)
            }
            if CFNumberIsFloatType(num) {
                return .double(num.doubleValue)
            }
            return .int(num.int64Value)
        }
        if let arr = raw as? [Any] {
            return .array(try arr.map { try fromFoundation($0) })
        }
        if let dict = raw as? [String: Any] {
            var out: [String: JSONValue] = [:]
            out.reserveCapacity(dict.count)
            for (k, v) in dict {
                out[k] = try fromFoundation(v)
            }
            return .object(out)
        }
        throw DecodingError.dataCorrupted(
            DecodingError.Context(codingPath: [], debugDescription: "Unsupported JSON object type")
        )
    }

    /// Converts back to Foundation objects suitable for `JSONSerialization`.
    public func toFoundation() -> Any {
        switch self {
        case .null:
            return NSNull()
        case .bool(let v):
            return NSNumber(value: v)
        case .int(let v):
            return NSNumber(value: v)
        case .double(let v):
            return NSNumber(value: v)
        case .string(let v):
            return v
        case .array(let arr):
            return arr.map { $0.toFoundation() }
        case .object(let dict):
            var out: [String: Any] = [:]
            out.reserveCapacity(dict.count)
            for (k, v) in dict {
                out[k] = v.toFoundation()
            }
            return out
        }
    }

    /// Serializes to UTF-8 JSON bytes (pretty-printed and sorted keys by default).
    public func encodeData(pretty: Bool = true, sortedKeys: Bool = true) throws -> Data {
        var options: JSONSerialization.WritingOptions = [.fragmentsAllowed, .withoutEscapingSlashes]
        if pretty { options.insert(.prettyPrinted) }
        if sortedKeys { options.insert(.sortedKeys) }
        return try JSONSerialization.data(withJSONObject: toFoundation(), options: options)
    }
}

extension JSONValue: Codable {
    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() {
            self = .null
        } else if let b = try? container.decode(Bool.self) {
            self = .bool(b)
        } else if let i = try? container.decode(Int64.self) {
            self = .int(i)
        } else if let d = try? container.decode(Double.self) {
            self = .double(d)
        } else if let s = try? container.decode(String.self) {
            self = .string(s)
        } else if let arr = try? container.decode([JSONValue].self) {
            self = .array(arr)
        } else if let obj = try? container.decode([String: JSONValue].self) {
            self = .object(obj)
        } else {
            throw DecodingError.dataCorruptedError(in: container, debugDescription: "Unsupported JSON value")
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .null:
            try container.encodeNil()
        case .bool(let v):
            try container.encode(v)
        case .int(let v):
            try container.encode(v)
        case .double(let v):
            try container.encode(v)
        case .string(let v):
            try container.encode(v)
        case .array(let v):
            try container.encode(v)
        case .object(let v):
            try container.encode(v)
        }
    }
}

/// Encodes `nil` explicitly as JSON `null` instead of omitting the key (matching Python `json.dumps`).
@propertyWrapper
public struct ExplicitNull<Wrapped: Codable>: Codable {
    public var wrappedValue: Wrapped?

    public init(wrappedValue: Wrapped?) {
        self.wrappedValue = wrappedValue
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() {
            self.wrappedValue = nil
        } else {
            self.wrappedValue = try container.decode(Wrapped.self)
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        if let value = wrappedValue {
            try container.encode(value)
        } else {
            try container.encodeNil()
        }
    }
}

extension ExplicitNull: Equatable where Wrapped: Equatable {}
extension ExplicitNull: Sendable where Wrapped: Sendable {}

extension KeyedDecodingContainer {
    public func decode<T: Codable>(
        _ type: ExplicitNull<T>.Type,
        forKey key: Self.Key
    ) throws -> ExplicitNull<T> {
        if let value = try decodeIfPresent(ExplicitNull<T>.self, forKey: key) {
            return value
        }
        return ExplicitNull(wrappedValue: nil)
    }
}
