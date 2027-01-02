// Station management over a `WirelessLink`: scanning, authentication,
// association, key exchange, and the gate in front of ordinary traffic.

public enum WirelessMLMEState: UInt8 {
    case off, idle, authenticating, associating, handshaking, connected, faulted
}

public enum WirelessMLMEProblem: UInt8 {
    case none, unknownNetwork, securityMismatch, noCommonSecurity, noRandom, linkFailed
    case authRejected, authTimeout, assocRejected, assocTimeout, badResponse
    case handshakeFailed, handshakeTimeout, peerLeft, beaconLoss, peerGone
}

public struct WirelessMLMEDiagnostics {
    public var problem = WirelessMLMEProblem.none
    /// The state in which `problem` arose.
    public var failedIn = WirelessMLMEState.off
    /// The access point's status code for a rejection, or its reason code.
    public var code: UInt16 = 0
    public var linkStatus = DriverStatus.success
    public var handshake = WPAProblem.none
    public var selection: WPASelection?
    public var retries = 0
    public var groupRekeys = 0
    public var droppedEAPOL = 0
    public var droppedUnprotected = 0
    public var droppedGated = 0
    public var droppedManagement = 0
    public var droppedOverflow = 0
    public init() {}
}

/// Runs association and WPA for a chip driver. Copies share one state, so
/// the same value serves `WirelessStation` and the network stack.
///
/// Conventions where `WirelessLink` is silent: protected unicast management
/// frames travel with the Protected bit set and a clear body, and a CCMP
/// header and MIC left around a received body are skipped. The chip adds
/// its own HT, VHT, and HE elements to association requests unless they
/// are registered with `setCapabilityElements`.
public struct WirelessMLME<Link: WirelessLink, Clock: DriverClock, Random: RandomSource>: WirelessRadio, NetworkInterfaceDriver {
    let core: UnsafeMutablePointer<WirelessMLMECore<Link, Clock, Random>>

    /// Bytes of arena storage needed for the given capacities.
    public static func storageNeeded(beacons: Int = 48, receiveSlots: Int = 16) -> Int {
        MemoryLayout<WirelessMLMECore<Link, Clock, Random>>.stride + 256 + 3 * WirelessMLMELimits.frame
            + max(beacons, 0) * (WirelessMLMELimits.beacon + MemoryLayout<WirelessMLMEBeacon>.stride + 16)
            + max(receiveSlots, 0) * (WirelessMLMELimits.frame + 8) + 1024
    }

    public init?(link: Link, clock: Clock, random: Random, arena: inout StorageArena,
                 beacons: Int = 48, receiveSlots: Int = 16) {
        guard beacons > 0, beacons <= 1024, receiveSlots > 0, receiveSlots <= 1024 else { return nil }
        let table = arena.table(WirelessMLMEBeacon.self, beacons)
        let store = arena.bytes(beacons * WirelessMLMELimits.beacon)
        let events = arena.table(WirelessRadioEvent.self, 8)
        let lengths = arena.table(Int.self, receiveSlots)
        let slots = arena.bytes(receiveSlots * WirelessMLMELimits.frame)
        let rx = arena.bytes(WirelessMLMELimits.frame), tx = arena.bytes(WirelessMLMELimits.frame)
        let extra = arena.bytes(WirelessMLMELimits.frame)
        guard !arena.exhausted else { return nil }
        var i = 0
        while i < beacons { table.baseAddress!.advanced(by: i).initialize(to: WirelessMLMEBeacon()); i += 1 }
        lengths.initialize(repeating: 0)
        guard let c = arena.place(WirelessMLMECore(link: link, clock: clock, random: random, beacons: table, store: store,
                                                   events: FixedQueue(events), lengths: lengths, slots: slots,
                                                   rx: rx, tx: tx, extra: extra)) else { return nil }
        core = c
    }

    public var link: Link {
        get { core.pointee.link }
        nonmutating set { core.pointee.link = newValue }
    }
    public var state: WirelessMLMEState { core.pointee.state }
    public var diagnostics: WirelessMLMEDiagnostics { core.pointee.diag }
    public var association: WirelessAssociation? { core.pointee.association }

    /// Elements, such as HT and HE capabilities, to include in association
    /// requests on one band. At most 512 bytes.
    public func setCapabilityElements(_ band: WirelessBand, _ elements: UnsafeRawBufferPointer) -> DriverStatus {
        guard elements.count <= 512, IEEE80211.elements(elements, { _, _ in }) else { return .invalidArgument }
        let i = Int(band.rawValue)
        Bytes.copy(elements, into: core.pointee.extra, at: 1024 + i * 512)
        core.pointee.extraLength[i] = elements.count
        return .success
    }

    /// Services the link and timers without consuming events.
    public func poll() { core.pointee.pump() }

    public func describe(_ w: inout TextWriter) {
        let d = core.pointee.diag
        w.text("mlme"); w.kv("state", Int(core.pointee.state.rawValue)); w.kv("problem", Int(d.problem.rawValue))
        w.kv("in", Int(d.failedIn.rawValue)); w.kv("code", Int(d.code)); w.kv("link", d.linkStatus.label)
        w.kv("handshake", Int(d.handshake.rawValue)); w.kv("akm", Int(d.selection?.akm.rawValue ?? 0))
        w.kv("retries", d.retries); w.kv("rekeys", d.groupRekeys); w.kv("eapol-drop", d.droppedEAPOL)
        w.kv("clear-drop", d.droppedUnprotected); w.kv("gated", d.droppedGated)
        w.kv("mgmt-drop", d.droppedManagement); w.kv("overflow", d.droppedOverflow)
        w.byte(10)
    }

    // MARK: WirelessRadio

    public mutating func power(_ on: Bool) -> DriverStatus { core.pointee.power(on) }
    public mutating func setCountry(_ code: UInt16) -> DriverStatus {
        core.pointee.isOn ? core.pointee.link.setCountry(code) : .notReady
    }
    public mutating func beginScan() -> DriverStatus { core.pointee.beginScan() }
    public mutating func beginJoin(_ n: WirelessNetwork, credential: UnsafeRawBufferPointer) -> DriverStatus {
        core.pointee.beginJoin(n, credential)
    }
    public mutating func leave() -> DriverStatus { core.pointee.leave() }
    /// Keys belong to the built-in handshake.
    public mutating func installKey(index: UInt8, cipher: WirelessCipher, pairwise: Bool, key: UnsafeRawBufferPointer) -> DriverStatus {
        .unsupported
    }
    public mutating func nextEvent() -> WirelessRadioEvent { core.pointee.nextEvent() }

    // MARK: NetworkInterfaceDriver

    public var hardwareAddress: UInt64 { core.pointee.link.address }
    public var capabilities: NetworkCapabilities { NetworkCapabilities(medium: .wifi, minimumMTU: 1500) }
    public var mtu: UInt16 { 1500 }
    public var carrier: CarrierStatus {
        switch core.pointee.state {
        case .connected: return CarrierStatus(state: .up, fullDuplex: false)
        case .authenticating, .associating, .handshaking: return CarrierStatus(state: .negotiating, fullDuplex: false)
        case .faulted: return CarrierStatus(state: .faulted, fullDuplex: false)
        case .off, .idle: return CarrierStatus(state: .down, fullDuplex: false)
        }
    }
    public mutating func receive(into buffer: UnsafeMutableRawBufferPointer) -> FrameReceive { core.pointee.receive(buffer) }
    public mutating func transmit(_ frame: UnsafeRawBufferPointer) -> DriverStatus { core.pointee.transmit(frame) }
}
