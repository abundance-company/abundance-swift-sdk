import Foundation

/// A `Decoder` over a `JSONSerialization` tree that records every object key
/// the model asks for. The contract tests run each sample through the real
/// `JSONDecoder` (authoritative for required fields and types) and through
/// this one, then report every key in the sample that the Swift model never
/// looked at: a field the firmware sends that the SDK silently drops.
///
/// Paths are dotted, with array indices folded to `[]`, e.g.
/// `recordings[].utc_fit.reason`.
final class KeyTrace {
    private(set) var used: Set<String> = []
    func mark(_ path: String) { used.insert(path) }

    /// Every object-key path in a JSON tree.
    static func paths(in value: Any, prefix: String = "") -> Set<String> {
        var out: Set<String> = []
        if let object = value as? [String: Any] {
            for (key, child) in object {
                let path = prefix.isEmpty ? key : prefix + "." + key
                out.insert(path)
                out.formUnion(paths(in: child, prefix: path))
            }
        } else if let array = value as? [Any] {
            for child in array {
                out.formUnion(paths(in: child, prefix: prefix + "[]"))
            }
        }
        return out
    }

    /// Decodes `type` from `data`, returning the sample keys it never read.
    static func unreadKeys<T: Decodable>(
        _ type: T.Type,
        from data: Data,
        snakeCase: Bool
    ) throws -> Set<String> {
        let root = try JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed])
        let trace = KeyTrace()
        let decoder = TracingDecoder(value: root, path: "", trace: trace, snakeCase: snakeCase, codingPath: [])
        _ = try T(from: decoder)
        return paths(in: root).subtracting(trace.used)
    }
}

/// `JSONDecoder.KeyDecodingStrategy.convertFromSnakeCase`, same algorithm.
func camelFromSnake(_ key: String) -> String {
    guard key.contains("_") else { return key }
    let leading = key.prefix(while: { $0 == "_" })
    let trailing = String(key.reversed().prefix(while: { $0 == "_" }))
    let core = key.dropFirst(leading.count).dropLast(trailing.count)
    let parts = core.split(separator: "_", omittingEmptySubsequences: true)
    guard let first = parts.first else { return key }
    let rest = parts.dropFirst().map { $0.capitalized }
    return String(leading) + String(first) + rest.joined() + trailing
}

private struct AnyKey: CodingKey {
    var stringValue: String
    var intValue: Int?
    init(stringValue: String) { self.stringValue = stringValue }
    init?(intValue: Int) { self.stringValue = "\(intValue)"; self.intValue = intValue }
}

private struct TracingDecoder: Decoder {
    let value: Any
    let path: String
    let trace: KeyTrace
    let snakeCase: Bool
    var codingPath: [CodingKey]
    var userInfo: [CodingUserInfoKey: Any] { [:] }

    func container<Key: CodingKey>(keyedBy type: Key.Type) throws -> KeyedDecodingContainer<Key> {
        guard let object = value as? [String: Any] else {
            throw DecodingError.typeMismatch([String: Any].self, .init(codingPath: codingPath, debugDescription: "not an object at \(path)"))
        }
        return KeyedDecodingContainer(TracingKeyed<Key>(decoder: self, object: object))
    }

    func unkeyedContainer() throws -> UnkeyedDecodingContainer {
        guard let array = value as? [Any] else {
            throw DecodingError.typeMismatch([Any].self, .init(codingPath: codingPath, debugDescription: "not an array at \(path)"))
        }
        return TracingUnkeyed(decoder: self, array: array)
    }

    func singleValueContainer() throws -> SingleValueDecodingContainer {
        TracingSingle(decoder: self)
    }

    func child(_ value: Any, path: String, key: CodingKey) -> TracingDecoder {
        TracingDecoder(value: value, path: path, trace: trace, snakeCase: snakeCase, codingPath: codingPath + [key])
    }
}

/// Converts a JSON leaf to the requested primitive, as JSONDecoder would.
private func primitive<T>(_ value: Any, as type: T.Type, at path: String, codingPath: [CodingKey]) throws -> T {
    func mismatch() -> DecodingError {
        .typeMismatch(T.self, .init(codingPath: codingPath, debugDescription: "\(T.self) expected at \(path), got \(value)"))
    }
    if value is NSNull { throw DecodingError.valueNotFound(T.self, .init(codingPath: codingPath, debugDescription: "null at \(path)")) }
    if T.self == String.self { guard let s = value as? String else { throw mismatch() }; return s as! T }
    guard let number = value as? NSNumber else { throw mismatch() }
    let isBool = CFGetTypeID(number) == CFBooleanGetTypeID()
    if T.self == Bool.self { guard isBool else { throw mismatch() }; return number.boolValue as! T }
    guard !isBool else { throw mismatch() }
    let d = number.doubleValue
    func integer<I: FixedWidthInteger>(_: I.Type) throws -> I {
        guard d.rounded() == d, let i = I(exactly: d) ?? I(exactly: number.int64Value) else { throw mismatch() }
        return i
    }
    switch T.self {
    case is Double.Type: return d as! T
    case is Float.Type: return Float(d) as! T
    case is Int.Type: return try integer(Int.self) as! T
    case is Int8.Type: return try integer(Int8.self) as! T
    case is Int16.Type: return try integer(Int16.self) as! T
    case is Int32.Type: return try integer(Int32.self) as! T
    case is Int64.Type: return number.int64Value as! T
    case is UInt.Type: return try integer(UInt.self) as! T
    case is UInt8.Type: return try integer(UInt8.self) as! T
    case is UInt16.Type: return try integer(UInt16.self) as! T
    case is UInt32.Type: return try integer(UInt32.self) as! T
    case is UInt64.Type: return number.uint64Value as! T
    default: throw mismatch()
    }
}

private func decodeValue<T: Decodable>(_ type: T.Type, from decoder: TracingDecoder) throws -> T {
    switch T.self {
    case is String.Type, is Bool.Type, is Double.Type, is Float.Type,
         is Int.Type, is Int8.Type, is Int16.Type, is Int32.Type, is Int64.Type,
         is UInt.Type, is UInt8.Type, is UInt16.Type, is UInt32.Type, is UInt64.Type:
        return try primitive(decoder.value, as: T.self, at: decoder.path, codingPath: decoder.codingPath)
    default:
        return try T(from: decoder)
    }
}

private struct TracingKeyed<Key: CodingKey>: KeyedDecodingContainerProtocol {
    let decoder: TracingDecoder
    let object: [String: Any]
    var codingPath: [CodingKey] { decoder.codingPath }

    /// The JSON key a coding key reads, honouring the snake_case strategy.
    private func jsonKey(for key: Key) -> String? {
        if decoder.snakeCase {
            return object.keys.first { camelFromSnake($0) == key.stringValue }
        }
        return object[key.stringValue] == nil ? nil : key.stringValue
    }

    private func childPath(_ jsonKey: String) -> String {
        decoder.path.isEmpty ? jsonKey : decoder.path + "." + jsonKey
    }

    var allKeys: [Key] {
        object.keys.compactMap { Key(stringValue: decoder.snakeCase ? camelFromSnake($0) : $0) }
    }

    func contains(_ key: Key) -> Bool {
        guard let json = jsonKey(for: key) else { return false }
        decoder.trace.mark(childPath(json))
        return true
    }

    private func entry(_ key: Key) throws -> (String, Any) {
        guard let json = jsonKey(for: key), let value = object[json] else {
            throw DecodingError.keyNotFound(key, .init(codingPath: codingPath, debugDescription: "missing \(key.stringValue) at \(decoder.path)"))
        }
        decoder.trace.mark(childPath(json))
        return (json, value)
    }

    func decodeNil(forKey key: Key) throws -> Bool {
        let (_, value) = try entry(key)
        return value is NSNull
    }

    func decode<T: Decodable>(_ type: T.Type, forKey key: Key) throws -> T {
        let (json, value) = try entry(key)
        return try decodeValue(T.self, from: decoder.child(value, path: childPath(json), key: key))
    }

    func decodeIfPresent<T: Decodable>(_ type: T.Type, forKey key: Key) throws -> T? {
        guard let json = jsonKey(for: key), let value = object[json] else { return nil }
        decoder.trace.mark(childPath(json))
        if value is NSNull { return nil }
        return try decodeValue(T.self, from: decoder.child(value, path: childPath(json), key: key))
    }

    func nestedContainer<NestedKey: CodingKey>(keyedBy type: NestedKey.Type, forKey key: Key) throws -> KeyedDecodingContainer<NestedKey> {
        let (json, value) = try entry(key)
        return try decoder.child(value, path: childPath(json), key: key).container(keyedBy: type)
    }

    func nestedUnkeyedContainer(forKey key: Key) throws -> UnkeyedDecodingContainer {
        let (json, value) = try entry(key)
        return try decoder.child(value, path: childPath(json), key: key).unkeyedContainer()
    }

    func superDecoder() throws -> Decoder { decoder }

    func superDecoder(forKey key: Key) throws -> Decoder {
        let (json, value) = try entry(key)
        return decoder.child(value, path: childPath(json), key: key)
    }
}

private struct TracingUnkeyed: UnkeyedDecodingContainer {
    let decoder: TracingDecoder
    let array: [Any]
    var currentIndex = 0
    var codingPath: [CodingKey] { decoder.codingPath }
    var count: Int? { array.count }
    var isAtEnd: Bool { currentIndex >= array.count }

    private mutating func next() throws -> TracingDecoder {
        guard !isAtEnd else {
            throw DecodingError.valueNotFound(Any.self, .init(codingPath: codingPath, debugDescription: "array end at \(decoder.path)"))
        }
        let key = AnyKey(intValue: currentIndex)!
        let child = decoder.child(array[currentIndex], path: decoder.path + "[]", key: key)
        currentIndex += 1
        return child
    }

    mutating func decodeNil() throws -> Bool {
        guard !isAtEnd else { return false }
        if array[currentIndex] is NSNull { currentIndex += 1; return true }
        return false
    }

    mutating func decode<T: Decodable>(_ type: T.Type) throws -> T {
        try decodeValue(T.self, from: try next())
    }

    mutating func nestedContainer<NestedKey: CodingKey>(keyedBy type: NestedKey.Type) throws -> KeyedDecodingContainer<NestedKey> {
        try next().container(keyedBy: type)
    }

    mutating func nestedUnkeyedContainer() throws -> UnkeyedDecodingContainer {
        try next().unkeyedContainer()
    }

    mutating func superDecoder() throws -> Decoder { try next() }
}

private struct TracingSingle: SingleValueDecodingContainer {
    let decoder: TracingDecoder
    var codingPath: [CodingKey] { decoder.codingPath }

    func decodeNil() -> Bool { decoder.value is NSNull }

    func decode<T: Decodable>(_ type: T.Type) throws -> T {
        try decodeValue(T.self, from: decoder)
    }
}
