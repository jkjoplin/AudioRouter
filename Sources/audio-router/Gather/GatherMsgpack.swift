import Foundation

/// One MessagePack value, including the extension types Gather's game socket uses.
///
/// Gather's codec (from their client, confirmed by a live observer implementation):
/// ext 0 is a registered value object `{k, v}`, ext 1 is a DateTime in milliseconds,
/// ext 2 is a set encoded as an array, ext 4 is JavaScript `undefined` (distinct from
/// nil — an absent cluster id arrives this way), ext 5 is a bigint. Unknown extensions
/// become `.binary` so one unfamiliar field can't fail the whole frame.
enum GatherValue: Equatable, Sendable {
    case null
    case undefined
    case bool(Bool)
    case int(Int64)
    case double(Double)
    case string(String)
    case binary(Data)
    indirect case array([GatherValue])
    indirect case map([String: GatherValue])

    var map: [String: GatherValue]? {
        if case .map(let m) = self { return m }
        return nil
    }

    var array: [GatherValue]? {
        if case .array(let a) = self { return a }
        return nil
    }

    var string: String? {
        if case .string(let s) = self { return s }
        return nil
    }
}

enum GatherMsgpackError: Error {
    case truncated
    case invalid(String)
    case unsupported(String)
}

enum GatherMsgpack {
    static func decode(_ data: Data) throws -> GatherValue {
        var reader = Reader(data)
        return try reader.readValue()
    }

    static func encode(_ value: GatherValue) throws -> Data {
        var out = Data()
        try write(value, to: &out)
        return out
    }

    // MARK: - Encode (only the plain values the observer handshake sends)

    private static func write(_ value: GatherValue, to out: inout Data) throws {
        switch value {
        case .null:
            out.append(0xc0)
        case .undefined:
            throw GatherMsgpackError.unsupported("undefined")
        case .bool(let b):
            out.append(b ? 0xc3 : 0xc2)
        case .int(let n):
            writeInt(n, to: &out)
        case .double(let n):
            guard n.isFinite else { throw GatherMsgpackError.unsupported("non-finite double") }
            out.append(0xcb)
            var bits = n.bitPattern.bigEndian
            withUnsafeBytes(of: &bits) { out.append(contentsOf: $0) }
        case .string(let s):
            let bytes = Array(s.utf8)
            writeString(bytes, to: &out)
        case .binary:
            throw GatherMsgpackError.unsupported("binary")
        case .array(let items):
            if items.count < 16 {
                out.append(0x90 | UInt8(items.count))
            } else if items.count <= 0xffff {
                out.append(0xdc)
                writeU16(UInt16(items.count), to: &out)
            } else {
                throw GatherMsgpackError.unsupported("array longer than 65535")
            }
            for item in items { try write(item, to: &out) }
        case .map(let map):
            // Undefined values are omitted. Nil and "absent" are different on this
            // protocol, and the handshake only sends keys it has a real value for.
            let keys = map.keys.filter { key in
                if case .undefined = map[key]! { return false }
                return true
            }.sorted()
            if keys.count < 16 {
                out.append(0x80 | UInt8(keys.count))
            } else if keys.count <= 0xffff {
                out.append(0xde)
                writeU16(UInt16(keys.count), to: &out)
            } else {
                throw GatherMsgpackError.unsupported("map larger than 65535")
            }
            for key in keys {
                writeString(Array(key.utf8), to: &out)
                try write(map[key]!, to: &out)
            }
        }
    }

    private static func writeInt(_ n: Int64, to out: inout Data) {
        if n >= 0, n <= 0x7f {
            out.append(UInt8(n))
        } else if n < 0, n >= -32 {
            out.append(UInt8(bitPattern: Int8(n)))
        } else if n >= 0, n <= 0xffff_ffff {
            out.append(0xce)
            writeU32(UInt32(n), to: &out)
        } else {
            out.append(0xd3)
            var bits = UInt64(bitPattern: n).bigEndian
            withUnsafeBytes(of: &bits) { out.append(contentsOf: $0) }
        }
    }

    private static func writeString(_ bytes: [UInt8], to out: inout Data) {
        if bytes.count < 32 {
            out.append(0xa0 | UInt8(bytes.count))
        } else if bytes.count <= 0xff {
            out.append(0xd9)
            out.append(UInt8(bytes.count))
        } else if bytes.count <= 0xffff {
            out.append(0xda)
            writeU16(UInt16(bytes.count), to: &out)
        } else {
            out.append(0xdb)
            writeU32(UInt32(bytes.count), to: &out)
        }
        out.append(contentsOf: bytes)
    }

    private static func writeU16(_ v: UInt16, to out: inout Data) {
        out.append(UInt8(v >> 8))
        out.append(UInt8(v & 0xff))
    }

    private static func writeU32(_ v: UInt32, to out: inout Data) {
        writeU16(UInt16(v >> 16), to: &out)
        writeU16(UInt16(v & 0xffff), to: &out)
    }
}

private struct Reader {
    let data: Data
    var i = 0

    init(_ data: Data) { self.data = data }

    var remaining: Int { data.count - i }

    mutating func need(_ n: Int) throws {
        if remaining < n { throw GatherMsgpackError.truncated }
    }

    mutating func u8() throws -> UInt8 {
        try need(1)
        let v = data[i]
        i += 1
        return v
    }

    mutating func i8() throws -> Int8 {
        Int8(bitPattern: try u8())
    }

    mutating func u16() throws -> UInt16 {
        try need(2)
        let v = UInt16(data[i]) << 8 | UInt16(data[i + 1])
        i += 2
        return v
    }

    mutating func u32() throws -> UInt32 {
        try raw(4).reduce(UInt32(0)) { ($0 << 8) | UInt32($1) }
    }

    mutating func u64() throws -> UInt64 {
        try raw(8).reduce(UInt64(0)) { ($0 << 8) | UInt64($1) }
    }

    mutating func raw(_ n: Int) throws -> Data {
        try need(n)
        let slice = data.subdata(in: i..<(i + n))
        i += n
        return slice
    }

    mutating func readValue() throws -> GatherValue {
        let tag = try u8()
        if tag <= 0x7f { return .int(Int64(tag)) }
        if tag >= 0xe0 { return .int(Int64(tag) - 0x100) }
        if tag >= 0x80 && tag <= 0x8f { return try readMap(Int(tag & 0x0f)) }
        if tag >= 0x90 && tag <= 0x9f { return try readArray(Int(tag & 0x0f)) }
        if tag >= 0xa0 && tag <= 0xbf { return try readString(Int(tag & 0x1f)) }

        switch tag {
        case 0xc0: return .null
        case 0xc1: throw GatherMsgpackError.invalid("0xc1")
        case 0xc2: return .bool(false)
        case 0xc3: return .bool(true)
        case 0xc4: return .binary(try raw(Int(try u8())))
        case 0xc5: return .binary(try raw(Int(try u16())))
        case 0xc6: return .binary(try raw(Int(try u32())))
        case 0xc7: return try readExt(length: Int(try u8()), type: try i8())
        case 0xc8: return try readExt(length: Int(try u16()), type: try i8())
        case 0xc9: return try readExt(length: Int(try u32()), type: try i8())
        case 0xca:
            let bits = try raw(4).reduce(UInt32(0)) { ($0 << 8) | UInt32($1) }
            return .double(Double(Float(bitPattern: bits)))
        case 0xcb:
            return .double(Double(bitPattern: try u64()))
        case 0xcc: return .int(Int64(try u8()))
        case 0xcd: return .int(Int64(try u16()))
        case 0xce: return .int(Int64(try u32()))
        case 0xcf: return .int(try fit(try u64()))
        case 0xd0: return .int(Int64(try i8()))
        case 0xd1:
            let v = Int16(bitPattern: try u16())
            return .int(Int64(v))
        case 0xd2:
            let v = Int32(bitPattern: try u32())
            return .int(Int64(v))
        case 0xd3:
            return .int(Int64(bitPattern: try u64()))
        case 0xd4: return try readExt(length: 1, type: try i8())
        case 0xd5: return try readExt(length: 2, type: try i8())
        case 0xd6: return try readExt(length: 4, type: try i8())
        case 0xd7: return try readExt(length: 8, type: try i8())
        case 0xd8: return try readExt(length: 16, type: try i8())
        case 0xd9: return try readString(Int(try u8()))
        case 0xda: return try readString(Int(try u16()))
        case 0xdb: return try readString(Int(try u32()))
        case 0xdc: return try readArray(Int(try u16()))
        case 0xdd: return try readArray(Int(try u32()))
        case 0xde: return try readMap(Int(try u16()))
        case 0xdf: return try readMap(Int(try u32()))
        default:
            throw GatherMsgpackError.invalid(String(format: "tag 0x%02x", tag))
        }
    }

    mutating func readString(_ length: Int) throws -> GatherValue {
        let bytes = try raw(length)
        guard let s = String(data: bytes, encoding: .utf8) else {
            throw GatherMsgpackError.invalid("utf-8")
        }
        return .string(s)
    }

    mutating func readArray(_ length: Int) throws -> GatherValue {
        guard length >= 0, length <= 5_000_000 else { throw GatherMsgpackError.invalid("array length") }
        var items: [GatherValue] = []
        items.reserveCapacity(min(length, 4096))
        for _ in 0..<length { items.append(try readValue()) }
        return .array(items)
    }

    mutating func readMap(_ length: Int) throws -> GatherValue {
        guard length >= 0, length <= 5_000_000 else { throw GatherMsgpackError.invalid("map length") }
        var map: [String: GatherValue] = [:]
        map.reserveCapacity(min(length, 64))
        for _ in 0..<length {
            let keyValue = try readValue()
            let value = try readValue()
            map[Self.keyString(keyValue)] = value
        }
        return .map(map)
    }

    mutating func readExt(length: Int, type: Int8) throws -> GatherValue {
        guard length >= 0, length <= 32_000_000 else { throw GatherMsgpackError.invalid("ext length") }
        let payload = try raw(length)
        switch type {
        case 0:
            // Registered value object. Body map is spread so `{value: "Busy"}` stays
            // readable; a scalar body is wrapped as `value`.
            guard let wrapper = try? GatherMsgpack.decode(payload).map,
                  let kind = wrapper["k"]?.string else {
                return (try? GatherMsgpack.decode(payload)) ?? .null
            }
            if let body = wrapper["v"]?.map {
                var merged = body
                merged["$type"] = .string(kind)
                return .map(merged)
            }
            return .map(["$type": .string(kind), "value": wrapper["v"] ?? .null])
        case 1:
            return (try? GatherMsgpack.decode(payload)) ?? .null
        case 2:
            if case .array(let items) = try GatherMsgpack.decode(payload) { return .array(items) }
            return .array([])
        case 4:
            return .undefined
        case 5:
            if payload.count == 8 {
                let bits = payload.reduce(UInt64(0)) { ($0 << 8) | UInt64($1) }
                return .int(Int64(bitPattern: bits))
            }
            return (try? GatherMsgpack.decode(payload)) ?? .binary(payload)
        default:
            return .binary(payload)
        }
    }

    private static func keyString(_ value: GatherValue) -> String {
        switch value {
        case .string(let s): return s
        case .int(let n): return String(n)
        case .bool(let b): return b ? "true" : "false"
        case .null, .undefined: return ""
        default: return ""
        }
    }

    private func fit(_ bits: UInt64) throws -> Int64 {
        guard bits <= UInt64(Int64.max) else { throw GatherMsgpackError.invalid("uint64 overflow") }
        return Int64(bits)
    }
}
