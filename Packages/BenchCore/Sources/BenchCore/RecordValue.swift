import Foundation

/// A JSON value with an explicit `null`.
///
/// `JSONEncoder` drops optional keys that are `nil`. The analysis side needs
/// every key to be present (a missing key and a null mean different things:
/// "the harness forgot" versus "not applicable on this device"), so records
/// are written through this type instead.
public enum RecordValue: Equatable, Sendable {
    case null
    case bool(Bool)
    case int(Int)
    case double(Double)
    case string(String)

    public static func from(_ v: Int?) -> RecordValue { v.map(RecordValue.int) ?? .null }
    public static func from(_ v: Double?) -> RecordValue { v.map(RecordValue.double) ?? .null }
    public static func from(_ v: String?) -> RecordValue { v.map(RecordValue.string) ?? .null }
    public static func from(_ v: Bool?) -> RecordValue { v.map(RecordValue.bool) ?? .null }

    /// Serialized form. Non-finite doubles become `null` because JSON has no
    /// NaN or infinity and Python's json module would otherwise accept them.
    public var serialized: String {
        switch self {
        case .null: return "null"
        case .bool(let b): return b ? "true" : "false"
        case .int(let i): return String(i)
        case .double(let d):
            guard d.isFinite else { return "null" }
            // Swift's description is the shortest representation that
            // round-trips, e.g. "0.1", "1e-05", "60.0". All are valid JSON.
            return String(describing: d)
        case .string(let s): return RecordValue.escape(s)
        }
    }

    static func escape(_ s: String) -> String {
        var out = "\""
        for scalar in s.unicodeScalars {
            switch scalar {
            case "\"": out += "\\\""
            case "\\": out += "\\\\"
            case "\n": out += "\\n"
            case "\r": out += "\\r"
            case "\t": out += "\\t"
            default:
                if scalar.value < 0x20 {
                    out += String(format: "\\u%04x", scalar.value)
                } else {
                    out.unicodeScalars.append(scalar)
                }
            }
        }
        return out + "\""
    }
}

/// An ordered list of fields that serializes to one JSON object.
public struct RecordObject: Sendable, Equatable {
    public private(set) var fields: [(String, RecordValue)] = []

    public init() {}

    public init(_ fields: [(String, RecordValue)]) {
        for (k, v) in fields { self[k] = v }
    }

    public subscript(key: String) -> RecordValue? {
        get { fields.first { $0.0 == key }?.1 }
        set {
            if let i = fields.firstIndex(where: { $0.0 == key }) {
                if let newValue { fields[i].1 = newValue } else { fields.remove(at: i) }
            } else if let newValue {
                fields.append((key, newValue))
            }
        }
    }

    public var keys: [String] { fields.map(\.0) }

    public var serialized: String {
        "{" + fields.map { RecordValue.escape($0.0) + ": " + $0.1.serialized }.joined(separator: ", ") + "}"
    }

    public static func == (lhs: RecordObject, rhs: RecordObject) -> Bool {
        lhs.fields.count == rhs.fields.count
            && zip(lhs.fields, rhs.fields).allSatisfy { $0.0 == $1.0 && $0.1 == $1.1 }
    }
}
