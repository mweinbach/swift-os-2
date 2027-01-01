public enum EntropySourceKind: UInt8, Equatable {
    /// A dedicated hardware TRNG.
    case hardware
    /// A CPU instruction such as FEAT_RNG.
    case processor
    /// A firmware service such as SMCCC TRNG or EFI_RNG_PROTOCOL.
    case firmware
    /// A hypervisor-provided device.
    case paravirtual
}

public enum EntropyRead: Equatable {
    case filled(byteCount: Int)
    case unavailable
    case fault
}

public protocol EntropySource {
    var kind: EntropySourceKind { get }
    /// Estimated entropy in bits per output byte, 1...8.
    var entropyBitsPerByte: UInt8 { get }
    mutating func read(into buffer: UnsafeMutableRawBufferPointer) -> EntropyRead
}

public extension EntropySource {
    var entropyBitsPerByte: UInt8 { 8 }
}

/// Continuous health tests in the style of NIST SP 800-90B section 4.4,
/// applied to byte samples. A failed source stays failed.
public struct EntropyHealthMonitor {
    /// Repetition count cutoff for 8-bit samples at a 2^-20 false-positive rate.
    static var repetitionCutoff: Int { 4 }
    static var windowSize: Int { 512 }
    /// Conservative adaptive proportion cutoff for a 512-sample window.
    static var proportionCutoff: Int { 62 }

    private var previous: UInt8 = 0
    private var run = 0
    private var windowSample: UInt8 = 0
    private var windowPosition = 0
    private var windowMatches = 0
    public private(set) var healthy = true

    public init() {}

    public mutating func observe(_ bytes: UnsafeRawBufferPointer) -> Bool {
        guard healthy else { return false }
        var index = 0
        while index < bytes.count {
            let sample = bytes[index]
            if run > 0 && sample == previous {
                run += 1
                if run >= Self.repetitionCutoff {
                    healthy = false
                    return false
                }
            } else {
                previous = sample
                run = 1
            }
            if windowPosition == 0 {
                windowSample = sample
                windowMatches = 1
            } else if sample == windowSample {
                windowMatches += 1
                if windowMatches >= Self.proportionCutoff {
                    healthy = false
                    return false
                }
            }
            windowPosition = (windowPosition + 1) % Self.windowSize
            index += 1
        }
        return true
    }
}

/// RFC 8439 ChaCha20 block function.
public enum ChaCha20 {
    public typealias Block = (
        UInt32, UInt32, UInt32, UInt32, UInt32, UInt32, UInt32, UInt32,
        UInt32, UInt32, UInt32, UInt32, UInt32, UInt32, UInt32, UInt32
    )
    public typealias Key = (UInt32, UInt32, UInt32, UInt32, UInt32, UInt32, UInt32, UInt32)

    @inline(__always)
    private static func rotate(_ value: UInt32, _ count: UInt32) -> UInt32 {
        (value << count) | (value >> (32 - count))
    }

    @inline(__always)
    private static func quarter(
        _ a: inout UInt32, _ b: inout UInt32, _ c: inout UInt32, _ d: inout UInt32
    ) {
        a = a &+ b; d = rotate(d ^ a, 16)
        c = c &+ d; b = rotate(b ^ c, 12)
        a = a &+ b; d = rotate(d ^ a, 8)
        c = c &+ d; b = rotate(b ^ c, 7)
    }

    public static func block(
        key k: Key,
        counter: UInt32,
        nonce: (UInt32, UInt32, UInt32)
    ) -> Block {
        let c0: UInt32 = 0x6170_7865, c1: UInt32 = 0x3320_646e
        let c2: UInt32 = 0x7962_2d32, c3: UInt32 = 0x6b20_6574
        var x: Block = (
            c0, c1, c2, c3, k.0, k.1, k.2, k.3,
            k.4, k.5, k.6, k.7, counter, nonce.0, nonce.1, nonce.2
        )
        var round = 0
        while round < 10 {
            quarter(&x.0, &x.4, &x.8, &x.12)
            quarter(&x.1, &x.5, &x.9, &x.13)
            quarter(&x.2, &x.6, &x.10, &x.14)
            quarter(&x.3, &x.7, &x.11, &x.15)
            quarter(&x.0, &x.5, &x.10, &x.15)
            quarter(&x.1, &x.6, &x.11, &x.12)
            quarter(&x.2, &x.7, &x.8, &x.13)
            quarter(&x.3, &x.4, &x.9, &x.14)
            round += 1
        }
        return (
            x.0 &+ c0, x.1 &+ c1, x.2 &+ c2, x.3 &+ c3,
            x.4 &+ k.0, x.5 &+ k.1, x.6 &+ k.2, x.7 &+ k.3,
            x.8 &+ k.4, x.9 &+ k.5, x.10 &+ k.6, x.11 &+ k.7,
            x.12 &+ counter, x.13 &+ nonce.0, x.14 &+ nonce.1, x.15 &+ nonce.2
        )
    }
}

/// ChaCha20 generator with fast key erasure. Each request replaces the key
/// with the first half of block zero, so earlier output cannot be recovered
/// from later state. Output is refused until 256 bits of health-checked
/// entropy have been credited.
public struct SecureRandomGenerator {
    public static var requiredSeedBits: Int { 256 }
    /// Output allowed between reseeds.
    public static var reseedInterval: Int { 1 << 20 }

    private var key: ChaCha20.Key = (0, 0, 0, 0, 0, 0, 0, 0)
    public private(set) var creditedBits = 0
    public private(set) var generatedSinceSeed = 0
    public private(set) var sourceCount = 0

    public init() {}

    public var isSeeded: Bool { creditedBits >= Self.requiredSeedBits }
    public var needsReseed: Bool { generatedSinceSeed >= Self.reseedInterval }

    private mutating func mix(_ input: UnsafeRawBufferPointer) {
        var offset = 0
        while offset < input.count {
            withUnsafeMutableBytes(of: &key) { keyBytes in
                var index = 0
                while index < 32 && offset + index < input.count {
                    keyBytes[index] ^= input[offset + index]
                    index += 1
                }
            }
            rekey(nonce: UInt32(truncatingIfNeeded: offset))
            offset += 32
        }
    }

    @discardableResult
    private mutating func rekey(nonce: UInt32) -> (UInt32, UInt32, UInt32, UInt32, UInt32, UInt32, UInt32, UInt32) {
        let b = ChaCha20.block(key: key, counter: 0, nonce: (nonce, 0x5357_524e, 0))
        key = (b.0, b.1, b.2, b.3,
               b.4, b.5, b.6, b.7)
        return (b.8, b.9, b.10, b.11, b.12, b.13, b.14, b.15)
    }

    /// Mixes in data without crediting it, for personalization or weak inputs.
    public mutating func stir(_ input: UnsafeRawBufferPointer) {
        mix(input)
    }

    /// Draws `byteCount` bytes from a source through `scratch`. Nothing is
    /// credited unless the whole draw succeeds and passes health checks.
    public mutating func seed<Source: EntropySource>(
        from source: inout Source,
        health: inout EntropyHealthMonitor,
        scratch: UnsafeMutableRawBufferPointer,
        byteCount: Int = 64
    ) -> DriverStatus {
        let quality = Int(source.entropyBitsPerByte)
        guard byteCount > 0, byteCount <= scratch.count, quality >= 1, quality <= 8 else {
            return .invalidArgument
        }
        guard health.healthy else { return .fault }
        let target = UnsafeMutableRawBufferPointer(rebasing: scratch[0..<byteCount])
        defer { Bytes.wipe(target) }

        var filled = 0
        var emptyReads = 0
        while filled < byteCount {
            let window = UnsafeMutableRawBufferPointer(rebasing: target[filled..<byteCount])
            switch source.read(into: window) {
            case .filled(let produced):
                guard produced >= 0, produced <= window.count else { return .fault }
                if produced == 0 {
                    emptyReads += 1
                    if emptyReads > 16 { return .timedOut }
                }
                filled += produced
            case .unavailable:
                return .notReady
            case .fault:
                return .fault
            }
        }
        let sample = UnsafeRawBufferPointer(target)
        guard health.observe(sample) else { return .fault }
        mix(sample)
        creditedBits = min(creditedBits + byteCount * quality, 1 << 16)
        generatedSinceSeed = 0
        sourceCount += 1
        return .success
    }

    public mutating func fill(_ output: UnsafeMutableRawBufferPointer) -> DriverStatus {
        guard isSeeded, !needsReseed else { return .notReady }
        guard output.count <= Self.reseedInterval else { return .invalidArgument }
        guard output.count > 0 else { return .success }

        let working = key
        let first = rekey(nonce: 0x4f55_5450)
        var offset = emit(first, into: output, at: 0)
        var counter: UInt32 = 1
        while offset < output.count {
            let b = ChaCha20.block(key: working, counter: counter, nonce: (0x4f55_5450, 0x5357_524e, 0))
            offset = emit((b.0, b.1, b.2, b.3, b.4, b.5, b.6, b.7), into: output, at: offset)
            offset = emit((b.8, b.9, b.10, b.11, b.12, b.13, b.14, b.15), into: output, at: offset)
            counter += 1
        }
        generatedSinceSeed += output.count
        return .success
    }

    public mutating func nextUInt64() -> UInt64? {
        var value: UInt64 = 0
        let status = withUnsafeMutableBytes(of: &value) { fill($0) }
        return status == .success ? value : nil
    }

    private func emit(
        _ words: ChaCha20.Key,
        into output: UnsafeMutableRawBufferPointer,
        at offset: Int
    ) -> Int {
        withUnsafeBytes(of: words) { bytes in
            let length = min(32, output.count - offset)
            var index = 0
            while index < length {
                output[offset + index] = bytes[index]
                index += 1
            }
            return offset + length
        }
    }
}

// MARK: - Firmware calls

public struct FirmwareCallResult: Equatable {
    public var x0: UInt64
    public var x1: UInt64
    public var x2: UInt64
    public var x3: UInt64

    public init(_ x0: UInt64, _ x1: UInt64 = 0, _ x2: UInt64 = 0, _ x3: UInt64 = 0) {
        self.x0 = x0
        self.x1 = x1
        self.x2 = x2
        self.x3 = x3
    }

    /// SMCCC status codes are 32-bit signed values.
    public var status: Int32 { Int32(truncatingIfNeeded: x0) }
}

/// An SMCCC-style conduit (SMC or HVC).
public protocol FirmwareCallConduitDriver {
    mutating func call(_ function: UInt64, _ a1: UInt64, _ a2: UInt64, _ a3: UInt64) -> FirmwareCallResult
    /// Variant for services that pass a fourth argument in x4.
    mutating func call(_ function: UInt64, _ a1: UInt64, _ a2: UInt64, _ a3: UInt64, _ a4: UInt64) -> FirmwareCallResult
}

public extension FirmwareCallConduitDriver {
    mutating func call(_ function: UInt64, _ a1: UInt64, _ a2: UInt64, _ a3: UInt64, _ a4: UInt64) -> FirmwareCallResult {
        a4 == 0 ? call(function, a1, a2, a3) : FirmwareCallResult(UInt64.max)
    }
}

/// Arm SMCCC True Random Number Generator interface (DEN0098).
public struct SMCCCTRNG<Conduit: FirmwareCallConduitDriver>: EntropySource {
    static var versionFunction: UInt64 { 0x8400_0050 }
    static var featuresFunction: UInt64 { 0x8400_0051 }
    static var randomFunction: UInt64 { 0xc400_0053 }

    private var conduit: Conduit
    public let version: UInt32

    public init?(conduit: Conduit) {
        var conduit = conduit
        let version = conduit.call(Self.versionFunction, 0, 0, 0)
        guard version.status >= 0, (version.x0 >> 16) & 0x7fff >= 1 else { return nil }
        guard conduit.call(Self.featuresFunction, Self.randomFunction, 0, 0).status == 0 else {
            return nil
        }
        self.conduit = conduit
        self.version = UInt32(truncatingIfNeeded: version.x0)
    }

    public var kind: EntropySourceKind { .firmware }

    public mutating func read(into buffer: UnsafeMutableRawBufferPointer) -> EntropyRead {
        var offset = 0
        while offset < buffer.count {
            let chunk = min(24, buffer.count - offset)
            let result = conduit.call(Self.randomFunction, UInt64(chunk * 8), 0, 0)
            switch result.status {
            case 0: break
            case -3: return .filled(byteCount: offset)
            default: return .fault
            }
            // Entropy is right-aligned in the 192-bit value x1:x2:x3.
            var index = 0
            while index < chunk {
                let word = index < 8 ? result.x3 : (index < 16 ? result.x2 : result.x1)
                buffer[offset + index] = UInt8(truncatingIfNeeded: word >> UInt64((index % 8) * 8))
                index += 1
            }
            offset += chunk
        }
        return .filled(byteCount: offset)
    }
}
