import Foundation

/// Neovim RPC uses string keys and integer handles. Consume unsupported values
/// (e.g. extension handles in replies) so the next frame stays aligned.
enum Value: Sendable, Equatable {
    case int(Int), string(String), bool(Bool), array([Value]), map([String: Value]), null

    var number: Int? { if case let .int(n) = self { return n }; return nil }
    var text: String? { if case let .string(s) = self { return s }; return nil }
    var items: [Value] { if case let .array(a) = self { return a }; return [] }
    var fields: [String: Value] { if case let .map(m) = self { return m }; return [:] }

    func encoded() -> Data {
        var data = Data()
        func append<T: FixedWidthInteger>(_ n: T) {
            withUnsafeBytes(of: n.bigEndian) { data.append(contentsOf: $0) }
        }
        func write(_ value: Value) {
            switch value {
            case .null: data.append(0xc0)
            case .bool(let flag): data.append(flag ? 0xc3 : 0xc2)
            case .int(let n):
                if (-32...127).contains(n) { data.append(UInt8(truncatingIfNeeded: n)) }
                else { data.append(0xd3); append(Int64(n)) }
            case .string(let s):
                let n = s.utf8.count
                if n < 32 { data.append(0xa0 + UInt8(n)) }
                else { data.append(0xdb); append(UInt32(n)) }
                data.append(contentsOf: s.utf8)
            case .array(let a):
                if a.count < 16 { data.append(0x90 + UInt8(a.count)) }
                else { data.append(0xdd); append(UInt32(a.count)) }
                a.forEach(write)
            case .map(let m):
                if m.count < 16 { data.append(0x80 + UInt8(m.count)) }
                else { data.append(0xdf); append(UInt32(m.count)) }
                for (key, v) in m { write(.string(key)); write(v) }
            }
        }
        write(self)
        return data
    }
}

struct MessageStream {
    enum Failure: Error { case incomplete, invalid }
    private var bytes: [UInt8] = []
    private var offset = 0

    /// A pipe read can split an object at any byte, or contain several objects.
    mutating func receive(_ data: Data) throws -> [Value] {
        bytes.append(contentsOf: data)
        var frames: [Value] = []
        while offset < bytes.count {
            let start = offset
            do { frames.append(try read(depth: 0)) }
            catch Failure.incomplete { offset = start; break }
        }
        if offset == bytes.count {
            bytes.removeAll(keepingCapacity: true)
        } else if offset > 0 {
            bytes.removeFirst(offset)
        }
        offset = 0
        return frames
    }

    private mutating func take(_ count: Int) throws -> ArraySlice<UInt8> {
        guard count >= 0 else { throw Failure.invalid }
        guard count <= bytes.count - offset else { throw Failure.incomplete }
        defer { offset += count }
        return bytes[offset..<(offset + count)]
    }

    private mutating func uint64(_ size: Int) throws -> UInt64 {
        try take(size).reduce(0 as UInt64) { ($0 << 8) | UInt64($1) }
    }

    private mutating func uint(_ size: Int) throws -> Int {
        let value = try uint64(size)
        guard value <= UInt64(Int.max) else { throw Failure.invalid }
        return Int(value)
    }

    private mutating func read(depth: Int) throws -> Value {
        guard depth < 128 else { throw Failure.invalid }
        let tag = try uint(1)
        switch tag {
        case 0...127: return .int(tag)
        case 0xe0...0xff: return .int(tag - 256)
        case 0xc0: return .null
        case 0xc2, 0xc3: return .bool(tag == 0xc3)
        case 0xcc...0xcf: return .int(try uint(1 << (tag - 0xcc)))
        case 0xd0...0xd3:
            let size = 1 << (tag - 0xd0)
            let raw = try uint64(size)
            let shift = 64 - size * 8
            return .int(Int(Int64(bitPattern: raw << shift) >> shift))
        case 0xa0...0xbf, 0xd9...0xdb, 0xc4...0xc6:
            let size = tag < 0xc0 ? tag & 31 : try uint(1 << (tag - (tag >= 0xd9 ? 0xd9 : 0xc4)))
            return .string(String(decoding: try take(size), as: UTF8.self))
        case 0x90...0x9f, 0xdc, 0xdd:
            let count = tag < 0xdc ? tag & 15 : try uint(tag == 0xdc ? 2 : 4)
            var array: [Value] = []
            for _ in 0..<count { array.append(try read(depth: depth + 1)) }
            return .array(array)
        case 0x80...0x8f, 0xde, 0xdf:
            let count = tag < 0xde ? tag & 15 : try uint(tag == 0xde ? 2 : 4)
            var map: [String: Value] = [:]
            for _ in 0..<count {
                let key = try read(depth: depth + 1)
                let value = try read(depth: depth + 1)
                if let name = key.text { map[name] = value }
            }
            return .map(map)
        case 0xca, 0xcb: _ = try take(tag == 0xca ? 4 : 8)
        case 0xc7...0xc9:
            let length = try uint(1 << (tag - 0xc7))
            let (total, overflow) = length.addingReportingOverflow(1)
            guard !overflow else { throw Failure.invalid }
            _ = try take(total)
        case 0xd4...0xd8: _ = try take(1 + (1 << (tag - 0xd4)))
        default: throw Failure.invalid
        }
        return .null
    }
}
