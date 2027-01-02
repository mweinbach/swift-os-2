/// Sample layout at one point of a graph. `map` holds one speaker position
/// per byte, first channel lowest.
public struct AudioReachFormat: Equatable {
    public var rate: UInt32
    public var bits: UInt16
    public var channels: UInt16
    public var map: UInt64

    public init(_ f: AudioFormat, map: UInt64 = 0) {
        rate = f.sampleRate; bits = UInt16(f.bitsPerSample); channels = UInt16(f.channels)
        self.map = map != 0 ? map : Self.standardMap(Int(f.channels))
    }

    public static func standardMap(_ n: Int) -> UInt64 {
        switch n {
        case 1: return 0x03
        case 2: return 0x0201
        case 3: return 0x03_0201
        case 4: return 0x0504_0201
        case 5: return 0x05_0403_0201
        case 6: return 0x0504_0306_0201
        case 8: return 0x0908_0504_0306_0201
        default: return 0
        }
    }

    func position(_ i: Int) -> UInt8 { UInt8(truncatingIfNeeded: map >> UInt64(i * 8)) }
    var container: UInt16 { bits == 24 ? 32 : bits }
    var isValid: Bool {
        guard channels >= 1, channels <= 8, bits == 16 || bits == 24, rate >= 8000, rate <= 192_000 else { return false }
        var i = 0
        while i < Int(channels) { if position(i) == 0 { return false }; i += 1 }
        return true
    }
}

/// The codec DMA port a graph ends or begins at.
public struct AudioReachPort: Equatable {
    /// 1 codec, 2 speakers, 3 voice activation.
    public var type: UInt32
    public var index: UInt32
    public var rate: UInt32
    /// Zero follows the stream's channel count.
    public var channels: UInt8
    public var map: UInt64

    public init(type: UInt32, index: UInt32 = 1, rate: UInt32 = 48000, channels: UInt8 = 0, map: UInt64 = 0) {
        self.type = type; self.index = index; self.rate = rate; self.channels = channels; self.map = map
    }

    /// Four speakers arrive as left pair, then right pair. The engine
    /// repeats each side of a stereo stream on both of its speakers.
    public static func speakers(_ count: UInt8 = 4) -> AudioReachPort {
        AudioReachPort(type: 2, channels: count, map: count == 4 ? 0x0902_0801 : count == 6 ? 0x0603_0908_0201 : 0)
    }

    public static var microphones: AudioReachPort { AudioReachPort(type: 3) }
}

/// Fixed playback and capture graphs. They reproduce the speaker and
/// microphone paths shared by the published Glymur topologies, so no
/// topology file is needed.
public enum AudioReachGraph {
    public enum Part: UInt8 { case playbackStream, playbackDevice, captureDevice, captureStream }

    enum Kind: UInt32 {
        case write = 0x0700_1000, read, converter = 0x0700_1003, encoder, decoder
        case resampler = 0x0700_1015, logger = 0x0700_101a, volume, sink = 0x0700_1023, source
    }

    static func id(_ p: Part) -> UInt32 {
        switch p {
        case .playbackStream: return 0x4001
        case .playbackDevice: return 0x4005
        case .captureDevice: return 0x4018
        case .captureStream: return 0x4003
        }
    }

    static func base(_ p: Part) -> UInt32 {
        switch p {
        case .playbackStream: return 0x6001
        case .playbackDevice: return 0x6050
        case .captureDevice: return 0x6180
        case .captureStream: return 0x6020
        }
    }

    static func count(_ p: Part) -> Int {
        switch p {
        case .playbackStream: return 6
        case .playbackDevice: return 3
        case .captureDevice: return 2
        case .captureStream: return 5
        }
    }

    static func kind(_ p: Part, _ i: Int) -> Kind {
        let play: [6 of Kind] = [.write, .decoder, .converter, .volume, .resampler, .logger]
        let out: [3 of Kind] = [.logger, .resampler, .sink]
        let cap: [5 of Kind] = [.logger, .resampler, .converter, .encoder, .read]
        switch p {
        case .playbackStream: return play[i]
        case .playbackDevice: return out[i]
        case .captureDevice: return i == 0 ? .source : .logger
        case .captureStream: return cap[i]
        }
    }

    static func isCapture(_ p: Part) -> Bool { p == .captureDevice || p == .captureStream }
    static func endpoint(capture: Bool) -> UInt32 { capture ? 0x6024 : 0x6001 }
    static func upstream(capture: Bool) -> Part { capture ? .captureDevice : .playbackStream }
    static func downstream(capture: Bool) -> Part { capture ? .captureStream : .playbackDevice }

    /// Appends one parameter block. `pad` rounds the declared size.
    struct Params {
        var w: ByteWriter
        var start = 0
        init(_ b: UnsafeMutableRawBufferPointer) { w = ByteWriter(b) }
        mutating func begin(_ module: UInt32, _ id: UInt32) {
            start = w.count
            w.u32(module); w.u32(id); w.u32(0); w.u32(0)
        }
        mutating func end(pad: Int = 8) {
            w.align(pad)
            guard w.ok else { return }
            w.patch(UInt64(w.count - start - 16), 4, at: start + 8)
        }
        mutating func word(_ module: UInt32, _ id: UInt32, _ v: UInt32, pad: Int = 4) {
            begin(module, id); w.u32(v); end(pad: pad)
        }
        mutating func prop(_ id: UInt32, _ v: UInt32) { w.u32(id); w.u32(4); w.u32(v) }
        mutating func link(_ a: UInt32, _ b: UInt32) { w.u32(a); w.u32(1); w.u32(b); w.u32(2) }
        var bytes: UnsafeRawBufferPointer? { w.ok ? w.written : nil }
    }

    /// Encodes the description of one subgraph. The downstream half also
    /// carries the link from the upstream half, which must already be open.
    public static func encode(_ p: Part, into out: UnsafeMutableRawBufferPointer) -> Int? {
        var e = Params(out)
        let g = id(p), b = base(p), n = count(p)
        let cap = isCapture(p)
        e.begin(1, 0x0800_1001); e.w.u32(1); e.w.u32(g); e.w.u32(3)
        e.prop(0x0800_100e, 2)
        e.prop(0x0800_100f, p == .playbackStream ? 2 : 1)
        e.prop(0x0800_1010, cap ? 2 : 1)
        e.end()
        e.begin(1, 0x0800_1000); e.w.u32(1); e.w.u32(g); e.w.u32(4)
        e.w.u32(0x0800_1011); e.w.u32(8); e.w.u32(1); e.w.u32(0x0b00_1001)
        e.prop(0x0800_1012, cap ? 4 : 1)
        e.prop(0x0800_1013, 0x2000)
        e.prop(0x0800_1014, 2)
        e.end()
        e.begin(1, 0x0800_1002); e.w.u32(1); e.w.u32(g); e.w.u32(g); e.w.u32(UInt32(n))
        var i = 0
        while i < n { e.w.u32(kind(p, i).rawValue); e.w.u32(b + UInt32(i)); i += 1 }
        e.end()
        e.begin(1, 0x0800_1003); e.w.u32(UInt32(n))
        i = 0
        while i < n {
            let k = kind(p, i)
            e.w.u32(b + UInt32(i)); e.w.u32(1); e.w.u32(0x0800_1015); e.w.u32(8)
            e.w.u32(k == .write || k == .source ? 0 : 1)
            e.w.u32(k == .read || k == .sink ? 0 : 1)
            i += 1
        }
        e.end()
        let joined = p == downstream(capture: cap)
        e.begin(1, 0x0800_1004); e.w.u32(UInt32(n - 1 + (joined ? 1 : 0)))
        if joined {
            let u = upstream(capture: cap)
            e.link(base(u) + UInt32(count(u) - 1), b)
        }
        i = 1
        while i < n { e.link(b + UInt32(i - 1), b + UInt32(i)); i += 1 }
        e.end()
        return e.w.result
    }

    static func word(_ module: UInt32, _ id: UInt32, _ v: UInt32, into out: UnsafeMutableRawBufferPointer) -> UnsafeRawBufferPointer {
        var e = Params(out)
        e.word(module, id, v)
        return e.w.written
    }

    static func map8(_ e: inout Params, _ f: AudioReachFormat) {
        var i = 0
        while i < Int(f.channels) { e.w.u8(f.position(i)); i += 1 }
    }

    static func samples(_ e: inout Params, _ f: AudioReachFormat) {
        e.w.u16(f.bits); e.w.u16(1); e.w.u16(f.container); e.w.u16(f.bits - 1); e.w.u16(1)
    }

    /// Configuration of module `i`, or an empty block when it needs none.
    static func configure(_ p: Part, _ i: Int, _ f: AudioReachFormat, port: AudioReachPort,
                          into out: UnsafeMutableRawBufferPointer) -> UnsafeRawBufferPointer? {
        var e = Params(out)
        let m = base(p) + UInt32(i), k = kind(p, i), ch = Int(f.channels)
        switch k {
        case .write:
            e.begin(m, 0x0800_100c)
            e.w.u32(1); e.w.u32(0x0900_1000); e.w.u32(UInt32(16 + ch))
            e.w.u32(f.rate); samples(&e, f); e.w.u16(f.channels); map8(&e, f)
            // Only the payload is rounded here.
            e.w.zeros(Bytes.alignUp(28 + ch, 8) - (28 + ch))
            e.end(pad: 4)
        case .read:
            break
        case .converter, .encoder, .decoder:
            e.begin(m, 0x0800_1008)
            e.w.u32(1); e.w.u32(0x0900_1000); e.w.u32(UInt32(Bytes.alignUp(16 + ch, 4)))
            samples(&e, f)
            e.w.u16(k == .converter && p == .playbackStream ? 3 : 1)
            e.w.u16(0); e.w.u16(f.channels); map8(&e, f)
            e.end()
        case .resampler:
            e.begin(m, 0x0800_1024)
            e.w.u32(f.rate); e.w.u16(f.bits); e.w.u16(f.channels)
            var c = 0
            while c < ch { e.w.u16(UInt16(f.position(c))); c += 1 }
            e.end(pad: 4)
        case .logger:
            e.begin(m, 0x0800_1031)
            e.w.u32(p == .playbackStream || p == .captureStream ? 0x19af : 0x19ab); e.w.u32(1); e.w.u32(0)
            e.end(pad: 4)
        case .volume:
            break
        case .sink, .source:
            e.begin(m, 0x0800_1017); e.w.u32(f.rate); e.w.u16(f.bits); e.w.u16(f.channels); e.w.u32(1); e.end()
            e.word(m, 0x0800_1018, 1, pad: 8)
            e.begin(m, 0x0800_1063); e.w.u32(port.type); e.w.u32(port.index); e.w.u32((1 << UInt32(ch)) - 1); e.end()
            e.word(m, 0x0800_1176, 0, pad: 8)
        }
        return e.bytes
    }
}
