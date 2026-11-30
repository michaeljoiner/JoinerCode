import Foundation

/// Light JSON Schema check: required, type, enum, items, nested properties. Not a full validator.
public enum SchemaValidator {
    /// Returns a human-readable problem, or nil when `value` satisfies `schema`.
    public static func validate(_ value: JSONValue, against schema: JSONValue, path: String = "arguments") -> String? {
        if let allowed = schema["enum"]?.arrayValue, !allowed.contains(where: { sameValue($0, value) }) {
            let list = allowed.compactMap { $0.stringValue ?? $0.intValue.map(String.init) }.joined(separator: ", ")
            return "\(path) must be one of: \(list)"
        }
        guard let type = schema["type"]?.stringValue else { return nil }
        switch type {
        case "object":
            guard case .object(let obj) = value else { return "\(path) must be an object" }
            for key in schema["required"]?.arrayValue?.compactMap(\.stringValue) ?? [] where obj[key] == nil || obj[key] == .null {
                return "missing required argument '\(key)'"
            }
            let props = schema["properties"]?.objectValue ?? [:]
            for (key, v) in obj.sorted(by: { $0.key < $1.key }) {
                if let sub = props[key] {
                    if v == .null, sub["type"]?.stringValue != "null" { continue }
                    if let err = validate(v, against: sub, path: path == "arguments" ? "'\(key)'" : "\(path).\(key)") { return err }
                } else if schema["additionalProperties"] == .bool(false) {
                    return "unknown argument '\(key)'"
                }
            }
        case "string": if value.stringValue == nil { return "\(path) must be a string" }
        case "integer": if value.intValue == nil { return "\(path) must be an integer" }
        case "number": if value.doubleValue == nil { return "\(path) must be a number" }
        case "boolean": if case .bool = value {} else { return "\(path) must be a boolean" }
        case "array":
            guard let arr = value.arrayValue else { return "\(path) must be an array" }
            if let item = schema["items"] {
                for (i, v) in arr.enumerated() {
                    if let err = validate(v, against: item, path: "\(path)[\(i)]") { return err }
                }
            }
        default: break
        }
        return nil
    }

    /// Equal JSON values, counting 2 and 2.0 as the same number.
    static func sameValue(_ a: JSONValue, _ b: JSONValue) -> Bool {
        if a == b { return true }
        if let x = a.doubleValue, let y = b.doubleValue, a.stringValue == nil, b.stringValue == nil { return x == y }
        return false
    }
}
