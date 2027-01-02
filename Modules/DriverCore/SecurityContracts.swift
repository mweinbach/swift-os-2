// MARK: - Processor security features

public struct ProcessorSecurityFeatures: Equatable {
    public var bits: UInt32
    public init(bits: UInt32 = 0) { self.bits = bits }

    public static var randomNumber: ProcessorSecurityFeatures { .init(bits: 1 << 0) }
    public static var aes: ProcessorSecurityFeatures { .init(bits: 1 << 1) }
    public static var sha2: ProcessorSecurityFeatures { .init(bits: 1 << 2) }
    public static var sha3: ProcessorSecurityFeatures { .init(bits: 1 << 3) }
    public static var pointerAuthentication: ProcessorSecurityFeatures { .init(bits: 1 << 4) }
    public static var branchTargetIdentification: ProcessorSecurityFeatures { .init(bits: 1 << 5) }
    public static var memoryTagging: ProcessorSecurityFeatures { .init(bits: 1 << 6) }
    public static var privilegedAccessNever: ProcessorSecurityFeatures { .init(bits: 1 << 7) }
    public static var speculativeStoreBypassSafe: ProcessorSecurityFeatures { .init(bits: 1 << 8) }
    public static var dataIndependentTiming: ProcessorSecurityFeatures { .init(bits: 1 << 9) }

    public func contains(_ other: ProcessorSecurityFeatures) -> Bool {
        bits & other.bits == other.bits
    }

    /// Decodes the AArch64 identification registers.
    public init(
        isar0: UInt64, isar1: UInt64, isar2: UInt64,
        pfr0: UInt64, pfr1: UInt64, mmfr1: UInt64
    ) {
        func field(_ value: UInt64, _ shift: UInt64) -> UInt64 { (value >> shift) & 0xf }
        var found = ProcessorSecurityFeatures()
        func add(_ feature: ProcessorSecurityFeatures, _ present: Bool) {
            if present { found.bits |= feature.bits }
        }
        add(.randomNumber, field(isar0, 60) >= 1)
        add(.aes, field(isar0, 4) >= 1)
        add(.sha2, field(isar0, 12) >= 1)
        add(.sha3, field(isar0, 32) >= 1)
        add(.pointerAuthentication,
            field(isar1, 4) >= 1 || field(isar1, 8) >= 1 || field(isar2, 12) >= 1)
        add(.branchTargetIdentification, field(pfr1, 0) >= 1)
        add(.memoryTagging, field(pfr1, 8) >= 2)
        add(.privilegedAccessNever, field(mmfr1, 20) >= 1)
        add(.speculativeStoreBypassSafe, field(pfr1, 4) >= 2)
        add(.dataIndependentTiming, field(pfr0, 48) >= 1)
        self = found
    }
}

// MARK: - Boot trust

public enum TrustState: UInt8, Equatable {
    case unknown
    case disabled
    case enabled
}

public struct BootTrustReport: Equatable {
    public var secureBoot: TrustState
    public var setupMode: TrustState
    public var measuredBoot: TrustState
    public var debugPolicy: TrustState

    public init(
        secureBoot: TrustState = .unknown,
        setupMode: TrustState = .unknown,
        measuredBoot: TrustState = .unknown,
        debugPolicy: TrustState = .unknown
    ) {
        self.secureBoot = secureBoot
        self.setupMode = setupMode
        self.measuredBoot = measuredBoot
        self.debugPolicy = debugPolicy
    }

    /// True only on positive evidence. Unknown never counts as trusted.
    public var isVerifiedBoot: Bool {
        secureBoot == .enabled && setupMode == .disabled && debugPolicy != .enabled
    }
}

// MARK: - TPM 2.0

public enum TPMInterface: UInt8, Equatable {
    case unknown
    case fifo
    case commandResponseBuffer
    case firmwareSMC
    case acpiStart
    /// Command response buffer with Pluton.
    case pluton
    /// A trusted application reached through object calls.
    case trustedApplication
}

/// Moves one complete TPM 2.0 command and returns the response length.
public protocol TPMTransport {
    var interface: TPMInterface { get }
    mutating func transact(
        command: UnsafeRawBufferPointer,
        response: UnsafeMutableRawBufferPointer
    ) -> Int?
}

public enum TPMResult: Equatable {
    case success(byteCount: Int)
    case rejected(code: UInt32)
    case invalidArgument
    case transportFailure
    case malformedResponse
}

/// Transport-independent TPM 2.0 client for the commands early boot needs.
public struct TPM2Client<Transport: TPMTransport> {
    public static var sha256ByteCount: Int { 32 }
    static var sha256Algorithm: UInt64 { 0x000b }

    public private(set) var transport: Transport
    private let scratch: UnsafeMutableRawBufferPointer

    /// `scratch` must hold at least 256 bytes.
    public init?(transport: Transport, scratch: UnsafeMutableRawBufferPointer) {
        guard scratch.count >= 256 else { return nil }
        self.transport = transport
        self.scratch = scratch
    }

    var commandBuffer: UnsafeMutableRawBufferPointer {
        UnsafeMutableRawBufferPointer(rebasing: scratch[0..<128])
    }

    var responseBuffer: UnsafeMutableRawBufferPointer {
        UnsafeMutableRawBufferPointer(rebasing: scratch[128..<scratch.count])
    }

    func header(tag: UInt64, size: Int, code: UInt64) {
        Bytes.putBE(tag, width: 2, into: commandBuffer, at: 0)
        Bytes.putBE(UInt64(size), width: 4, into: commandBuffer, at: 2)
        Bytes.putBE(code, width: 4, into: commandBuffer, at: 6)
    }

    mutating func execute(size: Int, tag: UInt16) -> TPMResult {
        let command = UnsafeRawBufferPointer(start: scratch.baseAddress, count: size)
        guard let length = transport.transact(command: command, response: responseBuffer) else {
            return .transportFailure
        }
        guard length >= 10, length <= responseBuffer.count else { return .malformedResponse }
        let response = UnsafeRawBufferPointer(start: responseBuffer.baseAddress, count: length)
        guard let responseTag = Bytes.be16(response, 0),
              Bytes.be32(response, 2) == UInt32(length),
              let code = Bytes.be32(response, 6)
        else { return .malformedResponse }
        guard code == 0 else { return .rejected(code: code) }
        guard responseTag == tag else { return .malformedResponse }
        return .success(byteCount: length)
    }

    func response(_ length: Int) -> UnsafeRawBufferPointer {
        UnsafeRawBufferPointer(start: responseBuffer.baseAddress, count: length)
    }

    public mutating func getRandom(into output: UnsafeMutableRawBufferPointer) -> TPMResult {
        guard output.count > 0, output.count <= 64 else { return .invalidArgument }
        header(tag: 0x8001, size: 12, code: 0x17b)
        Bytes.putBE(UInt64(output.count), width: 2, into: commandBuffer, at: 10)
        let result = execute(size: 12, tag: 0x8001)
        guard case .success(let length) = result else { return result }
        defer { Bytes.wipe(responseBuffer) }
        let body = response(length)
        guard let size = Bytes.be16(body, 10), Int(size) <= output.count,
              length == 12 + Int(size),
              let bytes = Bytes.slice(body, at: 12, length: Int(size))
        else { return .malformedResponse }
        Bytes.copy(bytes, into: output)
        return .success(byteCount: Int(size))
    }

    private func selection(_ index: UInt8, at offset: Int) {
        Bytes.putBE(1, width: 4, into: commandBuffer, at: offset)
        Bytes.putBE(Self.sha256Algorithm, width: 2, into: commandBuffer, at: offset + 4)
        commandBuffer[offset + 6] = 3
        commandBuffer[offset + 7] = 0
        commandBuffer[offset + 8] = 0
        commandBuffer[offset + 9] = 0
        commandBuffer[offset + 7 + Int(index / 8)] = 1 << (index % 8)
    }

    public mutating func readPCR(_ index: UInt8, into output: UnsafeMutableRawBufferPointer) -> TPMResult {
        guard index < 24, output.count >= 32 else { return .invalidArgument }
        header(tag: 0x8001, size: 20, code: 0x17e)
        selection(index, at: 10)
        let result = execute(size: 20, tag: 0x8001)
        guard case .success(let length) = result else { return result }
        let body = response(length)
        // updateCounter(4) selection(10) digestCount(4) digestSize(2) digest(32)
        guard length == 62,
              Bytes.be32(body, 14) == 1,
              Bytes.be16(body, 18) == UInt16(Self.sha256Algorithm),
              body[20] == 3,
              body[21 + Int(index / 8)] == 1 << (index % 8),
              Bytes.be32(body, 24) == 1,
              Bytes.be16(body, 28) == 32,
              let digest = Bytes.slice(body, at: 30, length: 32)
        else { return .malformedResponse }
        Bytes.copy(digest, into: output)
        return .success(byteCount: 32)
    }

    public mutating func extendPCR(_ index: UInt8, sha256 digest: UnsafeRawBufferPointer) -> TPMResult {
        guard index < 24, digest.count == 32 else { return .invalidArgument }
        let size = 10 + 4 + 4 + 9 + 4 + 2 + 32
        header(tag: 0x8002, size: size, code: 0x182)
        Bytes.putBE(UInt64(index), width: 4, into: commandBuffer, at: 10)
        Bytes.putBE(9, width: 4, into: commandBuffer, at: 14)
        Bytes.putBE(0x4000_0009, width: 4, into: commandBuffer, at: 18) // TPM_RS_PW
        Bytes.putBE(0, width: 5, into: commandBuffer, at: 22)
        Bytes.putBE(1, width: 4, into: commandBuffer, at: 27)
        Bytes.putBE(Self.sha256Algorithm, width: 2, into: commandBuffer, at: 31)
        Bytes.copy(digest, into: commandBuffer, at: 33)
        let result = execute(size: size, tag: 0x8002)
        guard case .success(let length) = result else { return result }
        guard length >= 14, Bytes.be32(response(length), 10) == 0 else {
            return .malformedResponse
        }
        return .success(byteCount: 0)
    }
}

// MARK: - DMA isolation

public struct IOMMUAccess: Equatable {
    public var bits: UInt8
    public init(bits: UInt8) { self.bits = bits }
    public static var read: IOMMUAccess { IOMMUAccess(bits: 1) }
    public static var write: IOMMUAccess { IOMMUAccess(bits: 2) }
    public static var readWrite: IOMMUAccess { IOMMUAccess(bits: 3) }
}

public enum IOMMUKind: UInt8, Equatable {
    case armSMMUv2
    case armSMMUv3
    case intelVTd
    case amdVi
    case appleDART
    case virtio
    case vendorSpecific
}

/// Backend for SMMU, VT-d, AMD-Vi, and similar translators. A newly created
/// domain maps nothing, and an unattached stream must be blocked.
public protocol IOMMUDriver {
    var kind: IOMMUKind { get }
    var pageSize: UInt64 { get }
    mutating func createDomain() -> UInt32?
    mutating func destroyDomain(_ domain: UInt32) -> DriverStatus
    mutating func attach(stream: UInt32, to domain: UInt32) -> DriverStatus
    mutating func detach(stream: UInt32) -> DriverStatus
    mutating func map(
        domain: UInt32, deviceAddress: UInt64, physicalAddress: UInt64,
        length: UInt64, access: IOMMUAccess
    ) -> DriverStatus
    mutating func unmap(domain: UInt32, deviceAddress: UInt64, length: UInt64) -> DriverStatus
    /// Returns only after the device can no longer use stale translations.
    mutating func invalidate(domain: UInt32) -> DriverStatus
}

public struct IOMMUMapping {
    public var deviceAddress: UInt64
    public var physicalAddress: UInt64
    public var length: UInt64
    public var access: IOMMUAccess
}

/// Per-device DMA domain that validates mappings, tracks them, and enforces
/// a byte budget. If invalidation fails the domain is poisoned and refuses
/// further work, because the device may retain stale access.
public struct DMAIsolationDomain<Driver: IOMMUDriver> {
    public private(set) var driver: Driver
    public let domain: UInt32
    public let stream: UInt32
    public let byteBudget: UInt64
    public private(set) var mappedBytes: UInt64 = 0
    public private(set) var mappingCount = 0
    public private(set) var poisoned = false
    public private(set) var closed = false
    private let mappings: UnsafeMutableBufferPointer<IOMMUMapping>

    public init?(
        driver: Driver,
        stream: UInt32,
        byteBudget: UInt64,
        storage: UnsafeMutableBufferPointer<IOMMUMapping>
    ) {
        var driver = driver
        let page = driver.pageSize
        guard page >= 4096, page & (page - 1) == 0, storage.count > 0,
              let domain = driver.createDomain()
        else { return nil }
        guard driver.attach(stream: stream, to: domain) == .success else {
            _ = driver.destroyDomain(domain)
            return nil
        }
        self.driver = driver
        self.domain = domain
        self.stream = stream
        self.byteBudget = byteBudget
        mappings = storage
    }

    public mutating func map(
        deviceAddress: UInt64, physicalAddress: UInt64, length: UInt64, access: IOMMUAccess
    ) -> DriverStatus {
        guard !poisoned, !closed else { return .denied }
        let mask = driver.pageSize - 1
        let range = MMIORange(base: deviceAddress, length: length)
        guard range.isValid, MMIORange(base: physicalAddress, length: length).isValid,
              (deviceAddress | physicalAddress | length) & mask == 0,
              access.bits != 0, access.bits & ~3 == 0
        else { return .invalidArgument }
        guard mappingCount < mappings.count, length <= byteBudget - mappedBytes else {
            return .exhausted
        }
        var index = 0
        while index < mappingCount {
            let other = MMIORange(base: mappings[index].deviceAddress, length: mappings[index].length)
            if other.overlaps(range) { return .busy }
            index += 1
        }
        let status = driver.map(
            domain: domain, deviceAddress: deviceAddress,
            physicalAddress: physicalAddress, length: length, access: access
        )
        guard status == .success else { return status }
        mappings.baseAddress!.advanced(by: mappingCount).initialize(to: IOMMUMapping(
            deviceAddress: deviceAddress, physicalAddress: physicalAddress,
            length: length, access: access
        ))
        mappingCount += 1
        mappedBytes += length
        return .success
    }

    /// On success the backing memory is safe to reuse.
    public mutating func unmap(deviceAddress: UInt64) -> DriverStatus {
        guard !poisoned, !closed else { return .denied }
        var index = 0
        while index < mappingCount && mappings[index].deviceAddress != deviceAddress {
            index += 1
        }
        guard index < mappingCount else { return .invalidArgument }
        let length = mappings[index].length
        guard driver.unmap(domain: domain, deviceAddress: deviceAddress, length: length) == .success,
              driver.invalidate(domain: domain) == .success
        else {
            poisoned = true
            return .fault
        }
        mappings[index] = mappings[mappingCount - 1]
        mappingCount -= 1
        mappedBytes -= length
        return .success
    }

    public mutating func close() -> DriverStatus {
        guard !closed else { return .notReady }
        while mappingCount > 0 {
            let status = unmap(deviceAddress: mappings[0].deviceAddress)
            guard status == .success else { return status }
        }
        guard !poisoned else { return .denied }
        guard driver.detach(stream: stream) == .success,
              driver.destroyDomain(domain) == .success
        else {
            poisoned = true
            return .fault
        }
        closed = true
        return .success
    }
}

/// Policy deciding whether a device may perform DMA at all.
public enum DMAAdmissionPolicy: UInt8 {
    /// Bring-up mode: unisolated DMA is tolerated.
    case permissive
    /// Hot-pluggable and external devices require an IOMMU.
    case isolateExternal
    case requireIsolation

    public func admits(_ dma: DMARequirements, external: Bool) -> Bool {
        if dma.translation == .none || dma.translation == .iommu { return true }
        switch self {
        case .permissive: return true
        case .isolateExternal: return !external
        case .requireIsolation: return false
        }
    }
}

// MARK: - Secure world and security processors

public enum SecureWorldKind: UInt8, Equatable {
    case qualcommSCM
    case optee
    case armFFA
    case intelManagementEngine
    case amdSecureProcessor
    case microsoftPluton
    case appleSecureEnclave
    case vendorSpecific
}

/// Calls into a trusted execution environment or security coprocessor.
public protocol SecureWorldDriver {
    var kind: SecureWorldKind { get }
    mutating func isServiceAvailable(_ service: UInt32) -> Bool
    mutating func invoke(
        service: UInt32, command: UInt32,
        arguments: (UInt64, UInt64, UInt64, UInt64)
    ) -> FirmwareCallResult
    /// Authenticates and starts a signed firmware image already placed in
    /// the reserved region for `peripheral`.
    mutating func authenticateAndStart(peripheral: UInt32, image: MMIORange) -> DriverStatus
    mutating func stop(peripheral: UInt32) -> DriverStatus
}

/// Qualcomm Secure Channel Manager calls over SMCCC (SIP owner 2).
public struct QualcommSCM<Conduit: FirmwareCallConduitDriver>: SecureWorldDriver {
    static var infoService: UInt32 { 0x06 }
    static var peripheralService: UInt32 { 0x02 }

    private var conduit: Conduit

    public init(conduit: Conduit) { self.conduit = conduit }

    public var kind: SecureWorldKind { .qualcommSCM }

    /// Standard (yielding) SMC64 function identifier in the SIP range.
    static func functionID(service: UInt32, command: UInt32) -> UInt64 {
        0x4200_0000 | UInt64(service & 0xff) << 8 | UInt64(command & 0xff)
    }

    private mutating func smc(
        _ service: UInt32, _ command: UInt32, _ info: UInt64,
        _ a: UInt64, _ b: UInt64 = 0, _ c: UInt64 = 0
    ) -> FirmwareCallResult {
        var result = conduit.call(Self.functionID(service: service, command: command), info, a, b, c)
        var retries = 0
        // Status 1 means the call was interrupted and must be resumed.
        while result.status == 1 && retries < 4096 {
            result = conduit.call(1, info, a, b, c)
            retries += 1
        }
        return result
    }

    /// `service` is the packed identifier `(service << 8) | command`.
    public mutating func isServiceAvailable(_ service: UInt32) -> Bool {
        let result = smc(Self.infoService, 0x01, 1, 0x0200_0000 | UInt64(service & 0xffff))
        return result.status == 0 && result.x1 != 0
    }

    /// `arguments.0` is the SCM argument descriptor; up to three values follow.
    public mutating func invoke(
        service: UInt32, command: UInt32,
        arguments: (UInt64, UInt64, UInt64, UInt64)
    ) -> FirmwareCallResult {
        guard service <= 0xff, command <= 0xff, arguments.0 & 0xf <= 3 else {
            return FirmwareCallResult(UInt64(bitPattern: -2))
        }
        return smc(service, command, arguments.0, arguments.1, arguments.2, arguments.3)
    }

    /// Hands signed image metadata to the secure world before the image is
    /// copied into its reserved region.
    public mutating func initializeImage(peripheral: UInt32, metadataAddress: UInt64) -> DriverStatus {
        // Two arguments; the second is a read/write buffer.
        Self.status(smc(Self.peripheralService, 0x01, 2 | (2 << 6), UInt64(peripheral), metadataAddress))
    }

    public mutating func authenticateAndStart(peripheral: UInt32, image: MMIORange) -> DriverStatus {
        guard image.isValid else { return .invalidArgument }
        let setup = Self.status(
            smc(Self.peripheralService, 0x02, 3, UInt64(peripheral), image.base, image.length)
        )
        guard setup == .success else { return setup }
        return Self.status(smc(Self.peripheralService, 0x05, 1, UInt64(peripheral)))
    }

    public mutating func stop(peripheral: UInt32) -> DriverStatus {
        Self.status(smc(Self.peripheralService, 0x06, 1, UInt64(peripheral)))
    }

    static func status(_ result: FirmwareCallResult) -> DriverStatus {
        switch result.status {
        case 0: return result.x1 == 0 ? .success : .denied
        case -1, -4: return .unsupported
        case -2, -3: return .invalidArgument
        case -12: return .busy
        default: return .fault
        }
    }
}

// MARK: - Cryptographic engines

public enum CryptoAlgorithm: UInt8, Equatable {
    case sha256
    case sha384
    case sha512
    case hmacSHA256
    case aes128GCM
    case aes256GCM
    case aes256XTS
    case chacha20Poly1305
}

/// Keys held inside hardware are referenced by handle and never exported.
public enum CryptoKey {
    case none
    case software(UnsafeRawBufferPointer)
    case hardware(handle: UInt32)
}

public protocol CryptoEngine {
    func supports(_ algorithm: CryptoAlgorithm) -> Bool
    mutating func digest(
        _ algorithm: CryptoAlgorithm, key: CryptoKey,
        input: UnsafeRawBufferPointer, output: UnsafeMutableRawBufferPointer
    ) -> DriverStatus
    /// For encryption `tag` receives the tag; for decryption it is verified
    /// and a mismatch must return `.denied` with `output` cleared.
    mutating func cipher(
        _ algorithm: CryptoAlgorithm, encrypt: Bool, key: CryptoKey,
        nonce: UnsafeRawBufferPointer, associatedData: UnsafeRawBufferPointer,
        input: UnsafeRawBufferPointer, output: UnsafeMutableRawBufferPointer,
        tag: UnsafeMutableRawBufferPointer
    ) -> DriverStatus
}

// MARK: - Device firmware

/// Supplies vendor firmware images by name.
public protocol FirmwareProvider {
    /// Returns the image length after copying it into `buffer`.
    mutating func load(_ name: HardwareName, into buffer: UnsafeMutableRawBufferPointer) -> Int?
}

public protocol FirmwareVerifier {
    mutating func verify(_ name: HardwareName, image: UnsafeRawBufferPointer) -> Bool
}

/// Loads device firmware and releases it only after verification. A rejected
/// image is wiped so no caller can consume it by mistake.
public enum VerifiedFirmwareLoader {
    public static func isSafeName(_ name: HardwareName) -> Bool {
        guard !name.isEmpty, name.byte(at: 0) != 0x2f else { return false }
        var index = 0
        var componentStart = true
        while index < Int(name.count) {
            let c = name.byte(at: index)
            if c == 0x5c || c == 0x3a { return false }
            if componentStart && (c == 0x2e || c == 0x2f) { return false }
            componentStart = c == 0x2f
            index += 1
        }
        return !componentStart
    }

    public static func load<Provider: FirmwareProvider, Verifier: FirmwareVerifier>(
        _ name: HardwareName,
        from provider: inout Provider,
        verifier: inout Verifier,
        into buffer: UnsafeMutableRawBufferPointer
    ) -> (status: DriverStatus, byteCount: Int) {
        guard isSafeName(name) else { return (.invalidArgument, 0) }
        guard let length = provider.load(name, into: buffer) else {
            Bytes.wipe(buffer)
            return (.notReady, 0)
        }
        guard length > 0, length <= buffer.count else {
            Bytes.wipe(buffer)
            return (.fault, 0)
        }
        let image = UnsafeRawBufferPointer(start: buffer.baseAddress, count: length)
        guard verifier.verify(name, image: image) else {
            Bytes.wipe(buffer)
            return (.denied, 0)
        }
        return (.success, length)
    }
}

/// Accepts exactly one image whose SHA-256 digest is pinned at build time.
/// A pinned digest proves integrity against that pin only.
public struct PinnedDigestVerifier<Engine: CryptoEngine> {
    public var name: HardwareName
    private var engine: Engine
    private let expected: (UInt64, UInt64, UInt64, UInt64)

    public init?(name: HardwareName, sha256: UnsafeRawBufferPointer, engine: Engine) {
        guard sha256.count == 32, engine.supports(.sha256) else { return nil }
        var words: (UInt64, UInt64, UInt64, UInt64) = (0, 0, 0, 0)
        withUnsafeMutableBytes(of: &words) { _ = Bytes.copy(sha256, into: $0) }
        self.name = name
        self.engine = engine
        expected = words
    }

    public mutating func verify(_ name: HardwareName, image: UnsafeRawBufferPointer) -> Bool {
        guard name == self.name else { return false }
        var actual: (UInt64, UInt64, UInt64, UInt64) = (0, 0, 0, 0)
        let status = withUnsafeMutableBytes(of: &actual) {
            engine.digest(.sha256, key: .none, input: image, output: $0)
        }
        guard status == .success else { return false }
        return withUnsafeBytes(of: actual) { a in
            withUnsafeBytes(of: expected) { e in Bytes.constantTimeEqual(a, e) }
        }
    }
}

extension PinnedDigestVerifier: FirmwareVerifier {}
