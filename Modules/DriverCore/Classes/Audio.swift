public extension AudioFormat {
    /// 24-bit samples travel in 32-bit containers.
    var frameBytes: Int { Int(channels) * (bitsPerSample == 16 ? 2 : 4) }
    func frames(milliseconds: UInt32) -> Int { Int(UInt64(sampleRate) * UInt64(milliseconds) / 1000) }
}

public enum AudioEndpointKind: UInt8 { case speaker, headphone, microphone, headset, display, line }

public struct AudioEndpoint: Equatable {
    public var kind: AudioEndpointKind
    public var capture: Bool
    public var channels: UInt8
    public var connected: Bool
    public init(_ kind: AudioEndpointKind, capture: Bool, channels: UInt8 = 2, connected: Bool = true) {
        self.kind = kind; self.capture = capture; self.channels = channels; self.connected = connected
    }

    var rank: Int {
        switch kind {
        case .headset: return 5
        case .headphone: return 4
        case .line: return 3
        case .speaker, .microphone: return 2
        case .display: return 1
        }
    }

    /// Default endpoint: attached accessories win over built-in ones.
    public static func preferred(_ list: UnsafeBufferPointer<AudioEndpoint>, capture: Bool) -> Int? {
        var best: Int?, i = 0
        while i < list.count {
            if list[i].capture == capture && list[i].connected && (best == nil || list[i].rank > list[best!].rank) { best = i }
            i += 1
        }
        return best
    }
}

public enum AudioGain {
    /// Linear gain in Q15 for a slider position, about 48 dB of range.
    public static func q15(percent: UInt8) -> UInt32 {
        let p = UInt32(min(percent, 100))
        if p == 0 { return 0 }
        // Each 12.5 points is 6 dB; interpolate within the octave.
        let down = (100 - p) * 2, octave = down / 25, frac = down % 25
        return (32768 * (50 - frac) / 50) >> octave
    }

    /// Attenuation in whole decibels for a slider position, on the same
    /// curve as `q15`.
    public static func attenuation(percent: UInt8) -> Int { (Int(100 - min(percent, 100)) * 48 + 50) / 100 }

    public static func apply(_ g: UInt32, to b: UnsafeMutableRawBufferPointer, _ f: AudioFormat) {
        let gain = Int64(min(g, 32768))
        if gain == 32768 { return }
        let r = Bytes.frozen(b)
        var o = 0
        if f.bitsPerSample == 16 {
            while o + 2 <= b.count {
                Bytes.w16(UInt16(bitPattern: Int16((Int64(Int16(bitPattern: Bytes.r16(r, o))) * gain) >> 15)), b, o); o += 2
            }
        } else {
            while o + 4 <= b.count {
                Bytes.w32(UInt32(bitPattern: Int32((Int64(Int32(bitPattern: Bytes.r32(r, o))) * gain) >> 15)), b, o); o += 4
            }
        }
    }
}

/// Cyclic sample buffer shared with hardware. Positions count bytes since
/// the start of the stream.
public struct PCMRing {
    public let buffer: DMABuffer
    public let period: Int
    public let frame: Int
    public private(set) var hardware: UInt64 = 0
    public private(set) var client: UInt64 = 0
    public private(set) var glitches = 0
    let capture: Bool

    public init?(_ b: DMABuffer, format: AudioFormat, periodFrames: Int, capture: Bool) {
        let f = format.frameBytes
        guard periodFrames > 0, periodFrames <= 1 << 20 else { return nil }
        period = periodFrames * f; frame = f; buffer = b; self.capture = capture
        guard b.cpu.count >= period * 2, b.cpu.count % period == 0 else { return nil }
        Bytes.wipe(b.cpu)
    }

    public var size: UInt64 { UInt64(buffer.cpu.count) }
    public var filled: UInt64 { capture ? hardware - client : client - hardware }
    var offset: Int { Int(client % size) }

    /// Records the hardware position within the ring.
    public mutating func advance(to pos: Int) {
        guard pos >= 0, pos < buffer.cpu.count else { return }
        let now = Int(hardware % size)
        hardware += UInt64(pos >= now ? pos - now : buffer.cpu.count - now + pos)
        if capture {
            if hardware - client > size { glitches += 1; client = hardware - size }
        } else if hardware > client {
            glitches += 1; client = hardware
            Bytes.wipe(buffer.cpu)
        }
    }

    public mutating func write(_ s: UnsafeRawBufferPointer, gain: UInt32 = 32768, _ f: AudioFormat) -> Int {
        guard !capture else { return 0 }
        let n = min(s.count, Int(size - filled)) / frame * frame
        let o = offset, first = min(n, buffer.cpu.count - o)
        Bytes.ringWrite(Bytes.part(s, 0, n), into: buffer.cpu, at: o)
        AudioGain.apply(gain, to: Bytes.part(buffer.cpu, o, first), f)
        AudioGain.apply(gain, to: Bytes.part(buffer.cpu, 0, n - first), f)
        client += UInt64(n)
        return n
    }

    public mutating func read(into out: UnsafeMutableRawBufferPointer) -> Int {
        guard capture else { return 0 }
        let n = min(out.count, Int(filled)) / frame * frame
        Bytes.ringRead(Bytes.frozen(buffer.cpu), at: offset, into: out, n)
        client += UInt64(n)
        return n
    }
}

public protocol PCMEngine {
    mutating func prepare(_ f: AudioFormat, capture: Bool, ring: DMABuffer, period: Int) -> DriverStatus
    mutating func trigger(_ run: Bool) -> DriverStatus
    /// Byte offset the hardware has reached.
    mutating func position() -> Int
    /// Period length the engine needs for this format.
    func periodFrames(_ f: AudioFormat, capture: Bool) -> Int
    /// Bytes the client has written or read since the stream started.
    mutating func commit(_ client: UInt64)
}

public extension PCMEngine {
    func periodFrames(_ f: AudioFormat, capture: Bool) -> Int { f.frames(milliseconds: 10) }
    mutating func commit(_ client: UInt64) {}
}

public protocol AudioCodec {
    mutating func configure(_ f: AudioFormat, capture: Bool) -> DriverStatus
    mutating func setMuted(_ m: Bool, capture: Bool) -> DriverStatus
    mutating func setGain(percent: UInt8, capture: Bool) -> DriverStatus
    func endpoint(_ i: Int) -> AudioEndpoint?
}

/// One stream through a codec and a DMA or DSP engine.
public struct PCMStream<E: PCMEngine, C: AudioCodec>: AudioDriver {
    public var engine: E
    public var codec: C
    public private(set) var ring: PCMRing?
    public private(set) var running = false
    let buffer: DMABuffer
    var format = AudioFormat(sampleRate: 48000, channels: 2, bitsPerSample: 16)!
    var gain: UInt32 = 32768
    var hardwareGain = false
    var volume: UInt8?

    public init(engine: E, codec: C, buffer: DMABuffer) { self.engine = engine; self.codec = codec; self.buffer = buffer }

    public mutating func configure(_ f: AudioFormat, capture: Bool) -> DriverStatus {
        guard !running else { return .busy }
        let frames = engine.periodFrames(f, capture: capture)
        guard frames > 0, frames <= 1 << 20, f.frameBytes > 0 else { return .invalidArgument }
        let periods = min(8, buffer.cpu.count / (frames * f.frameBytes))
        guard periods >= 2, let b = buffer.slice(0, periods * frames * f.frameBytes),
              let r = PCMRing(b, format: f, periodFrames: frames, capture: capture) else { return .exhausted }
        ring = nil
        var s = codec.configure(f, capture: capture)
        if s == .success { s = engine.prepare(f, capture: capture, ring: b, period: r.period) }
        if s == .success {
            ring = r; format = f
            engine.commit(0)
            applyVolume(capture: capture)
        }
        return s
    }

    /// The codec's gain stage belongs to one direction, so the level is
    /// applied only once that direction is known.
    mutating func applyVolume(capture: Bool) {
        hardwareGain = false
        guard let v = volume else { return }
        hardwareGain = codec.setGain(percent: v, capture: capture) == .success
    }

    public mutating func start() -> DriverStatus {
        guard let r = ring else { return .notReady }
        if running { return .success }
        engine.commit(r.client)
        var s = engine.trigger(true)
        guard s == .success else { return s }
        s = codec.setMuted(false, capture: r.capture)
        if s == .success { running = true } else { _ = engine.trigger(false) }
        return s
    }

    public mutating func stop() -> DriverStatus {
        guard running, let r = ring else { return .success }
        _ = codec.setMuted(true, capture: r.capture)
        let s = engine.trigger(false)
        if s == .success {
            running = false
            ring = PCMRing(r.buffer, format: format, periodFrames: r.period / r.frame, capture: r.capture)
            engine.commit(0)
        }
        return s
    }

    public mutating func write(_ s: UnsafeRawBufferPointer) -> Int {
        if running { ring?.advance(to: engine.position()) }
        let n = ring?.write(s, gain: hardwareGain ? 32768 : gain, format) ?? 0
        if n > 0, let r = ring { engine.commit(r.client) }
        return n
    }

    public mutating func read(into s: UnsafeMutableRawBufferPointer) -> Int {
        if running { ring?.advance(to: engine.position()) }
        let n = ring?.read(into: s) ?? 0
        if n > 0, let r = ring { engine.commit(r.client) }
        if !hardwareGain { AudioGain.apply(gain, to: Bytes.part(s, 0, n), format) }
        return n
    }

    public mutating func setVolume(percent: UInt8) -> DriverStatus {
        volume = min(percent, 100)
        gain = AudioGain.q15(percent: percent)
        if let r = ring { applyVolume(capture: r.capture) }
        return .success
    }
}
