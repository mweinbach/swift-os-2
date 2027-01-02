import SwiftOSDriverCore

/// The kernel's IPv4 stack on one driver-core interface.
struct BringUpNetwork<Driver: NetworkInterfaceDriver> {
    var service: PollingNetworkService<InterfaceNetworkLink<Driver>>
    var resolver: PollingDNSService
    var lease: DHCPv4Lease?
    var discovers = 0, requests = 0, rejected = 0, malformed = 0, answered = 0, sendErrors = 0
    var rejection: StaticString = "none"
    var down = false

    var echoID: UInt16 = 0, echoSequence: UInt16 = 0
    var echoTarget = IPv4Address.unspecified
    var echoBack: UInt64?

    var lookup: IPv4Address?
    var lookupError: StaticString?

    var configuration: IPv4NetworkConfiguration? { service.networkConfiguration }

    /// Handles what has arrived, up to a bound.
    mutating func poll() {
        var budget = 32
        while budget > 0 {
            budget -= 1
            let t = AArch64.counterValue
            let e = service.poll(nowTicks: t)
            switch e {
            case .idle: budget = 0
            case .linkDown, .deviceFault: down = true; return
            case .dhcpDiscoverSent: discovers += 1
            case .dhcpRequestSent: requests += 1
            case .dhcpConfigured(let l): lease = l
            case .dhcpRejected(let r):
                // Replies meant for other machines are ordinary noise.
                switch r {
                case .transactionMismatch, .clientHardwareAddressMismatch: break
                default: rejected += 1; rejection = Self.label(r)
                }
            case .malformedLinkFrame, .malformedProtocolPacket: malformed += 1
            case .icmpEchoReplySent: answered += 1
            case .transmitFailed: sendErrors += 1
            case .icmpEchoReplyReceived(let from, let id, let n):
                if from == echoTarget && id == echoID && n == echoSequence && echoBack == nil { echoBack = t }
            case .udpDatagram:
                switch resolver.receive(e, configuration: service.networkConfiguration, nowTicks: t) {
                case .resolved(let r): lookup = r.address
                case .rejected(let r): lookupError = Self.label(r)
                case .timedOut: lookupError = "timeout"
                case .networkUnavailable: lookupError = "no-network"
                case .ignored: break
                }
            default: break
            }
        }
        guard resolver.phase == .querying else { return }
        switch resolver.poll(using: &service, nowTicks: AArch64.counterValue) {
        case .idle, .sent, .arpRequestSent, .awaitingARP: break
        case .transmitFailed: sendErrors += 1
        case .timedOut: if lookupError == nil { lookupError = "timeout" }
        case .networkUnavailable: lookupError = "no-network"
        case .noRoute: lookupError = "no-route"
        case .queryRejected: lookupError = "bad-query"
        }
    }

    static func label(_ r: DHCPv4ReceiveRejection) -> StaticString {
        switch r {
        case .malformedOptions: "options"
        case .missingMessageType, .unexpectedMessageType: "type"
        case .invalidOfferedAddress, .acknowledgedAddressMismatch: "address"
        case .missingServerIdentifier, .invalidServerIdentifier, .serverIdentifierMismatch: "server"
        case .invalidRelayAgent, .relayAgentMismatch: "relay"
        case .serverSourceMismatch: "source"
        case .invalidReplyDestination: "destination"
        case .invalidSubnetMask: "mask"
        case .invalidRouter: "router"
        case .invalidLeaseDuration, .invalidLeaseTimers: "lease"
        default: "header"
        }
    }

    static func label(_ r: DNSResponseRejection) -> StaticString {
        switch r {
        case .responseError(3): "no-such-name"
        case .responseError: "server-error"
        case .noMatchingAddress: "no-address"
        case .truncatedResponse: "truncated"
        case .tooManyResourceRecords: "too-many"
        default: "bad-reply"
        }
    }

    static func parse(_ b: UnsafeRawBufferPointer) -> IPv4Address? {
        var v: UInt32 = 0, part = 0, digits = 0, parts = 0, i = 0
        while i <= b.count {
            let c = i < b.count ? b[i] : 46
            i += 1
            if c >= 48 && c <= 57 {
                part = part * 10 + Int(c - 48); digits += 1
                if part > 255 || digits > 3 { return nil }
            } else if c == 46 && digits > 0 && parts < 4 {
                v = v << 8 | UInt32(part); parts += 1; part = 0; digits = 0
            } else { return nil }
        }
        return parts == 4 ? IPv4Address(rawValue: v) : nil
    }

    static func write(_ key: StaticString, _ a: IPv4Address?, _ w: inout TextWriter) {
        guard let a else { return }
        w.byte(32); w.text(key); w.byte(61); DHCPProbe.write(a.rawValue, &w)
    }
}

extension BringUpDrivers {
    func entropy() -> UInt64 { core.s.pointee.random.nextUInt64() ?? AArch64.counterValue }

    /// Takes a DHCP lease, then checks that the router, a name server, and
    /// a host beyond the router answer.
    func startNetwork<Driver: NetworkInterfaceDriver>(_ driver: Driver) -> UnsafeMutablePointer<BringUpNetwork<Driver>>? {
        typealias Net = BringUpNetwork<Driver>
        let hz = AArch64.counterFrequency, seed = entropy()
        let rx = bytes(4096), tx = bytes(4096)
        // Real servers can take longer than the first retry the QEMU path uses.
        let timing = IPv4PollingStackTiming(arpEntryLifetimeTicks: hz * 300, arpProbeIntervalTicks: hz / 2,
                                            dhcpRetryPolicy: DHCPv4RetryPolicy(initialRetryTicks: hz, maximumRetryTicks: hz * 4),
                                            counterFrequency: hz)
        let resolver = PollingDNSService(retryPolicy: DNSRetryPolicy(initialRetryTicks: hz, maximumRetryTicks: hz * 2,
                                                                     queryTimeoutTicks: hz * 6, maximumAttempts: 4),
                                         initialSourcePort: 49152 + UInt16(seed & 0x3fff),
                                         initialTransactionIdentifier: UInt16(truncatingIfNeeded: seed >> 16))
        guard rx.count == 4096, tx.count == 4096,
              let s = PollingNetworkService(link: InterfaceNetworkLink(driver),
                                            receiveScratchAddress: UInt64(UInt(bitPattern: rx.baseAddress)),
                                            transmitScratchAddress: UInt64(UInt(bitPattern: tx.baseAddress)),
                                            scratchByteCount: 4096, dhcpTransactionIdentifier: UInt32(truncatingIfNeeded: seed >> 32),
                                            timing: timing, startAtTicks: AArch64.counterValue),
              let n = place(Net(service: s, resolver: resolver, echoID: UInt16(truncatingIfNeeded: seed >> 8)))
        else { failed("NET", "setup", .invalidArgument); return nil }

        let began = now()
        _ = wait(ms: 12_000) { n.pointee.poll(); return n.pointee.configuration != nil || n.pointee.down }
        let took = (now() - began) / 1000
        let c = n.pointee.configuration
        report("DHCP") { w in
            if let c {
                Net.write("addr", c.address, &w); Net.write("mask", c.subnetMask, &w)
                Net.write("router", c.defaultRouter, &w); Net.write("dns", c.domainNameServer, &w)
                if let l = n.pointee.lease {
                    Net.write("server", l.serverIdentifier, &w)
                    if let t = l.leaseDurationSeconds { w.kv("lease", UInt64(t)) }
                }
            } else { w.text(n.pointee.down ? "=down" : "=silent") }
            w.kv("ms", took); w.kv("discovers", n.pointee.discovers); w.kv("requests", n.pointee.requests)
            if n.pointee.rejected > 0 { w.kv("rejected", n.pointee.rejected); w.kv("why", n.pointee.rejection) }
            if n.pointee.malformed > 0 { w.kv("malformed", n.pointee.malformed) }
        }
        guard let c else { return n }
        if let r = c.defaultRouter { ping(n, r) }
        resolve(n, "example.com")
        // A public anycast address shows that traffic leaves the local network.
        if c.defaultRouter != nil { ping(n, IPv4Address(rawValue: 0x0101_0101)) }
        return n
    }

    func ping<Driver: NetworkInterfaceDriver>(_ n: UnsafeMutablePointer<BringUpNetwork<Driver>>, _ to: IPv4Address) {
        let payload = Bytes.view("swiftos-bring-up-echo-0123456789")
        var sent = 0, got = 0, best: UInt64 = 0
        var problem: StaticString?
        n.pointee.echoTarget = to
        var round = 0
        while round < 3 && problem == nil && !n.pointee.down {
            round += 1
            n.pointee.echoSequence &+= 1
            n.pointee.echoBack = nil
            let id = n.pointee.echoID, seq = n.pointee.echoSequence
            var at: UInt64 = 0, out = false
            _ = wait(ms: 2000) {
                switch n.pointee.service.sendEcho(destinationAddress: to, identifier: id, sequenceNumber: seq,
                                                  payload: payload, nowTicks: AArch64.counterValue) {
                case .sent: at = now(); out = true; return true
                case .arpRequestSent, .awaitingARP, .transmitFailed:
                    n.pointee.poll(); return n.pointee.down
                case .noRoute: problem = "no-route"; return true
                default: problem = "send"; return true
                }
            }
            if problem != nil { break }
            guard out else { problem = "no-arp"; break }
            sent += 1
            if wait(ms: 1500, { n.pointee.poll(); return n.pointee.echoBack != nil || n.pointee.down }),
               let back = n.pointee.echoBack {
                let us = back / (AArch64.counterFrequency / 1_000_000)
                let rtt = us > at ? us - at : 0
                if got == 0 || rtt < best { best = rtt }
                got += 1
            }
        }
        let s = sent, g = got, b = best, p = problem
        report("PING") { w in
            BringUpNetwork<Driver>.write("to", to, &w); w.kv("sent", s); w.kv("replies", g)
            if g > 0 { w.kv("best-us", b) }
            if let p { w.kv("problem", p) }
        }
    }

    /// `net`, `ping A.B.C.D`, and `dns NAME` from the console.
    func networkCommand(_ l: ConsoleLines) -> Bool {
        let w = l.word
        let net = Bytes.equal(w, "net"), echo = Bytes.equal(w, "ping"), dns = Bytes.equal(w, "dns")
        guard net || echo || dns else { return false }
        guard let n = d.pointee.shared.network, !n.pointee.down else { report("NET") { $0.text("=none") }; return true }
        if net { describeNetwork(n) }
        else if dns { resolve(n, l.rest) }
        else if let a = BringUpNetwork<CoreMLME>.parse(l.rest) { ping(n, a) }
        else { report("PING") { $0.text(" problem=address") } }
        return true
    }

    func resolve<Driver: NetworkInterfaceDriver>(_ n: UnsafeMutablePointer<BringUpNetwork<Driver>>, _ name: StaticString) {
        resolve(n, Bytes.view(name))
    }

    func resolve<Driver: NetworkInterfaceDriver>(_ n: UnsafeMutablePointer<BringUpNetwork<Driver>>, _ name: UnsafeRawBufferPointer) {
        n.pointee.lookup = nil; n.pointee.lookupError = nil
        let began = now()
        switch n.pointee.resolver.start(hostname: name, configuration: n.pointee.configuration,
                                        nowTicks: AArch64.counterValue) {
        case .started:
            _ = wait(ms: 7000) { n.pointee.poll(); return n.pointee.resolver.phase != .querying || n.pointee.down }
            n.pointee.resolver.stop()
        case .noDomainNameServer: n.pointee.lookupError = "no-server"
        default: n.pointee.lookupError = "start"
        }
        let took = (now() - began) / 1000, a = n.pointee.lookup, e = n.pointee.lookupError
        report("DNS") { w in
            w.kv("name", bytes: name)
            if let a { BringUpNetwork<Driver>.write("addr", a, &w) } else { w.kv("problem", e ?? "timeout") }
            w.kv("ms", took)
        }
    }

    func describeNetwork<Driver: NetworkInterfaceDriver>(_ n: UnsafeMutablePointer<BringUpNetwork<Driver>>) {
        let s = n.pointee.service.link.statistics
        report("NET") { w in
            BringUpNetwork<Driver>.write("addr", n.pointee.configuration?.address, &w)
            w.kv("rx", s.receivedFrames); w.kv("tx", s.transmittedFrames)
            w.kv("errors", s.receiveErrors + s.transmitErrors); w.kv("malformed", n.pointee.malformed)
            w.kv("pings-answered", n.pointee.answered)
        }
    }
}
