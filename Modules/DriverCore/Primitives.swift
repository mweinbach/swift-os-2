/// Outcome shared by every device-class contract in this module. Contracts
/// report failure as values so a driver never needs allocation or unwinding.
public enum DriverStatus: UInt8, Equatable {
    case success
    case unsupported
    case invalidArgument
    case notReady
    case busy
    case timedOut
    case denied
    case exhausted
    case fault
}

/// Bounds-checked byte access over borrowed firmware and wire data.
public enum Bytes {
    @inline(__always)
    public static func fits(_ count: Int, at offset: Int, length: Int) -> Bool {
        offset >= 0 && length >= 0 && offset <= count && length <= count - offset
    }

    public static func u8(_ bytes: UnsafeRawBufferPointer, _ offset: Int) -> UInt8? {
        fits(bytes.count, at: offset, length: 1) ? bytes[offset] : nil
    }

    public static func le16(_ bytes: UnsafeRawBufferPointer, _ offset: Int) -> UInt16? {
        guard fits(bytes.count, at: offset, length: 2) else { return nil }
        return UInt16(bytes[offset]) | UInt16(bytes[offset + 1]) << 8
    }

    public static func le32(_ bytes: UnsafeRawBufferPointer, _ offset: Int) -> UInt32? {
        guard let low = le16(bytes, offset), let high = le16(bytes, offset + 2) else {
            return nil
        }
        return UInt32(low) | UInt32(high) << 16
    }

    public static func le64(_ bytes: UnsafeRawBufferPointer, _ offset: Int) -> UInt64? {
        guard let low = le32(bytes, offset), let high = le32(bytes, offset + 4) else {
            return nil
        }
        return UInt64(low) | UInt64(high) << 32
    }

    public static func be16(_ bytes: UnsafeRawBufferPointer, _ offset: Int) -> UInt16? {
        le16(bytes, offset)?.byteSwapped
    }

    public static func be32(_ bytes: UnsafeRawBufferPointer, _ offset: Int) -> UInt32? {
        le32(bytes, offset)?.byteSwapped
    }

    public static func be64(_ bytes: UnsafeRawBufferPointer, _ offset: Int) -> UInt64? {
        le64(bytes, offset)?.byteSwapped
    }

    @discardableResult
    public static func putLE(
        _ value: UInt64,
        width: Int,
        into bytes: UnsafeMutableRawBufferPointer,
        at offset: Int
    ) -> Bool {
        guard width >= 1, width <= 8, fits(bytes.count, at: offset, length: width) else {
            return false
        }
        var index = 0
        while index < width {
            bytes[offset + index] = UInt8(truncatingIfNeeded: value >> UInt64(index * 8))
            index += 1
        }
        return true
    }

    @discardableResult
    public static func putBE(
        _ value: UInt64,
        width: Int,
        into bytes: UnsafeMutableRawBufferPointer,
        at offset: Int
    ) -> Bool {
        guard width >= 1, width <= 8, fits(bytes.count, at: offset, length: width) else {
            return false
        }
        var index = 0
        while index < width {
            let shift = UInt64((width - 1 - index) * 8)
            bytes[offset + index] = UInt8(truncatingIfNeeded: value >> shift)
            index += 1
        }
        return true
    }

    public static func slice(
        _ bytes: UnsafeRawBufferPointer,
        at offset: Int,
        length: Int
    ) -> UnsafeRawBufferPointer? {
        guard fits(bytes.count, at: offset, length: length) else { return nil }
        return UnsafeRawBufferPointer(rebasing: bytes[offset..<(offset + length)])
    }

    public static func view(_ text: StaticString) -> UnsafeRawBufferPointer {
        UnsafeRawBufferPointer(start: text.utf8Start, count: text.utf8CodeUnitCount)
    }

    public static func equal(
        _ first: UnsafeRawBufferPointer,
        _ second: UnsafeRawBufferPointer
    ) -> Bool {
        guard first.count == second.count else { return false }
        var index = 0
        while index < first.count {
            if first[index] != second[index] { return false }
            index += 1
        }
        return true
    }

    public static func equal(_ bytes: UnsafeRawBufferPointer, _ text: StaticString) -> Bool {
        equal(bytes, view(text))
    }

    public static func hasPrefix(
        _ bytes: UnsafeRawBufferPointer,
        _ prefix: StaticString
    ) -> Bool {
        let expected = view(prefix)
        guard let head = slice(bytes, at: 0, length: expected.count) else { return false }
        return equal(head, expected)
    }

    /// Case-insensitive ASCII substring search for firmware identity strings.
    public static func containsIgnoringCase(
        _ bytes: UnsafeRawBufferPointer,
        _ needle: StaticString
    ) -> Bool {
        let expected = view(needle)
        guard expected.count > 0, expected.count <= bytes.count else { return false }
        var start = 0
        while start <= bytes.count - expected.count {
            var index = 0
            while index < expected.count,
                  fold(bytes[start + index]) == fold(expected[index]) {
                index += 1
            }
            if index == expected.count { return true }
            start += 1
        }
        return false
    }

    static func fold(_ byte: UInt8) -> UInt8 {
        byte >= 65 && byte <= 90 ? byte + 32 : byte
    }

    /// Compares secrets without an early exit on the first differing byte.
    public static func constantTimeEqual(
        _ first: UnsafeRawBufferPointer,
        _ second: UnsafeRawBufferPointer
    ) -> Bool {
        guard first.count == second.count else { return false }
        var difference: UInt8 = 0
        var index = 0
        while index < first.count {
            difference |= first[index] ^ second[index]
            index += 1
        }
        return difference == 0
    }

    public static func wipe(_ bytes: UnsafeMutableRawBufferPointer) {
        var index = 0
        while index < bytes.count {
            bytes[index] = 0
            index += 1
        }
    }

    @discardableResult
    public static func copy(
        _ source: UnsafeRawBufferPointer,
        into destination: UnsafeMutableRawBufferPointer,
        at offset: Int = 0
    ) -> Bool {
        guard fits(destination.count, at: offset, length: source.count) else {
            return false
        }
        var index = 0
        while index < source.count {
            destination[offset + index] = source[index]
            index += 1
        }
        return true
    }
}

/// An owned, fixed-capacity ASCII identifier such as a Device Tree compatible
/// string or an ACPI `_HID`. Overlong identifiers are rejected, never
/// truncated, because truncation could alias two different devices.
public struct HardwareName: Equatable {
    public static var capacity: Int { 48 }

    private var w0: UInt64 = 0
    private var w1: UInt64 = 0
    private var w2: UInt64 = 0
    private var w3: UInt64 = 0
    private var w4: UInt64 = 0
    private var w5: UInt64 = 0
    public private(set) var count: UInt8 = 0

    public init() {}

    public init?(_ bytes: UnsafeRawBufferPointer) {
        guard bytes.count <= Self.capacity else { return nil }
        var index = 0
        while index < bytes.count {
            let byte = bytes[index]
            guard byte > 0x20, byte < 0x7f else { return nil }
            append(byte)
            index += 1
        }
    }

    /// Literal identifiers are part of the build. An invalid literal yields
    /// the empty name, which matches nothing.
    public init(literal: StaticString) {
        self = HardwareName(Bytes.view(literal)) ?? HardwareName()
    }

    public var isEmpty: Bool { count == 0 }

    mutating func append(_ byte: UInt8) {
        guard Int(count) < Self.capacity else { return }
        let shifted = UInt64(byte) << UInt64((Int(count) % 8) * 8)
        switch Int(count) / 8 {
        case 0: w0 |= shifted
        case 1: w1 |= shifted
        case 2: w2 |= shifted
        case 3: w3 |= shifted
        case 4: w4 |= shifted
        default: w5 |= shifted
        }
        count += 1
    }

    public func byte(at index: Int) -> UInt8 {
        guard index >= 0, index < Int(count) else { return 0 }
        let word: UInt64
        switch index / 8 {
        case 0: word = w0
        case 1: word = w1
        case 2: word = w2
        case 3: word = w3
        case 4: word = w4
        default: word = w5
        }
        return UInt8(truncatingIfNeeded: word >> UInt64((index % 8) * 8))
    }

    public func matches(_ bytes: UnsafeRawBufferPointer) -> Bool {
        guard !isEmpty, bytes.count == Int(count) else { return false }
        var index = 0
        while index < bytes.count {
            if byte(at: index) != bytes[index] { return false }
            index += 1
        }
        return true
    }

    public func matches(_ text: StaticString) -> Bool {
        matches(Bytes.view(text))
    }

    public func hasPrefix(_ bytes: UnsafeRawBufferPointer) -> Bool {
        guard bytes.count > 0, bytes.count <= Int(count) else { return false }
        var index = 0
        while index < bytes.count {
            if byte(at: index) != bytes[index] { return false }
            index += 1
        }
        return true
    }

    public func hasPrefix(_ text: StaticString) -> Bool {
        hasPrefix(Bytes.view(text))
    }
}

/// Register access for drivers written against this module. Implementations
/// own ordering and must reject or ignore offsets outside their aperture.
public protocol RegisterAccess {
    var apertureByteCount: UInt64 { get }
    mutating func read32(_ offset: UInt64) -> UInt32
    mutating func write32(_ value: UInt32, _ offset: UInt64)
    /// Orders prior memory writes before a following doorbell write.
    mutating func barrier()
    mutating func relax()
}

/// Monotonic time for bounded waits inside drivers.
public protocol DriverClock {
    var ticksPerSecond: UInt64 { get }
    mutating func now() -> UInt64
    mutating func relax()
}

public extension DriverClock {
    /// Polls until `condition` holds or the deadline passes. The condition is
    /// observed once more after expiry so a late success is not discarded.
    mutating func wait(
        microseconds: UInt64,
        until condition: () -> Bool
    ) -> Bool {
        let rate = ticksPerSecond
        guard rate > 0 else { return condition() }
        let whole = (microseconds / 1_000_000).multipliedReportingOverflow(by: rate)
        let part = (microseconds % 1_000_000).multipliedReportingOverflow(by: rate)
        guard !whole.overflow, !part.overflow else { return false }
        let budget = whole.partialValue &+ part.partialValue / 1_000_000
        let start = now()
        while true {
            if condition() { return true }
            if now() &- start >= budget { return condition() }
            relax()
        }
    }
}

/// Appends bounded ASCII diagnostics to caller-owned storage. Output past the
/// end is dropped and recorded in `truncated`.
public struct TextWriter {
    private let storage: UnsafeMutableRawBufferPointer
    public private(set) var count = 0
    public private(set) var truncated = false

    public init(storage: UnsafeMutableRawBufferPointer) {
        self.storage = storage
    }

    public var capacity: Int { storage.count }

    /// Drops whole lines from the middle of a log, keeping about `head`
    /// bytes at the start and `tail` at the end. Returns the bytes removed.
    public mutating func compact(head: Int, tail: Int, marker: StaticString) -> Int {
        let m = Bytes.view(marker)
        guard head >= 0, tail >= 0, count > head + tail + m.count else { return 0 }
        var a = head
        while a < count && (a == 0 || storage[a - 1] != 10) { a += 1 }
        var b = max(a, count - tail)
        while b < count && (b == 0 || storage[b - 1] != 10) { b += 1 }
        guard b - a > m.count, let p = storage.baseAddress else { return 0 }
        (p + a + m.count).copyMemory(from: p + b, byteCount: count - b)
        var i = 0
        while i < m.count { storage[a + i] = m[i]; i += 1 }
        let removed = b - a - m.count
        count -= removed
        truncated = false
        return removed
    }

    public var written: UnsafeRawBufferPointer {
        UnsafeRawBufferPointer(start: storage.baseAddress, count: count)
    }

    public mutating func byte(_ value: UInt8) {
        guard count < storage.count else {
            truncated = true
            return
        }
        storage[count] = value
        count += 1
    }

    public mutating func text(_ value: StaticString) {
        raw(Bytes.view(value))
    }

    public mutating func raw(_ bytes: UnsafeRawBufferPointer) {
        var index = 0
        while index < bytes.count {
            byte(bytes[index])
            index += 1
        }
    }

    /// Firmware-supplied text is reduced to printable ASCII so it cannot
    /// forge report lines or inject terminal control sequences.
    public mutating func sanitized(_ bytes: UnsafeRawBufferPointer) {
        var index = 0
        while index < bytes.count {
            let value = bytes[index]
            byte(value >= 0x20 && value < 0x7f ? value : 0x3f)
            index += 1
        }
    }

    public mutating func name(_ value: HardwareName) {
        var index = 0
        while index < Int(value.count) {
            byte(value.byte(at: index))
            index += 1
        }
    }

    public mutating func decimal(_ value: UInt64) {
        var divisor: UInt64 = 1
        while value / divisor >= 10 { divisor *= 10 }
        while divisor > 0 {
            byte(48 + UInt8((value / divisor) % 10))
            divisor /= 10
        }
    }

    public mutating func hex(_ value: UInt64, digits: Int = 0) {
        var width = digits
        if width <= 0 || width > 16 {
            width = 1
            while width < 16, value >> UInt64(width * 4) != 0 { width += 1 }
        }
        text("0x")
        hexDigits(value, digits: width)
    }

    public mutating func hexDigits(_ value: UInt64, digits: Int) {
        var remaining = min(max(digits, 1), 16)
        while remaining > 0 {
            remaining -= 1
            let nibble = UInt8((value >> UInt64(remaining * 4)) & 0xf)
            byte(nibble < 10 ? 48 + nibble : 87 + nibble)
        }
    }

    public mutating func line(_ value: StaticString) {
        text(value)
        byte(10)
    }
}
