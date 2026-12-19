import Foundation

/// A parsed JSON value that JSONEncoder can write, so the oracle can reach the encoder's output
/// for an arbitrary document (the app only encodes fixed structs with it).
enum AnyJSON: Encodable {
    case null, bool(Bool), int(Int64), uint(UInt64), double(Double), string(String)
    case array([AnyJSON]), object([String: AnyJSON])

    init(_ any: Any) {
        switch any {
        case let d as [String: Any]: self = .object(d.mapValues(AnyJSON.init))
        case let a as [Any]: self = .array(a.map(AnyJSON.init))
        case let s as String: self = .string(s)
        case is NSNull: self = .null
        case let n as NSNumber:
            if CFGetTypeID(n) == CFBooleanGetTypeID() { self = .bool(n.boolValue); return }
            switch String(cString: n.objCType) {
            case "q", "i", "s", "c": self = .int(n.int64Value)
            case "Q", "I", "S", "C": self = .uint(n.uint64Value)
            default: self = .double(n.doubleValue)
            }
        default: fatalError("unsupported value \(any)")
        }
    }

    func encode(to encoder: Encoder) throws {
        var single = encoder.singleValueContainer()
        switch self {
        case .null: try single.encodeNil()
        case .bool(let v): try single.encode(v)
        case .int(let v): try single.encode(v)
        case .uint(let v): try single.encode(v)
        case .double(let v): try single.encode(v)
        case .string(let v): try single.encode(v)
        case .array(let v): try single.encode(v)
        case .object(let v): try single.encode(v)
        }
    }
}
