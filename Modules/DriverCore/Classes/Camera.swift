public enum BayerOrder: UInt8 { case rggb, grbg, gbrg, bggr }

public enum ImageFormat: Equatable {
    /// Unpacked Bayer samples in 16-bit containers.
    case bayer(BayerOrder, bits: UInt8)
    /// CSI-2 packed Bayer samples.
    case packedBayer(BayerOrder, bits: UInt8)
    case nv12, yuyv, rgbx8888, gray8

    public var planes: Int { self == .nv12 ? 2 : 1 }

    /// Saturates at `UInt32.max`.
    public func rowBytes(_ width: UInt32) -> UInt32 {
        let w = UInt64(width), n: UInt64
        switch self {
        case .bayer: n = w * 2
        case .packedBayer(_, let b): n = (w * UInt64(b) + 7) / 8
        case .nv12, .gray8: n = w
        case .yuyv: n = w * 2
        case .rgbx8888: n = w * 4
        }
        return UInt32(clamping: n)
    }

    /// Pixels in one indivisible packing group.
    public var pixelGroup: UInt32 {
        if case .packedBayer(_, let b) = self, b == 10 || b == 14 { return 4 }
        return 2
    }

    public var isValid: Bool {
        switch self {
        case .bayer(_, let b): return b >= 8 && b <= 16
        case .packedBayer(_, let b): return b == 8 || b == 10 || b == 12 || b == 14
        default: return true
        }
    }

    /// MIPI CSI-2 data type.
    public var csiType: UInt8? {
        switch self {
        case .packedBayer(_, let b), .bayer(_, let b):
            switch b { case 8: return 0x2a; case 10: return 0x2b; case 12: return 0x2c; case 14: return 0x2d; case 16: return 0x2e; default: return nil }
        case .yuyv: return 0x1e
        default: return nil
        }
    }
}

public struct ImageLayout: Equatable {
    public let format: ImageFormat
    public let width: UInt32
    public let height: UInt32
    public let stride: UInt32

    public init?(_ format: ImageFormat, _ width: UInt32, _ height: UInt32, alignment: UInt32 = 64) {
        guard format.isValid, width >= 2, height >= 2, width <= 16384, height <= 16384,
              (width | height) & 1 == 0, width % format.pixelGroup == 0,
              alignment > 0, alignment <= 4096, alignment & (alignment - 1) == 0 else { return nil }
        self.format = format; self.width = width; self.height = height
        stride = (format.rowBytes(width) + alignment - 1) & ~(alignment - 1)
    }

    /// A layout whose row pitch is imposed by hardware.
    public init?(_ format: ImageFormat, _ width: UInt32, _ height: UInt32, stride: UInt32) {
        guard ImageLayout(format, width, height, alignment: 1) != nil, stride >= format.rowBytes(width), stride <= 1 << 20 else { return nil }
        self.format = format; self.width = width; self.height = height; self.stride = stride
    }

    public var planeBytes: UInt64 { UInt64(stride) * UInt64(height) }
    public var bytes: UInt64 { format.planes == 2 ? planeBytes * 3 / 2 : planeBytes }
}

public enum BayerUnpack {
    /// Expands one row of CSI-2 packed samples to 16-bit samples.
    public static func row(_ src: UnsafeRawBufferPointer, bits: UInt8, pixels: Int, into out: UnsafeMutableBufferPointer<UInt16>) -> Bool {
        guard pixels >= 0, pixels <= out.count, pixels <= 16384, src.count >= (pixels * Int(bits) + 7) / 8 else { return false }
        let group: Int, size: Int
        switch bits {
        case 8: var i = 0; while i < pixels { out[i] = UInt16(src[i]); i += 1 }; return true
        case 10: group = 4; size = 5
        case 12: group = 2; size = 3
        case 14: group = 4; size = 7
        default: return false
        }
        guard pixels % group == 0 else { return false }
        let low = Int(bits) - 8
        var i = 0, o = 0
        while i < pixels {
            var tail: UInt32 = 0, k = 0
            while k < size - group { tail |= UInt32(src[o + group + k]) << UInt32(k * 8); k += 1 }
            k = 0
            while k < group {
                out[i + k] = UInt16(src[o + k]) << UInt16(low) | UInt16(tail & ((1 << UInt32(low)) - 1))
                tail >>= UInt32(low); k += 1
            }
            i += group; o += size
        }
        return true
    }
}

public struct SensorMode: Equatable {
    public var width: UInt32, height: UInt32
    /// Line length in pixel clocks and minimum frame length in lines.
    public var lineLength: UInt32, frameLength: UInt32
    public var pixelClock: UInt64
    public var lanes: UInt8
    public var bits: UInt8
    public var exposureMargin: UInt32

    public init(width: UInt32, height: UInt32, lineLength: UInt32, frameLength: UInt32, pixelClock: UInt64,
                lanes: UInt8, bits: UInt8, exposureMargin: UInt32 = 8) {
        self.width = width; self.height = height; self.lineLength = lineLength; self.frameLength = frameLength
        self.pixelClock = pixelClock; self.lanes = lanes; self.bits = bits; self.exposureMargin = exposureMargin
    }

    public var isValid: Bool {
        width > 0 && height > 0 && lineLength >= width && frameLength >= height && frameLength > exposureMargin
            && frameLength < 1 << 20 && lineLength < 1 << 20 && pixelClock > 0 && pixelClock < 1 << 40 && lanes >= 1 && lanes <= 4
    }
    public var milliFPS: UInt64 { isValid ? pixelClock * 1000 / (UInt64(lineLength) * UInt64(frameLength)) : 0 }
    public var laneBitsPerSecond: UInt64 { isValid ? pixelClock * UInt64(bits) / UInt64(lanes) : 0 }
    public var maxExposure: UInt32 { isValid ? frameLength - exposureMargin : 0 }
    public func lines(microseconds: UInt64) -> UInt32 {
        isValid ? UInt32(min(min(microseconds, 10_000_000) * (pixelClock / 1000) / 1000 / UInt64(lineLength), UInt64(UInt32.max))) : 0
    }
    public func microseconds(lines: UInt32) -> UInt64 {
        guard isValid else { return 0 }
        let t = (UInt64(lines) * UInt64(lineLength)).multipliedFullWidth(by: 1_000_000)
        return t.high < pixelClock ? pixelClock.dividingFullWidth(t).quotient : UInt64.max
    }
}

public struct SensorExposure: Equatable {
    public var lines: UInt32
    /// 256 is unity.
    public var gain: UInt32
    public init(lines: UInt32, gain: UInt32) { self.lines = lines; self.gain = gain }
}

public protocol ImageSensor {
    var order: BayerOrder { get }
    var maxGain: UInt32 { get }
    func mode(_ i: Int) -> SensorMode?
    mutating func configure(_ mode: SensorMode) -> DriverStatus
    mutating func setStreaming(_ on: Bool) -> DriverStatus
    mutating func setExposure(_ e: SensorExposure) -> DriverStatus
}

public struct SensorRegister: Equatable {
    public var address: UInt16, value: UInt16, width: UInt8
    public init(_ a: UInt16, _ v: UInt16, _ w: UInt8 = 1) { address = a; value = v; width = w }
}

/// 16-bit addressed, big-endian registers as used by most image sensors.
public struct SensorBus<Bus: I2CController> {
    public var bus: Bus
    public let address: UInt16
    public init(bus: Bus, address: UInt16) { self.bus = bus; self.address = address }

    public mutating func read(_ reg: UInt16, width: Int = 1) -> UInt32? {
        guard width >= 1, width <= 4 else { return nil }
        var cmd = reg.bigEndian, v: UInt32 = 0
        let s = withUnsafeBytes(of: &cmd) { c in
            withUnsafeMutableBytes(of: &v) { bus.transfer(address: address, write: c, read: Bytes.part($0, 0, width)) }
        }
        return s == .success ? v.byteSwapped >> UInt32((4 - width) * 8) : nil
    }

    public mutating func write(_ r: SensorRegister) -> DriverStatus {
        guard r.width == 1 || r.width == 2 else { return .invalidArgument }
        let word = UInt32(r.address) << 16 | (r.width == 1 ? UInt32(r.value & 0xff) << 8 : UInt32(r.value))
        var cmd = word.bigEndian
        return withUnsafeBytes(of: &cmd) { bus.transfer(address: address, write: Bytes.part($0, 0, 2 + Int(r.width)), read: Bytes.emptyMutable) }
    }

    /// Writes a 1-4 byte big-endian value in one transfer.
    public mutating func write(_ reg: UInt16, _ value: UInt32, width: Int) -> DriverStatus {
        guard width >= 1, width <= 4 else { return .invalidArgument }
        let v = UInt64(value) & ((1 << UInt64(width * 8)) - 1)
        var cmd = (UInt64(reg) << 48 | v << UInt64(48 - width * 8)).bigEndian
        return withUnsafeBytes(of: &cmd) { bus.transfer(address: address, write: Bytes.part($0, 0, 2 + width), read: Bytes.emptyMutable) }
    }

    /// Fills consecutive registers, `burst` bytes per transfer.
    public mutating func fill(_ reg: UInt16, count: Int, with value: UInt8, burst: Int = 8) -> DriverStatus {
        guard count >= 0, count <= 0x10000 - Int(reg), burst >= 1, burst <= 8 else { return .invalidArgument }
        var cmd = (UInt64(0), UInt64(0)), done = 0
        while done < count {
            let n = min(burst, count - done), a = Int(reg) + done
            let s = withUnsafeMutableBytes(of: &cmd) { c -> DriverStatus in
                c[0] = UInt8(a >> 8); c[1] = UInt8(a & 0xff)
                var i = 0
                while i < n { c[2 + i] = value; i += 1 }
                return bus.transfer(address: address, write: Bytes.part(Bytes.frozen(c), 0, 2 + n), read: Bytes.emptyMutable)
            }
            if s != .success { return s }
            done += n
        }
        return .success
    }

    public mutating func write(_ table: UnsafeBufferPointer<SensorRegister>) -> DriverStatus {
        var i = 0
        while i < table.count { let s = write(table[i]); if s != .success { return s }; i += 1 }
        return .success
    }
}

public struct ImageStatistics: Equatable {
    /// Mean levels scaled to 0-1023.
    public var luma: UInt16, red: UInt16, green: UInt16, blue: UInt16
    public init(luma: UInt16, red: UInt16 = 512, green: UInt16 = 512, blue: UInt16 = 512) {
        self.luma = luma; self.red = red; self.green = green; self.blue = blue
    }
}

/// Gains with 1024 as unity.
public struct WhiteBalance: Equatable {
    public var red: UInt16 = 1024, green: UInt16 = 1024, blue: UInt16 = 1024
    public init() {}
    public init(red: UInt16, green: UInt16 = 1024, blue: UInt16) { self.red = red; self.green = green; self.blue = blue }

    /// Grey-world correction, applied gradually.
    public mutating func adapt(_ s: ImageStatistics) {
        guard s.red > 16, s.green > 16, s.blue > 16 else { return }
        func step(_ now: UInt16, _ c: UInt16) -> UInt16 {
            let want = min(max(Int(now) * Int(s.green) / Int(c), 512), 4096)
            return UInt16(Int(now) + (want - Int(now)) / 4)
        }
        red = step(red, s.red); blue = step(blue, s.blue)
    }
}

/// Prefers longer exposure over gain and snaps exposure to mains flicker
/// periods when possible.
public struct AutoExposure {
    public var target: UInt16 = 460
    public var flickerHertz: UInt32 = 0
    public let mode: SensorMode
    public let maxGain: UInt32
    public private(set) var current: SensorExposure

    public init?(mode: SensorMode, maxGain: UInt32) {
        guard mode.isValid, maxGain >= 256, maxGain <= 1 << 20 else { return nil }
        self.mode = mode; self.maxGain = maxGain
        current = SensorExposure(lines: max(1, mode.maxExposure / 2), gain: 256)
    }

    /// Returns a new setting, or nil when the image is close enough.
    public mutating func update(_ s: ImageStatistics) -> SensorExposure? {
        let seen = Int(max(s.luma, 8)), want = Int(target)
        if abs(seen - want) * 16 < want { return nil }
        let ratio = min(max(want * 256 / seen, 128), 512)
        let total = UInt64(current.lines) * UInt64(current.gain) * UInt64((ratio + 256) / 2) / 256
        var lines = UInt32(min(max(total / 256, 1), UInt64(mode.maxExposure)))
        if flickerHertz > 0 {
            let period = mode.lines(microseconds: 1_000_000 / UInt64(flickerHertz))
            if period > 0 && lines >= period {
                // Snap only when gain can make up for the lines given up.
                // Past the limit of a sensor with ample gain, stay snapped.
                let snapped = lines - lines % period, most = UInt64(mode.maxExposure) * UInt64(maxGain)
                if UInt64(snapped) * UInt64(maxGain) * 16 >= min(total, most) * 15 || (total > most && maxGain >= 512) { lines = snapped }
            }
        }
        let gain = UInt32(min(max(total / UInt64(lines), 256), UInt64(maxGain)))
        let next = SensorExposure(lines: lines, gain: gain)
        if next == current { return nil }
        current = next
        return next
    }
}

public struct ISPSettings: Equatable {
    public var blackLevel: UInt16 = 64
    public var balance = WhiteBalance()
    public var denoise: UInt8 = 0
    public var sharpen: UInt8 = 0
    public init() {}
}

public struct CapturedFrame: Equatable {
    public var slot: Int
    public var sequence: UInt64
    public var timestamp: UInt64
    public var statistics: ImageStatistics
    public init(slot: Int, sequence: UInt64, timestamp: UInt64, statistics: ImageStatistics) {
        self.slot = slot; self.sequence = sequence; self.timestamp = timestamp; self.statistics = statistics
    }
}

public protocol ImageSignalProcessor {
    mutating func configure(input: SensorMode, order: BayerOrder, output: ImageLayout) -> DriverStatus
    mutating func apply(_ s: ISPSettings) -> DriverStatus
    mutating func enqueue(slot: Int, _ b: DMABuffer) -> DriverStatus
    mutating func dequeue() -> CapturedFrame?
    mutating func start() -> DriverStatus
    /// On success the hardware no longer touches any buffer.
    mutating func stop() -> DriverStatus
}

/// Sensor plus ISP with a fixed buffer pool. A closed privacy shutter
/// stops the stream and blocks further frames.
public struct CameraPipeline<S: ImageSensor, P: ImageSignalProcessor>: CameraDriver {
    public var sensor: S
    public var isp: P
    public var autoControl = true
    /// Output format used by the next `configure`.
    public var format = ImageFormat.nv12
    public private(set) var settings = ISPSettings()
    public private(set) var running = false
    public private(set) var shutterClosed = false
    public private(set) var dropped = 0
    public private(set) var layout: ImageLayout?
    let buffers: UnsafeBufferPointer<DMABuffer>
    var exposure: AutoExposure?
    var held = BitSet64()
    var last: UInt64?

    public init?(sensor: S, isp: P, buffers: UnsafeBufferPointer<DMABuffer>) {
        guard buffers.count >= 2, buffers.count <= 64 else { return nil }
        self.sensor = sensor; self.isp = isp; self.buffers = buffers
    }

    public mutating func configure(width: UInt32, height: UInt32, framesPerSecond: UInt16) -> DriverStatus {
        guard !running else { return .busy }
        guard let l = ImageLayout(format, width, height) else { return .invalidArgument }
        var i = 0
        while i < buffers.count { if buffers[i].length < l.bytes { return .exhausted }; i += 1 }
        var pick: SensorMode?
        i = 0
        while let m = sensor.mode(i) {
            if m.isValid && m.width >= width && m.height >= height && m.milliFPS + 500 >= UInt64(framesPerSecond) * 1000,
               pick == nil || m.width < pick!.width { pick = m }
            i += 1
        }
        guard let m = pick, let ae = AutoExposure(mode: m, maxGain: sensor.maxGain) else { return .unsupported }
        layout = nil
        var s = sensor.configure(m)
        if s == .success { s = isp.configure(input: m, order: sensor.order, output: l) }
        if s == .success { s = sensor.setExposure(ae.current) }
        if s == .success { s = isp.apply(settings) }
        if s == .success { layout = l; exposure = ae }
        return s
    }

    public mutating func setSettings(_ s: ISPSettings) -> DriverStatus {
        if layout != nil { let r = isp.apply(s); if r != .success { return r } }
        settings = s
        return .success
    }

    /// Mains flicker frequency (100 or 120) for auto exposure; 0 disables it.
    public mutating func setFlicker(hertz: UInt32) { exposure?.flickerHertz = hertz }
    public mutating func setExposureTarget(_ luma: UInt16) { exposure?.target = min(luma, 1023) }

    public mutating func start() -> DriverStatus {
        guard !shutterClosed else { return .denied }
        guard layout != nil else { return .notReady }
        guard !running else { return .success }
        held = BitSet64(); last = nil
        var i = 0
        while i < buffers.count {
            let s = isp.enqueue(slot: i, buffers[i])
            if s != .success { _ = isp.stop(); return s }
            i += 1
        }
        var s = isp.start()
        if s == .success { s = sensor.setStreaming(true) }
        if s == .success { running = true } else { _ = isp.stop() }
        return s
    }

    public mutating func stop() -> DriverStatus {
        guard running else { return .success }
        _ = sensor.setStreaming(false)
        let s = isp.stop()
        if s == .success { running = false; held = BitSet64() }
        return s
    }

    public mutating func setShutter(closed: Bool) {
        shutterClosed = closed
        if closed { _ = stop() }
    }

    /// Lends the next frame until `release`.
    public mutating func acquire() -> (CapturedFrame, DMABuffer)? {
        guard running, !shutterClosed, let f = isp.dequeue() else { return nil }
        guard f.slot >= 0, f.slot < buffers.count, !held.contains(f.slot) else { dropped += 1; return nil }
        held.insert(f.slot)
        if let l = last, f.sequence > l, f.sequence - l > 1 { dropped += Int(min(f.sequence - l - 1, 1000)) }
        last = f.sequence
        if autoControl {
            if let e = exposure?.update(f.statistics) { _ = sensor.setExposure(e) }
            let before = settings.balance
            settings.balance.adapt(f.statistics)
            if settings.balance != before { _ = isp.apply(settings) }
        }
        return (f, buffers[f.slot])
    }

    public mutating func release(_ slot: Int) -> DriverStatus {
        guard held.contains(slot) else { return .invalidArgument }
        held.remove(slot)
        return isp.enqueue(slot: slot, buffers[slot])
    }

    public mutating func dequeueFrame(into out: UnsafeMutableRawBufferPointer) -> Int? {
        guard let l = layout, out.count >= Int(l.bytes), let (f, b) = acquire() else { return nil }
        _ = Bytes.move(Bytes.part(Bytes.frozen(b.cpu), 0, Int(l.bytes)), into: out)
        _ = release(f.slot)
        return Int(l.bytes)
    }
}
