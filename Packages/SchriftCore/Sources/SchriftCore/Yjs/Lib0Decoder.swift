import Foundation

// MARK: - lib0 variable-length decoding primitives (yjs UpdateEncoderV1 wire format)

/// Errors raised while reading a lib0-encoded byte stream.
enum Lib0DecodingError: Error, Equatable {
    /// Reached the end of the buffer before the requested value was complete.
    case truncated
    /// A variable-length integer ran longer than 64 bits — a malformed stream.
    case malformedVarInt
    /// A `readVarString` payload was not valid UTF-8.
    case invalidUTF8
    /// `readAny` met a byte outside lib0 `writeAny`'s tag range (116–127) — i.e.
    /// malformed input, since lib0 never emits anything else.
    case unsupportedAnyTag(UInt8)
    /// A `readAny` value nested deeper than `Lib0Decoder.maxAnyNestingDepth`.
    case anyNestingTooDeep
}

/// Cursor over a byte buffer implementing the subset of lib0's binary *decoding*
/// that Schrift needs. It is the read-side mirror of `Lib0Encoder`
/// (`YjsUpdateEncoder.swift`) — every `read*` here undoes exactly one `write*`
/// there. Kept in `Core/Yjs` as the single lib0 read implementation, shared by
/// the collaboration wire codecs and (later) the Yjs CRDT core.
///
/// See github.com/dmonad/lib0 `decoding.js`. Decoding is pure value code: it
/// carries no concurrency annotations and is callable from any isolation domain.
struct Lib0Decoder {
    private let bytes: [UInt8]
    /// Read cursor, in bytes from the start of the buffer.
    private(set) var offset = 0

    init(_ data: Data) {
        self.bytes = [UInt8](data)
    }

    /// Whether any unread bytes remain.
    var hasMoreData: Bool { offset < bytes.count }

    /// Count of unread bytes.
    var remainingCount: Int { bytes.count - offset }

    /// Capacity to reserve for a list whose length prefix says `count`. Capped low because lists
    /// nest: each level's reservation is still held while its children make theirs.
    func reservation(for count: UInt) -> Int {
        min(Int(exactly: count) ?? 0, remainingCount, 1024)
    }

    /// Reads a single byte.
    mutating func readUInt8() throws -> UInt8 {
        guard offset < bytes.count else { throw Lib0DecodingError.truncated }
        defer { offset += 1 }
        return bytes[offset]
    }

    /// The next byte without advancing the cursor, or nil at end of buffer.
    func peekUInt8() -> UInt8? {
        offset < bytes.count ? bytes[offset] : nil
    }

    /// Reads `count` raw bytes.
    mutating func readBytes(_ count: Int) throws -> Data {
        // `count <= remaining` (both non-negative) also prevents `offset + count`
        // from overflowing, so a bogus huge length reads as truncation, not a trap.
        guard count >= 0, count <= bytes.count - offset else { throw Lib0DecodingError.truncated }
        let slice = bytes[offset..<offset + count]
        offset += count
        return Data(slice)
    }

    /// Reads and returns every remaining byte, advancing the cursor to the end.
    mutating func readRemaining() -> Data {
        let slice = bytes[offset...]
        offset = bytes.count
        return Data(slice)
    }

    /// Unsigned LEB128 — the inverse of `Lib0Encoder.writeVarUInt`.
    mutating func readVarUInt() throws -> UInt {
        var result: UInt = 0
        var shift: UInt = 0
        while true {
            let byte = try readUInt8()
            // A well-formed varUInt for any 64-bit value is at most 10 bytes;
            // beyond that the shift would drop bits, so reject it.
            guard shift <= 63 else { throw Lib0DecodingError.malformedVarInt }
            // The 10th group sits at shift 63, where only bit 0 fits in a UInt; a
            // larger group would silently drop its high bits. lib0 rejects the
            // same over-range value, so throw rather than return a wrong number.
            guard shift < 63 || byte & 0x7F <= 1 else { throw Lib0DecodingError.malformedVarInt }
            result |= UInt(byte & 0x7F) << shift
            if byte & 0x80 == 0 { return result }
            shift += 7
        }
    }

    /// lib0 signed varint — the inverse of `Lib0Encoder.writeVarInt`: the first
    /// byte carries the sign in bit `0x40` and the continuation flag in `0x80`,
    /// leaving 6 low value bits; further bytes are 7-bit groups.
    mutating func readVarInt() throws -> Int {
        let first = try readUInt8()
        let negative = (first & 0x40) != 0
        var result = UInt(first & 0x3F)
        var shift: UInt = 6
        var byte = first
        while byte & 0x80 != 0 {
            byte = try readUInt8()
            guard shift <= 63 else { throw Lib0DecodingError.malformedVarInt }
            // The top group lands at shift 62, where only its low 2 bits fit in a
            // UInt (→ magnitude bits 62/63); a larger group would silently drop its
            // high bits. Reject that, mirroring readVarUInt's shift-63 guard.
            // (Values 2/3 keep bit 63 and are then caught by the magnitude guard.)
            guard shift < 62 || byte & 0x7F <= 0x03 else { throw Lib0DecodingError.malformedVarInt }
            result |= UInt(byte & 0x7F) << shift
            shift += 7
        }
        // Reconstruct the signed value without a trapping narrowing conversion:
        // `Int(bitPattern:)` reinterprets and never traps, while the guards reject
        // a magnitude too large to be a valid `Int` of that sign (a malformed
        // stream) — yet still admit `Int.min` (magnitude 2^63, negative), so the
        // full `Int` range that `Lib0Encoder.writeVarInt` can emit round-trips.
        if negative {
            guard result <= UInt(Int.max) &+ 1 else { throw Lib0DecodingError.malformedVarInt }
            return Int(bitPattern: ~result &+ 1)  // two's-complement negation
        } else {
            guard result <= UInt(Int.max) else { throw Lib0DecodingError.malformedVarInt }
            return Int(bitPattern: result)
        }
    }

    /// `varUInt(utf8 byte length)` followed by that many UTF-8 bytes. Reuses
    /// `readVarUint8Array` so the length + clamped-read logic lives in one place.
    ///
    /// lib0 decodes with `ignoreBOM: true`, so a leading U+FEFF is a real scalar,
    /// not a byte-order mark to swallow — a `writeVarString`/`readVarString` pair
    /// must therefore round-trip it. `String(data:encoding:.utf8)` rejects
    /// ill-formed UTF-8 (nil) but *strips* a leading BOM, while
    /// `String(decoding:as:)` keeps the BOM but silently substitutes U+FFFD for
    /// bad bytes. So validate with the former and decode with the latter: invalid
    /// UTF-8 still throws, and the BOM survives.
    mutating func readVarString() throws -> String {
        let data = try readVarUint8Array()
        guard String(data: data, encoding: .utf8) != nil else {
            throw Lib0DecodingError.invalidUTF8
        }
        return String(decoding: data, as: UTF8.self)
    }

    /// `varUInt(length)` followed by that many raw bytes — the inverse of
    /// `Lib0Encoder.writeVarUint8Array`.
    mutating func readVarUint8Array() throws -> Data {
        let length = try readVarUInt()
        return try readBytes(Int(exactly: length) ?? Int.max)
    }

    /// How deeply `readAny` will follow nested object/array tags before throwing.
    ///
    /// Object (118) and array (117) values nest, so a few bytes of `75 01 75 01 …`
    /// describe arbitrarily deep nesting — and every level is one more Swift stack
    /// frame. That input is attacker-controlled (it arrives from a peer through
    /// `YUpdateDecoder.decodeContent`'s any/doc refs), and a stack overflow is a
    /// fatal machine fault, not a Swift error: it would kill the process straight
    /// through `DocumentReplicaSession.integrate`'s fail-safe `catch`, which exists
    /// precisely so malformed wire data can never take the app down. Throwing keeps
    /// that guarantee — and matches the oracle, since a
    /// JS decoder hitting its own stack limit raises a *catchable* RangeError.
    ///
    /// The cap is far above real content: BlockNote block props are flat objects
    /// of primitives, nesting two or three levels at most.
    static let maxAnyNestingDepth = 64

    /// Decodes a lib0 `readAny` value — the full tag set (116–127), the inverse of
    /// `Lib0Encoder.writeAny`. A byte outside that range is malformed input and
    /// throws `unsupportedAnyTag`; nesting past `maxAnyNestingDepth` throws
    /// `anyNestingTooDeep`.
    mutating func readAny() throws -> YAnyValue {
        try readAny(depth: 0)
    }

    private mutating func readAny(depth: Int) throws -> YAnyValue {
        guard depth <= Self.maxAnyNestingDepth else { throw Lib0DecodingError.anyNestingTooDeep }
        let tag = try readUInt8()
        switch tag {
        case 119: return .string(try readVarString())
        case 125:
            // lib0's -0 is exactly the single byte 0x40 (sign bit set, magnitude 0,
            // no continuation). Swift `Int` can't hold -0, so keep it distinct to
            // round-trip byte-identically; every other varint round-trips as `.int`.
            if peekUInt8() == 0x40 {
                _ = try readUInt8()
                return .negativeZero
            }
            return .int(try readVarInt())
        case 124: return .float32(try readBytes(4))  // big-endian, re-emitted verbatim
        case 123: return .float64(try readBytes(8))
        case 122: return .bigInt(try readBytes(8))
        case 120: return .bool(true)
        case 121: return .bool(false)
        case 126: return .null
        case 127: return .undefined
        case 118:  // object: varUint(count) then count × (varString key, any value)
            let count = try readVarUInt()
            var entries: [YAnyObjectEntry] = []
            entries.reserveCapacity(reservation(for: count))
            for _ in 0..<count {
                let key = try readVarString()
                entries.append(YAnyObjectEntry(key: key, value: try readAny(depth: depth + 1)))
            }
            return .object(entries)
        case 117:  // array: varUint(count) then count × any value
            let count = try readVarUInt()
            var values: [YAnyValue] = []
            values.reserveCapacity(reservation(for: count))
            for _ in 0..<count { values.append(try readAny(depth: depth + 1)) }
            return .array(values)
        case 116: return .uint8Array(try readVarUint8Array())
        default: throw Lib0DecodingError.unsupportedAnyTag(tag)
        }
    }
}
