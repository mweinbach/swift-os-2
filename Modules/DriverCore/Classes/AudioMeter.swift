/// Measures 16-bit stereo audio at 48 kHz without keeping samples: the
/// offset, the level around it, and the strength of a 1 kHz tone.
public struct AudioMeter {
    public struct Side {
        var sum = 0, power = 0, a = 0, b = 0
        var offsets = 0, levels = 0, tones = 0
    }

    /// Samples in one cycle of the 1 kHz tone.
    public static var cycle: Int { 48 }
    /// Samples averaged at a time, so a drifting phase still counts.
    public static var block: Int { 2400 }

    var left = Side(), right = Side()
    public private(set) var frames = 0
    public private(set) var peak = 0
    var blocks = 0

    public init() {}

    /// A triangle wave from -12 to 12 with a period of `cycle` samples.
    public static func wave(_ i: Int) -> Int {
        let p = i % cycle
        return (p < cycle / 2 ? p : cycle - p) - cycle / 4
    }

    static func root(_ v: Int) -> Int {
        var r = 0, bit = 1 << 30
        while bit > 0 {
            let t = r + bit
            if t * t <= v { r = t }
            bit >>= 1
        }
        return r
    }

    static func add(_ v: Int, _ i: Int, _ s: inout Side) {
        s.sum += v; s.power += v * v
        s.a += v * wave(i); s.b += v * wave(i + cycle / 4)
        guard i == block - 1 else { return }
        let dc = s.sum / block
        s.offsets += dc
        s.levels += root(max(0, s.power / block - dc * dc))
        // The product of two such waves averages a third of their amplitudes' product.
        let x = s.a / (block / 8), y = s.b / (block / 8)
        s.tones += root(x * x + y * y) / 32
        s.sum = 0; s.power = 0; s.a = 0; s.b = 0
    }

    public mutating func add(_ data: UnsafeRawBufferPointer) {
        var o = 0
        while o + 3 < data.count {
            let l = Int(Int16(bitPattern: Bytes.r16(data, o))), r = Int(Int16(bitPattern: Bytes.r16(data, o + 2)))
            peak = max(peak, max(abs(l), abs(r)))
            let i = frames % Self.block
            Self.add(l, i, &left); Self.add(r, i, &right)
            if i == Self.block - 1 { blocks += 1 }
            frames += 1; o += 4
        }
    }

    public var isEmpty: Bool { blocks == 0 }
    public func offset(_ side: Int) -> Int { blocks == 0 ? 0 : (side == 0 ? left : right).offsets / blocks }
    /// Root mean square around the offset.
    public func level(_ side: Int) -> Int { blocks == 0 ? 0 : (side == 0 ? left : right).levels / blocks }
    /// Amplitude of the 1 kHz tone.
    public func tone(_ side: Int) -> Int { blocks == 0 ? 0 : (side == 0 ? left : right).tones / blocks }

    public func write(_ w: inout TextWriter) {
        w.kv("peak", peak)
        guard blocks > 0 else { return }
        w.text(" dc="); w.signed(Int64(offset(0))); w.byte(44); w.signed(Int64(offset(1)))
        w.kv("level", level(0)); w.byte(44); w.decimal(UInt64(level(1)))
        w.kv("tone", tone(0)); w.byte(44); w.decimal(UInt64(tone(1)))
    }
}
