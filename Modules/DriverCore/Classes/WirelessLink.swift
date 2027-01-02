// The boundary between a Wi-Fi chip driver and the software that runs
// association and key exchange for it.

/// Parameters of an association the chip must now carry traffic for.
public struct WirelessAssociation: Equatable {
    public var bssid: UInt64
    public var frequencyMHz: UInt16
    public var associationID: UInt16
    public var beaconInterval: UInt16
    public var capabilities: UInt16
    public var dtimPeriod: UInt8
    /// True when data frames will be encrypted once keys are installed.
    public var protected: Bool
    public var managementProtection: Bool
    /// Highest 802.11 generation both sides support: 4, 5, 6, or 7.
    public var generation: UInt8

    public init(bssid: UInt64, frequencyMHz: UInt16, associationID: UInt16, beaconInterval: UInt16 = 100,
                capabilities: UInt16 = 0, dtimPeriod: UInt8 = 1, protected: Bool = false,
                managementProtection: Bool = false, generation: UInt8 = 4) {
        self.bssid = bssid; self.frequencyMHz = frequencyMHz; self.associationID = associationID
        self.beaconInterval = beaconInterval; self.capabilities = capabilities; self.dtimPeriod = dtimPeriod
        self.protected = protected; self.managementProtection = managementProtection; self.generation = generation
    }
}

public enum WirelessLinkEvent: Equatable {
    case none
    /// A management frame of `length` bytes, without FCS, is in the buffer.
    case management(length: Int, frequencyMHz: UInt16, signalDBm: Int8)
    /// An Ethernet frame is in the buffer. `decrypted` tells whether the
    /// chip decrypted it with an installed key.
    case data(length: Int, decrypted: Bool)
    case scanDone
    case beaconLoss
    case failed
}

/// What a Wi-Fi chip driver supplies when software runs association and the
/// key handshake. The chip encrypts and decrypts with installed keys.
public protocol WirelessLink {
    var address: UInt64 { get }
    mutating func power(_ on: Bool) -> DriverStatus
    mutating func setCountry(_ code: UInt16) -> DriverStatus
    mutating func beginScan() -> DriverStatus
    /// Tunes to the access point and prepares to exchange frames with it.
    /// `beacon` is the complete beacon or probe response.
    mutating func prepareJoin(_ network: WirelessNetwork, beacon: UnsafeRawBufferPointer) -> DriverStatus
    /// Sends a complete management frame without FCS.
    mutating func sendManagement(_ frame: UnsafeRawBufferPointer) -> DriverStatus
    /// `response` is the complete association response.
    mutating func associated(_ a: WirelessAssociation, response: UnsafeRawBufferPointer) -> DriverStatus
    mutating func installKey(index: UInt8, cipher: WirelessCipher, pairwise: Bool, key: UnsafeRawBufferPointer,
                             receiveCounter: UInt64) -> DriverStatus
    /// Opens the port for ordinary traffic.
    mutating func authorize() -> DriverStatus
    mutating func sendData(_ ethernet: UnsafeRawBufferPointer) -> DriverStatus
    mutating func leave() -> DriverStatus
    mutating func nextEvent(into buffer: UnsafeMutableRawBufferPointer) -> WirelessLinkEvent
}
