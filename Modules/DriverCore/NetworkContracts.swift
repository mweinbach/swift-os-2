public enum NetworkMedium: UInt8, Equatable {
    case virtual
    case ethernet
    case wifi
    case cellular
    case usbTether
    case tunnel
}

/// Offloads a network device can perform. A stack may rely only on the
/// offloads the driver reports as enabled.
public struct NetworkOffloads: Equatable {
    public var bits: UInt32
    public init(bits: UInt32 = 0) { self.bits = bits }

    public static var none: NetworkOffloads { NetworkOffloads() }
    public static var transmitChecksum: NetworkOffloads { NetworkOffloads(bits: 1 << 0) }
    public static var receiveChecksum: NetworkOffloads { NetworkOffloads(bits: 1 << 1) }
    public static var tcpSegmentation: NetworkOffloads { NetworkOffloads(bits: 1 << 2) }
    public static var receiveCoalescing: NetworkOffloads { NetworkOffloads(bits: 1 << 3) }
    public static var vlanTagging: NetworkOffloads { NetworkOffloads(bits: 1 << 4) }
    public static var multipleQueues: NetworkOffloads { NetworkOffloads(bits: 1 << 5) }
    public static var wakeOnLAN: NetworkOffloads { NetworkOffloads(bits: 1 << 6) }
    public static var hardwareTimestamp: NetworkOffloads { NetworkOffloads(bits: 1 << 7) }

    public func contains(_ other: NetworkOffloads) -> Bool { bits & other.bits == other.bits }
    public func union(_ other: NetworkOffloads) -> NetworkOffloads {
        NetworkOffloads(bits: bits | other.bits)
    }
    public func intersection(_ other: NetworkOffloads) -> NetworkOffloads {
        NetworkOffloads(bits: bits & other.bits)
    }
}

public struct NetworkCapabilities: Equatable {
    public var medium: NetworkMedium
    public var offloads: NetworkOffloads
    public var minimumMTU: UInt16
    public var maximumMTU: UInt16
    public var queuePairs: UInt16

    public init(
        medium: NetworkMedium,
        offloads: NetworkOffloads = .none,
        minimumMTU: UInt16 = 1280,
        maximumMTU: UInt16 = 1500,
        queuePairs: UInt16 = 1
    ) {
        self.medium = medium
        self.offloads = offloads
        self.minimumMTU = minimumMTU
        self.maximumMTU = maximumMTU
        self.queuePairs = queuePairs
    }
}

public enum CarrierState: UInt8, Equatable {
    case down
    case negotiating
    case up
    case faulted
}

public struct CarrierStatus: Equatable {
    public var state: CarrierState
    /// Zero when unknown.
    public var megabitsPerSecond: UInt32
    public var fullDuplex: Bool

    public init(state: CarrierState, megabitsPerSecond: UInt32 = 0, fullDuplex: Bool = true) {
        self.state = state
        self.megabitsPerSecond = megabitsPerSecond
        self.fullDuplex = fullDuplex
    }
}

public struct NetworkStatistics: Equatable {
    public var receivedFrames: UInt64 = 0
    public var receivedBytes: UInt64 = 0
    public var receiveErrors: UInt64 = 0
    public var transmittedFrames: UInt64 = 0
    public var transmittedBytes: UInt64 = 0
    public var transmitErrors: UInt64 = 0
    public var droppedFrames: UInt64 = 0

    public init() {}
}

public enum FrameReceive: Equatable {
    case empty
    case frame(byteCount: Int)
    /// A filter or policy discarded the frame.
    case dropped
    case malformed
    case bufferTooSmall(required: Int)
    case fault
}

/// Control and data plane of one network interface. Frames are Ethernet II
/// without FCS; Wi-Fi and cellular drivers translate to that framing.
public protocol NetworkInterfaceDriver {
    /// Six address octets packed big-endian in the low 48 bits.
    var hardwareAddress: UInt64 { get }
    var capabilities: NetworkCapabilities { get }
    var carrier: CarrierStatus { get }
    var mtu: UInt16 { get }

    mutating func setMTU(_ mtu: UInt16) -> DriverStatus
    mutating func setEnabledOffloads(_ offloads: NetworkOffloads) -> DriverStatus
    mutating func setPromiscuous(_ enabled: Bool) -> DriverStatus
    mutating func receive(into buffer: UnsafeMutableRawBufferPointer) -> FrameReceive
    /// `.notReady` means the carrier is down.
    mutating func transmit(_ frame: UnsafeRawBufferPointer) -> DriverStatus
}

public extension NetworkInterfaceDriver {
    mutating func setMTU(_ mtu: UInt16) -> DriverStatus {
        mtu == self.mtu ? .success : .unsupported
    }
    mutating func setEnabledOffloads(_ offloads: NetworkOffloads) -> DriverStatus {
        offloads == .none ? .success : .unsupported
    }
    mutating func setPromiscuous(_ enabled: Bool) -> DriverStatus {
        enabled ? .unsupported : .success
    }
}

public enum FrameFilterVerdict: UInt8 {
    case accept
    case drop
}

/// Inspects one frame in place. `direction` is 0 for receive, 1 for transmit.
/// Returns a `FrameFilterVerdict` raw value; unknown values drop the frame.
public typealias FrameFilterHook = @convention(c) (
    UnsafeMutableRawPointer?, UnsafeRawPointer, Int, UInt32
) -> UInt32

public struct FrameFilter {
    public var hook: FrameFilterHook
    public var context: UnsafeMutableRawPointer?

    public init(hook: FrameFilterHook, context: UnsafeMutableRawPointer? = nil) {
        self.hook = hook
        self.context = context
    }

    func accepts(_ frame: UnsafeRawBufferPointer, direction: UInt32) -> Bool {
        guard let base = frame.baseAddress else { return false }
        return hook(context, base, frame.count, direction) == FrameFilterVerdict.accept.rawValue
    }
}

/// Wraps any interface driver with validation, accounting, and an optional
/// frame filter, so those policies are identical for every vendor.
public struct ManagedNetworkInterface<Driver: NetworkInterfaceDriver>: NetworkInterfaceDriver {
    public static var headerByteCount: Int { 14 }

    public private(set) var driver: Driver
    public private(set) var statistics = NetworkStatistics()
    public private(set) var enabledOffloads = NetworkOffloads.none
    public private(set) var administrativelyUp = true
    public var filter: FrameFilter?

    public init(driver: Driver, filter: FrameFilter? = nil) {
        self.driver = driver
        self.filter = filter
    }

    public var hardwareAddress: UInt64 { driver.hardwareAddress }
    public var capabilities: NetworkCapabilities { driver.capabilities }
    public var mtu: UInt16 { driver.mtu }
    public var carrier: CarrierStatus {
        administrativelyUp ? driver.carrier : CarrierStatus(state: .down)
    }

    public mutating func setAdministrativelyUp(_ up: Bool) {
        administrativelyUp = up
    }

    public mutating func setMTU(_ mtu: UInt16) -> DriverStatus {
        let limits = driver.capabilities
        guard mtu >= limits.minimumMTU, mtu <= limits.maximumMTU else {
            return .invalidArgument
        }
        return driver.setMTU(mtu)
    }

    public mutating func setEnabledOffloads(_ offloads: NetworkOffloads) -> DriverStatus {
        guard driver.capabilities.offloads.contains(offloads) else { return .unsupported }
        let status = driver.setEnabledOffloads(offloads)
        if status == .success { enabledOffloads = offloads }
        return status
    }

    public mutating func setPromiscuous(_ enabled: Bool) -> DriverStatus {
        driver.setPromiscuous(enabled)
    }

    public mutating func receive(into buffer: UnsafeMutableRawBufferPointer) -> FrameReceive {
        guard administrativelyUp else { return .empty }
        switch driver.receive(into: buffer) {
        case .empty:
            return .empty
        case .dropped:
            statistics.droppedFrames &+= 1
            return .dropped
        case .malformed:
            statistics.receiveErrors &+= 1
            return .malformed
        case .bufferTooSmall(let required):
            statistics.receiveErrors &+= 1
            return .bufferTooSmall(required: required)
        case .fault:
            statistics.receiveErrors &+= 1
            return .fault
        case .frame(let byteCount):
            guard byteCount >= Self.headerByteCount, byteCount <= buffer.count else {
                statistics.receiveErrors &+= 1
                return .malformed
            }
            let frame = UnsafeRawBufferPointer(start: buffer.baseAddress, count: byteCount)
            if let filter, !filter.accepts(frame, direction: 0) {
                statistics.droppedFrames &+= 1
                return .dropped
            }
            statistics.receivedFrames &+= 1
            statistics.receivedBytes &+= UInt64(byteCount)
            return .frame(byteCount: byteCount)
        }
    }

    public mutating func transmit(_ frame: UnsafeRawBufferPointer) -> DriverStatus {
        guard administrativelyUp else { return .notReady }
        // Allow one 802.1Q tag beyond the MTU.
        guard frame.count >= Self.headerByteCount,
              frame.count <= Self.headerByteCount + Int(driver.mtu) + 4
        else {
            statistics.transmitErrors &+= 1
            return .invalidArgument
        }
        if let filter, !filter.accepts(frame, direction: 1) {
            statistics.droppedFrames &+= 1
            return .denied
        }
        let status = driver.transmit(frame)
        if status == .success {
            statistics.transmittedFrames &+= 1
            statistics.transmittedBytes &+= UInt64(frame.count)
        } else {
            statistics.transmitErrors &+= 1
        }
        return status
    }
}

public struct NetworkInterfaceEntry {
    public var device: DeviceHandle
    public var hardwareAddress: UInt64
    public var medium: NetworkMedium
    public var carrier: CarrierState
    /// Lower metrics are preferred.
    public var metric: UInt16

    public init(
        device: DeviceHandle,
        hardwareAddress: UInt64,
        medium: NetworkMedium,
        carrier: CarrierState,
        metric: UInt16? = nil
    ) {
        self.device = device
        self.hardwareAddress = hardwareAddress
        self.medium = medium
        self.carrier = carrier
        self.metric = metric ?? Self.defaultMetric(for: medium)
    }

    public static func defaultMetric(for medium: NetworkMedium) -> UInt16 {
        switch medium {
        case .ethernet, .virtual: return 100
        case .usbTether: return 200
        case .wifi: return 600
        case .cellular: return 700
        case .tunnel: return 900
        }
    }
}

/// Chooses the default route among several interfaces.
public struct NetworkInterfaceTable {
    private let entries: UnsafeMutableBufferPointer<NetworkInterfaceEntry>
    public private(set) var count = 0

    public init(storage: UnsafeMutableBufferPointer<NetworkInterfaceEntry>) {
        entries = storage
    }

    public mutating func attach(_ entry: NetworkInterfaceEntry) -> DriverStatus {
        // Reject the all-zero address and group addresses.
        guard entry.device.isValid, entry.hardwareAddress != 0,
              entry.hardwareAddress >> 48 == 0,
              (entry.hardwareAddress >> 40) & 1 == 0
        else { return .invalidArgument }
        guard index(of: entry.device) == nil else { return .busy }
        guard count < entries.count else { return .exhausted }
        entries.baseAddress!.advanced(by: count).initialize(to: entry)
        count += 1
        return .success
    }

    public mutating func detach(_ device: DeviceHandle) -> DriverStatus {
        guard var position = index(of: device) else { return .invalidArgument }
        while position + 1 < count {
            entries[position] = entries[position + 1]
            position += 1
        }
        count -= 1
        return .success
    }

    public mutating func updateCarrier(_ device: DeviceHandle, _ carrier: CarrierState) -> DriverStatus {
        guard let position = index(of: device) else { return .invalidArgument }
        entries[position].carrier = carrier
        return .success
    }

    public func entry(at position: Int) -> NetworkInterfaceEntry? {
        position >= 0 && position < count ? entries[position] : nil
    }

    public var defaultRoute: NetworkInterfaceEntry? {
        var best: NetworkInterfaceEntry?
        var position = 0
        while position < count {
            let candidate = entries[position]
            if candidate.carrier == .up && (best == nil || candidate.metric < best!.metric) {
                best = candidate
            }
            position += 1
        }
        return best
    }

    private func index(of device: DeviceHandle) -> Int? {
        var position = 0
        while position < count {
            if entries[position].device == device { return position }
            position += 1
        }
        return nil
    }
}

// MARK: - Wireless

public enum WirelessSecurity: UInt8, Equatable {
    case open
    case enhancedOpen
    case wpa2Personal
    case wpa3Personal
    case enterprise
    /// WEP or WPA1. Reported by scans but never joined.
    case legacy
}

public enum WirelessState: UInt8, Equatable {
    case off
    case idle
    case scanning
    case associating
    case associated
    case faulted
}

/// An 802.11 SSID of up to 32 arbitrary octets.
public struct WirelessSSID: Equatable {
    private var words: (UInt64, UInt64, UInt64, UInt64) = (0, 0, 0, 0)
    public private(set) var count = 0

    public init?(_ bytes: UnsafeRawBufferPointer) {
        guard bytes.count <= 32 else { return nil }
        count = bytes.count
        withUnsafeMutableBytes(of: &words) { _ = Bytes.copy(bytes, into: $0) }
    }

    public func withBytes<R>(_ body: (UnsafeRawBufferPointer) -> R) -> R {
        withUnsafeBytes(of: words) {
            body(UnsafeRawBufferPointer(rebasing: $0[0..<count]))
        }
    }

    public static func == (a: WirelessSSID, b: WirelessSSID) -> Bool {
        a.count == b.count && a.words == b.words
    }
}

public struct WirelessNetwork: Equatable {
    public var ssid: WirelessSSID
    public var bssid: UInt64
    public var frequencyMHz: UInt16
    public var signalDBm: Int8
    public var security: WirelessSecurity

    public init(
        ssid: WirelessSSID,
        bssid: UInt64,
        frequencyMHz: UInt16,
        signalDBm: Int8,
        security: WirelessSecurity
    ) {
        self.ssid = ssid
        self.bssid = bssid
        self.frequencyMHz = frequencyMHz
        self.signalDBm = signalDBm
        self.security = security
    }
}

/// Station-mode control for Wi-Fi. Operations that take air time start
/// asynchronously and complete through `poll`.
public protocol WirelessDriver {
    var state: WirelessState { get }
    mutating func setRadioEnabled(_ enabled: Bool) -> DriverStatus
    /// Two-letter ISO 3166 country code packed big-endian.
    mutating func setRegulatoryDomain(_ country: UInt16) -> DriverStatus
    mutating func startScan() -> DriverStatus
    mutating func scanResult(at index: Int) -> WirelessNetwork?
    /// `credential` is borrowed for the call only.
    mutating func associate(
        with network: WirelessNetwork,
        credential: UnsafeRawBufferPointer
    ) -> DriverStatus
    mutating func disassociate() -> DriverStatus
    mutating func poll()
}

public enum WirelessJoinPolicy {
    /// Validates a join request before it reaches any driver.
    public static func validate(
        security: WirelessSecurity,
        credential: UnsafeRawBufferPointer,
        allowOpen: Bool
    ) -> DriverStatus {
        switch security {
        case .legacy:
            return .denied
        case .open, .enhancedOpen:
            guard credential.count == 0 else { return .invalidArgument }
            return allowOpen || security == .enhancedOpen ? .success : .denied
        case .wpa2Personal:
            if credential.count == 64 {
                var index = 0
                while index < 64 {
                    let c = Bytes.fold(credential[index])
                    guard (c >= 48 && c <= 57) || (c >= 97 && c <= 102) else {
                        return .invalidArgument
                    }
                    index += 1
                }
                return .success
            }
            return credential.count >= 8 && credential.count <= 63 ? .success : .invalidArgument
        case .wpa3Personal:
            return credential.count >= 1 && credential.count <= 128 ? .success : .invalidArgument
        case .enterprise:
            return credential.count > 0 ? .success : .invalidArgument
        }
    }
}

// MARK: - Cellular

public enum CellularState: UInt8, Equatable {
    case off
    case simMissing
    case simLocked
    case searching
    case registered
    case connected
    case faulted
}

public protocol CellularDriver {
    var state: CellularState { get }
    var signalDBm: Int8? { get }
    mutating func setRadioEnabled(_ enabled: Bool) -> DriverStatus
    mutating func unlockSIM(pin: UnsafeRawBufferPointer) -> DriverStatus
    mutating func connect(accessPointName: UnsafeRawBufferPointer) -> DriverStatus
    mutating func disconnect() -> DriverStatus
}
