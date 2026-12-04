import Foundation

// Telegram's TL serialisation, driven by Telegram's published schema
// (`telegram_api.tl` and `mtproto_api.tl`, bundled as resources). The schema
// says how every object is laid out on the wire, so FileFluss decodes any
// answer — messages with all their nested media, peers and flags — without a
// hand-written type per object, and builds requests by constructor name.

// MARK: - Values

indirect enum TLValue: Sendable {
    case int(Int32)
    case long(Int64)
    case double(Double)
    /// TL `string` and `bytes` are the same on the wire.
    case bytes(Data)
    case bool(Bool)
    /// int128 / int256: raw little-endian bytes.
    case raw(Data)
    case vector([TLValue])
    case object(TLObject)
    /// An already serialised boxed object (a query nested in invokeWithLayer).
    case serialized(Data)

    var int: Int32? { if case .int(let v) = self { return v }; return nil }
    var long: Int64? {
        switch self {
        case .long(let v): return v
        case .int(let v): return Int64(v)
        default: return nil
        }
    }
    var data: Data? {
        switch self {
        case .bytes(let d), .raw(let d): return d
        default: return nil
        }
    }
    var string: String? { data.map { String(decoding: $0, as: UTF8.self) } }
    var bool: Bool? { if case .bool(let v) = self { return v }; return nil }
    var object: TLObject? { if case .object(let o) = self { return o }; return nil }
    var vector: [TLValue]? { if case .vector(let v) = self { return v }; return nil }
    var objects: [TLObject] { vector?.compactMap(\.object) ?? [] }
}

extension TLValue {
    static func string(_ s: String) -> TLValue { .bytes(Data(s.utf8)) }
}

struct TLObject: Sendable {
    /// The constructor's name, e.g. `message` or `messages.sendMedia`.
    let name: String
    var fields: [String: TLValue]

    init(_ name: String, _ fields: [String: TLValue] = [:]) {
        self.name = name
        self.fields = fields
    }

    subscript(_ key: String) -> TLValue? { fields[key] }

    /// A `flags.N?true` field.
    func flag(_ key: String) -> Bool { fields[key]?.bool ?? false }
}

// MARK: - Wire primitives

struct TLWriter {
    private(set) var data = Data()

    init() { data.reserveCapacity(256) }

    mutating func uint32(_ v: UInt32) { withUnsafeBytes(of: v.littleEndian) { data.append(contentsOf: $0) } }
    mutating func int32(_ v: Int32) { uint32(UInt32(bitPattern: v)) }
    mutating func int64(_ v: Int64) { withUnsafeBytes(of: v.littleEndian) { data.append(contentsOf: $0) } }
    mutating func double(_ v: Double) { withUnsafeBytes(of: v.bitPattern.littleEndian) { data.append(contentsOf: $0) } }
    mutating func raw(_ d: Data) { data.append(d) }

    mutating func bytes(_ d: Data) {
        let header: Int
        if d.count <= 253 {
            data.append(UInt8(d.count))
            header = 1
        } else {
            data.append(254)
            data.append(UInt8(d.count & 0xFF))
            data.append(UInt8((d.count >> 8) & 0xFF))
            data.append(UInt8((d.count >> 16) & 0xFF))
            header = 4
        }
        data.append(d)
        let padding = (4 - (header + d.count) % 4) % 4
        if padding > 0 { data.append(Data(count: padding)) }
    }
}

struct TLReader {
    let buffer: [UInt8]
    private(set) var position = 0

    init(_ data: Data) { buffer = [UInt8](data) }

    var remaining: Int { buffer.count - position }

    mutating func raw(_ count: Int) throws -> Data {
        guard count >= 0, position + count <= buffer.count else { throw TelegramError.malformed }
        defer { position += count }
        return Data(buffer[position..<(position + count)])
    }

    mutating func uint32() throws -> UInt32 {
        guard position + 4 <= buffer.count else { throw TelegramError.malformed }
        var v: UInt32 = 0
        for i in 0..<4 { v |= UInt32(buffer[position + i]) << (8 * UInt32(i)) }
        position += 4
        return v
    }

    mutating func int32() throws -> Int32 { Int32(bitPattern: try uint32()) }

    mutating func int64() throws -> Int64 {
        let low = UInt64(try uint32())
        let high = UInt64(try uint32())
        return Int64(bitPattern: low | (high << 32))
    }

    mutating func double() throws -> Double {
        let low = UInt64(try uint32())
        let high = UInt64(try uint32())
        return Double(bitPattern: low | (high << 32))
    }

    mutating func bytes() throws -> Data {
        guard position < buffer.count else { throw TelegramError.malformed }
        var length = Int(buffer[position])
        var header = 1
        if length == 254 {
            guard position + 4 <= buffer.count else { throw TelegramError.malformed }
            length = Int(buffer[position + 1]) | Int(buffer[position + 2]) << 8 | Int(buffer[position + 3]) << 16
            header = 4
        }
        position += header
        let value = try raw(length)
        let padding = (4 - (header + length) % 4) % 4
        guard position + padding <= buffer.count else { throw TelegramError.malformed }
        position += padding
        return value
    }
}

// MARK: - Schema

struct TLCombinator: Sendable {
    let name: String
    let id: UInt32
    let params: [TLParam]
    let type: String
    let isFunction: Bool
}

struct TLParam: Sendable {
    let name: String
    let type: TLType
    /// For `flags.N?T`: the flags field and bit.
    let condition: (field: String, bit: Int)?
}

indirect enum TLType: Sendable {
    case flags, int, long, double, string, bytes, int128, int256, trueFlag, bool
    case vector(TLType, boxed: Bool)
    /// A boxed object of the named type (or any object, for `!X`/`Object`).
    case boxed(String)
    /// A bare object: by combinator name, or `%Type` for a type's only constructor.
    case bare(String)

    static func parse(_ text: String) -> TLType {
        switch text {
        case "#": return .flags
        case "int": return .int
        case "long": return .long
        case "double": return .double
        case "string": return .string
        case "bytes": return .bytes
        case "int128": return .int128
        case "int256": return .int256
        case "true": return .trueFlag
        case "Bool": return .bool
        default: break
        }
        if text.hasPrefix("!") { return .boxed(String(text.dropFirst())) }
        if text.hasPrefix("%") { return .bare(text) }
        for prefix in ["Vector<", "vector<"] where text.hasPrefix(prefix) && text.hasSuffix(">") {
            let inner = String(text.dropFirst(prefix.count).dropLast())
            return .vector(parse(inner), boxed: prefix == "Vector<")
        }
        let last = text.split(separator: ".").last.map(String.init) ?? text
        if let first = last.first, first.isUppercase { return .boxed(text) }
        return .bare(text)
    }
}

final class TLSchema: Sendable {
    let byID: [UInt32: TLCombinator]
    let byName: [String: TLCombinator]
    let byType: [String: [TLCombinator]]

    static let vectorID: UInt32 = 0x1cb5c415
    static let boolTrueID: UInt32 = 0x997275b5
    static let boolFalseID: UInt32 = 0xbc799737
    static let gzipPackedID: UInt32 = 0x3072cfa1

    /// The bundled schema; `layer` is the API layer it describes.
    static let shared: TLSchema = {
        let texts = ["mtproto_api", "telegram_api"].compactMap { name -> String? in
            guard let url = Bundle.module.url(forResource: name, withExtension: "tl") else { return nil }
            return try? String(contentsOf: url, encoding: .utf8)
        }
        return TLSchema(texts: texts)
    }()

    /// Must match the bundled `telegram_api.tl`.
    static let layer: Int32 = 234

    init(texts: [String]) {
        var byID: [UInt32: TLCombinator] = [:]
        var byName: [String: TLCombinator] = [:]
        var byType: [String: [TLCombinator]] = [:]
        for text in texts {
            var isFunction = false
            for rawLine in text.split(whereSeparator: \.isNewline) {
                let line = rawLine.trimmingCharacters(in: .whitespaces)
                if line.hasPrefix("---functions---") { isFunction = true; continue }
                if line.hasPrefix("---types---") { isFunction = false; continue }
                guard !line.hasPrefix("//"), let combinator = Self.parseLine(line, isFunction: isFunction) else { continue }
                byID[combinator.id] = combinator
                byName[combinator.name] = combinator
                if !isFunction { byType[combinator.type, default: []].append(combinator) }
            }
        }
        self.byID = byID
        self.byName = byName
        self.byType = byType
    }

    static func parseLine(_ line: String, isFunction: Bool) -> TLCombinator? {
        guard line.hasSuffix(";"), let equals = line.range(of: " = ", options: .backwards) else { return nil }
        let head = line[..<equals.lowerBound]
        let type = line[equals.upperBound...].dropLast().trimmingCharacters(in: .whitespaces)
        let tokens = head.split(separator: " ")
        guard let first = tokens.first, let hash = first.firstIndex(of: "#") else { return nil }
        let name = String(first[..<hash])
        guard let id = UInt32(first[first.index(after: hash)...], radix: 16), name != "vector" else { return nil }
        var params: [TLParam] = []
        for token in tokens.dropFirst() {
            if token.hasPrefix("{") { continue }  // {X:Type}: a type parameter, not data
            guard let colon = token.firstIndex(of: ":") else { return nil }
            let paramName = String(token[..<colon])
            var typeText = String(token[token.index(after: colon)...])
            var condition: (String, Int)?
            if let question = typeText.firstIndex(of: "?") {
                let cond = typeText[..<question]
                let parts = cond.split(separator: ".")
                guard parts.count == 2, let bit = Int(parts[1]) else { return nil }
                condition = (String(parts[0]), bit)
                typeText = String(typeText[typeText.index(after: question)...])
            }
            params.append(TLParam(name: paramName, type: TLType.parse(typeText), condition: condition))
        }
        return TLCombinator(name: name, id: id, params: params, type: type, isFunction: isFunction)
    }

    func combinator(named name: String) throws -> TLCombinator {
        guard let c = byName[name] else { throw TelegramError.unknownConstructor(name) }
        return c
    }

    // MARK: Encoding

    func encode(_ object: TLObject) throws -> Data {
        var w = TLWriter()
        try encodeBoxed(object, into: &w)
        return w.data
    }

    private func encodeBoxed(_ object: TLObject, into w: inout TLWriter) throws {
        let c = try combinator(named: object.name)
        w.uint32(c.id)
        try encodeFields(object, combinator: c, into: &w)
    }

    private func encodeFields(_ object: TLObject, combinator c: TLCombinator, into w: inout TLWriter) throws {
        for param in c.params {
            if case .flags = param.type {
                var flags: UInt32 = 0
                for other in c.params {
                    guard let cond = other.condition, cond.field == param.name, let value = object.fields[other.name] else { continue }
                    if case .trueFlag = other.type, value.bool != true { continue }
                    flags |= 1 << UInt32(cond.bit)
                }
                w.uint32(flags)
                continue
            }
            let value = object.fields[param.name]
            if param.condition != nil {
                guard let value else { continue }
                if case .trueFlag = param.type { continue }
                try encodeValue(value, type: param.type, into: &w)
            } else {
                guard let value else { throw TelegramError.missingField("\(c.name).\(param.name)") }
                try encodeValue(value, type: param.type, into: &w)
            }
        }
    }

    private func encodeValue(_ value: TLValue, type: TLType, into w: inout TLWriter) throws {
        switch (type, value) {
        case (.int, .int(let v)): w.int32(v)
        case (.long, .long(let v)): w.int64(v)
        case (.long, .int(let v)): w.int64(Int64(v))
        case (.double, .double(let v)): w.double(v)
        case (.string, .bytes(let d)), (.bytes, .bytes(let d)): w.bytes(d)
        case (.int128, .raw(let d)) where d.count == 16: w.raw(d)
        case (.int256, .raw(let d)) where d.count == 32: w.raw(d)
        case (.bool, .bool(let b)): w.uint32(b ? Self.boolTrueID : Self.boolFalseID)
        case (.vector(let inner, let boxed), .vector(let items)):
            if boxed { w.uint32(Self.vectorID) }
            w.int32(Int32(items.count))
            for item in items { try encodeValue(item, type: inner, into: &w) }
        case (.boxed, .object(let o)): try encodeBoxed(o, into: &w)
        case (.boxed, .serialized(let d)): w.raw(d)
        case (.bare(let name), .object(let o)):
            try encodeFields(o, combinator: try bareCombinator(name, fallback: o.name), into: &w)
        default:
            throw TelegramError.missingField("type mismatch for \(type)")
        }
    }

    private func bareCombinator(_ name: String, fallback: String? = nil) throws -> TLCombinator {
        if name.hasPrefix("%") {
            let typeName = String(name.dropFirst())
            if let only = byType[typeName], only.count == 1 { return only[0] }
            if let fallback { return try combinator(named: fallback) }
            throw TelegramError.unknownConstructor(name)
        }
        return try combinator(named: name)
    }

    // MARK: Decoding

    func decode(_ data: Data, as type: TLType) throws -> TLValue {
        var r = TLReader(data)
        return try decodeValue(type: type, from: &r)
    }

    func decode(_ data: Data, as typeText: String) throws -> TLValue {
        try decode(data, as: TLType.parse(typeText))
    }

    func decodeValue(type: TLType, from r: inout TLReader) throws -> TLValue {
        switch type {
        case .flags, .int: return .int(try r.int32())
        case .long: return .long(try r.int64())
        case .double: return .double(try r.double())
        case .string, .bytes: return .bytes(try r.bytes())
        case .int128: return .raw(try r.raw(16))
        case .int256: return .raw(try r.raw(32))
        case .trueFlag: return .bool(true)
        case .bool:
            switch try r.uint32() {
            case Self.boolTrueID: return .bool(true)
            case Self.boolFalseID: return .bool(false)
            default: throw TelegramError.malformed
            }
        case .vector(let inner, let boxed):
            if boxed {
                let id = try r.uint32()
                if id == Self.gzipPackedID {
                    var unpacked = TLReader(try TelegramGzip.inflate(try r.bytes()))
                    return try decodeValue(type: type, from: &unpacked)
                }
                guard id == Self.vectorID else { throw TelegramError.malformed }
            }
            let count = try r.int32()
            guard count >= 0, Int(count) <= r.remaining else { throw TelegramError.malformed }
            var items: [TLValue] = []
            items.reserveCapacity(Int(count))
            for _ in 0..<count { items.append(try decodeValue(type: inner, from: &r)) }
            return .vector(items)
        case .boxed:
            return .object(try decodeBoxedObject(from: &r))
        case .bare(let name):
            let c = try bareCombinator(name)
            return .object(try decodeFields(c, from: &r))
        }
    }

    func decodeBoxedObject(from r: inout TLReader) throws -> TLObject {
        let id = try r.uint32()
        if id == Self.gzipPackedID {
            var inner = TLReader(try TelegramGzip.inflate(try r.bytes()))
            return try decodeBoxedObject(from: &inner)
        }
        if id == Self.boolTrueID { return TLObject("boolTrue") }
        if id == Self.boolFalseID { return TLObject("boolFalse") }
        guard let c = byID[id] else {
            throw TelegramError.unknownConstructor(String(format: "#%08x", id))
        }
        return try decodeFields(c, from: &r)
    }

    private func decodeFields(_ c: TLCombinator, from r: inout TLReader) throws -> TLObject {
        var fields: [String: TLValue] = [:]
        for param in c.params {
            if let cond = param.condition {
                guard let flags = fields[cond.field]?.int, UInt32(bitPattern: flags) & (1 << UInt32(cond.bit)) != 0 else { continue }
            }
            fields[param.name] = try decodeValue(type: param.type, from: &r)
        }
        return TLObject(c.name, fields)
    }
}

// MARK: - gzip

enum TelegramGzip {
    /// Unpacks `gzip_packed` content: a gzip header around raw DEFLATE data,
    /// which `NSData.decompressed(using: .zlib)` reads.
    static func inflate(_ data: Data) throws -> Data {
        let b = [UInt8](data)
        guard b.count >= 18, b[0] == 0x1f, b[1] == 0x8b, b[2] == 8 else { throw TelegramError.malformed }
        let flags = b[3]
        var offset = 10
        if flags & 0x04 != 0 {
            guard offset + 2 <= b.count else { throw TelegramError.malformed }
            offset += 2 + (Int(b[offset]) | Int(b[offset + 1]) << 8)
        }
        if flags & 0x08 != 0 { while offset < b.count && b[offset] != 0 { offset += 1 }; offset += 1 }
        if flags & 0x10 != 0 { while offset < b.count && b[offset] != 0 { offset += 1 }; offset += 1 }
        if flags & 0x02 != 0 { offset += 2 }
        guard offset < b.count - 8 else { throw TelegramError.malformed }
        let deflated = Data(b[offset..<(b.count - 8)])
        do {
            return try (deflated as NSData).decompressed(using: .zlib) as Data
        } catch {
            throw TelegramError.malformed
        }
    }
}
