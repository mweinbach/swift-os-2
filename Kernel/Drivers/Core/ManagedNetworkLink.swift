import SwiftOSDriverCore

/// Exposes an existing `NetworkLink` through the driver-core contract.
struct NetworkLinkAdapter<Link: NetworkLink>: NetworkInterfaceDriver {
    var link: Link
    let medium: NetworkMedium

    var hardwareAddress: UInt64 {
        let a = link.macAddress
        return UInt64(a.octet0) << 40 | UInt64(a.octet1) << 32 | UInt64(a.octet2) << 24
            | UInt64(a.octet3) << 16 | UInt64(a.octet4) << 8 | UInt64(a.octet5)
    }
    var mtu: UInt16 { link.mtu }

    var capabilities: NetworkCapabilities {
        NetworkCapabilities(medium: medium, minimumMTU: link.mtu, maximumMTU: link.mtu)
    }

    var carrier: CarrierStatus {
        switch link.linkState {
        case .up: return CarrierStatus(state: .up)
        case .down: return CarrierStatus(state: .down)
        case .faulted: return CarrierStatus(state: .faulted)
        }
    }

    mutating func receive(into buffer: UnsafeMutableRawBufferPointer) -> FrameReceive {
        switch link.pollReceive(into: buffer) {
        case .noPacket: return .empty
        case .received(let count): return .frame(byteCount: count)
        case .outputTooSmall(let required): return .bufferTooSmall(required: required)
        case .malformedFrame: return .malformed
        case .deviceFault: return .fault
        }
    }

    mutating func transmit(_ frame: UnsafeRawBufferPointer) -> DriverStatus {
        switch link.transmit(frame) {
        case .sent: return .success
        case .linkDown: return .notReady
        case .invalidFrame: return .invalidArgument
        case .timedOut: return .timedOut
        case .deviceFault: return .fault
        }
    }
}

/// Lets the IPv4 stack run over any driver-core network interface.
struct InterfaceNetworkLink<Driver: NetworkInterfaceDriver>: NetworkLink {
    var interface: ManagedNetworkInterface<Driver>

    init(_ driver: Driver) {
        interface = ManagedNetworkInterface(driver: driver)
    }

    var statistics: NetworkStatistics { interface.statistics }
    var mtu: UInt16 { interface.mtu }

    var macAddress: MACAddress {
        let a = interface.hardwareAddress
        func octet(_ i: UInt64) -> UInt8 { UInt8(truncatingIfNeeded: a >> (40 - i * 8)) }
        return MACAddress(octet(0), octet(1), octet(2), octet(3), octet(4), octet(5))
    }

    var linkState: NetworkLinkState {
        switch interface.carrier.state {
        case .up: return .up
        case .down, .negotiating: return .down
        case .faulted: return .faulted
        }
    }

    mutating func pollReceive(into output: UnsafeMutableRawBufferPointer) -> NetworkLinkReceiveResult {
        switch interface.receive(into: output) {
        case .empty, .dropped: return .noPacket
        case .frame(let count): return .received(byteCount: count)
        case .malformed: return .malformedFrame
        case .bufferTooSmall(let required): return .outputTooSmall(requiredByteCount: required)
        case .fault: return .deviceFault
        }
    }

    mutating func transmit(_ frame: UnsafeRawBufferPointer) -> NetworkLinkTransmitResult {
        switch interface.transmit(frame) {
        case .success: return .sent
        case .notReady: return .linkDown
        case .invalidArgument: return .invalidFrame
        case .timedOut: return .timedOut
        case .unsupported, .busy, .denied, .exhausted, .fault: return .deviceFault
        }
    }
}
