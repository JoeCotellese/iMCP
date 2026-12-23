// ABOUTME: Converts tool arguments parsed by JSONSerialization into MCP Values for the HTTP transport.
// ABOUTME: Keeps JSON booleans distinct from the numbers 0 and 1, which Foundation bridges to the same class.

import Foundation
import MCP

/// Convert raw dictionary arguments to Value dictionary
func convertToValueDict(_ dict: [String: Any]) -> [String: Value] {
    var result: [String: Value] = [:]
    for (key, rawValue) in dict {
        result[key] = convertToValue(rawValue)
    }
    return result
}

/// Convert a raw value to MCP.Value
func convertToValue(_ rawValue: Any) -> Value {
    // JSON booleans also cast to Int, and the numbers 0 and 1 also cast to Bool, so check the underlying type.
    if CFGetTypeID(rawValue as CFTypeRef) == CFBooleanGetTypeID(), let bool = rawValue as? Bool {
        return .bool(bool)
    }

    switch rawValue {
    case let string as String:
        return .string(string)
    case let int as Int:
        return .int(int)
    case let double as Double:
        return .double(double)
    case let array as [Any]:
        return .array(array.map { convertToValue($0) })
    case let dict as [String: Any]:
        return .object(convertToValueDict(dict))
    case is NSNull:
        return .null
    default:
        // Try to convert to string as fallback
        return .string(String(describing: rawValue))
    }
}
