/// One protection domain a coprocessor hosts.
public struct HexagonDomain {
    public var name: UnsafeRawBufferPointer
    /// Instance of the notifier service that reports this domain's state.
    public var instance: UInt32
    /// Service offered besides the registry every domain offers.
    public var service: UnsafeRawBufferPointer

    public init(_ name: StaticString, instance: UInt32, service: StaticString = "") {
        self.name = Bytes.view(name); self.instance = instance; self.service = Bytes.view(service)
    }
}

/// The protection domain locator that DSPs ask over QRTR which domain
/// hosts a service. Host one on each coprocessor's link.
public struct HexagonDomainMapper<Link: MessageChannel> {
    public let link: UnsafeMutablePointer<QRTRLink<Link>>
    public private(set) var port: UInt16?
    public private(set) var lookups = 0
    public private(set) var misses = 0
    public private(set) var failures = 0
    public private(set) var rejected = 0
    public private(set) var lastStatus = DriverStatus.success
    var domains: FixedList<HexagonDomain>
    let rx: UnsafeMutableRawBufferPointer
    let tx: UnsafeMutableRawBufferPointer
    let crash: UnsafeMutableRawBufferPointer
    var crashService = 0, crashReason = 0
    var pending = 0

    public static var service: UInt32 { 0x40 }
    public static var arenaBytes: Int { 4096 }

    /// `soc` is the root compatible, such as "qcom,glymur".
    public init?(link: UnsafeMutablePointer<QRTRLink<Link>>, soc: UnsafeRawBufferPointer = Bytes.view("qcom,glymur"),
                 arena: inout StorageArena) {
        let x1 = Bytes.equal(soc, "qcom,x1e80100") || Bytes.equal(soc, "qcom,x1p42100")
        guard x1 || Bytes.equal(soc, "qcom,glymur") || Bytes.equal(soc, "qcom,kalambo") || Bytes.equal(soc, "qcom,mahua") else { return nil }
        self.link = link
        domains = FixedList(arena.table(HexagonDomain.self, 16))
        rx = arena.bytes(512); tx = arena.bytes(1536); crash = arena.bytes(320)
        guard !arena.exhausted else { return nil }
        add(HexagonDomain("msm/adsp/audio_pd", instance: 74, service: "avs/audio"))
        add(HexagonDomain("msm/adsp/root_pd", instance: 74))
        if x1 { add(HexagonDomain("msm/adsp/charger_pd", instance: 74)) }
        add(HexagonDomain("msm/adsp/sensor_pd", instance: 74))
        add(HexagonDomain("msm/cdsp/root_pd", instance: 76))
    }

    @discardableResult
    public mutating func add(_ d: HexagonDomain) -> Bool {
        guard d.name.count > 0, d.name.count <= 64, d.service.count <= 64,
              domains.firstIndex({ Bytes.equal($0.name, d.name) }) == nil else { return false }
        return domains.append(d)
    }

    public mutating func start() -> DriverStatus {
        if port != nil { return .success }
        port = link.pointee.publish(Self.service, version: 1, instance: 1)
        return port == nil ? .exhausted : .success
    }

    public mutating func stop() {
        if let p = port { link.pointee.unbind(p) }
        port = nil; pending = 0
    }

    /// Domain and reason of the last failure a coprocessor reported.
    public var lastFailure: (domain: UnsafeRawBufferPointer, reason: UnsafeRawBufferPointer) {
        let c = Bytes.frozen(crash)
        return (Bytes.part(c, 0, crashService), Bytes.part(c, 64, crashReason))
    }

    /// Answers waiting requests. Returns how many were answered.
    @discardableResult
    public mutating func poll() -> Int {
        guard let p = port else { return 0 }
        var answered = 0
        while answered < 8 {
            if pending > 0 {
                // The link replies to its latest caller, so finish this one first.
                lastStatus = link.pointee.send(p, Bytes.frozen(tx, pending))
                if lastStatus == .busy { break }
                pending = 0
                if lastStatus != .success { break }
                answered += 1
            }
            guard let n = link.pointee.receive(p, into: rx) else { break }
            guard let m = QMIMessage(Bytes.frozen(rx, n)), m.type == QMIMessage.request else { rejected += 1; continue }
            var q = QMIBuilder(tx, type: QMIMessage.response, transaction: m.transaction, id: m.id)
            answer(m, &q)
            pending = q.finish()?.count ?? 0
        }
        return answered
    }

    func refuse(_ q: inout QMIBuilder, _ code: UInt64) { q.field(2, 1 | code << 16, 4) }

    mutating func answer(_ m: QMIMessage, _ q: inout QMIBuilder) {
        switch m.id {
        case 0x21:
            guard let name = m.field(1), name.count <= 64 else { rejected += 1; refuse(&q, 1); return }
            var skip: UInt64 = 0
            if m.field(0x10) != nil {
                guard let o = m.value(0x10, 4) else { rejected += 1; refuse(&q, 1); return }
                skip = o
            }
            let all = Bytes.equal(name, "tms/servreg")
            func serves(_ d: HexagonDomain) -> Bool { all || (d.service.count > 0 && Bytes.equal(d.service, name)) }
            var total = 0, i = 0
            while i < domains.count { if serves(domains[i]) { total += 1 }; i += 1 }
            lookups += 1
            q.success()
            q.field(0x10, UInt64(total), 2)
            q.field(0x11, 1, 2)
            guard total > 0 else { misses += 1; return }
            let first = Int(min(skip, UInt64(total)))
            q.begin(0x12)
            q.put(UInt64(total - first), 1)
            var k = 0
            i = 0
            while i < domains.count {
                let d = domains[i]
                i += 1
                guard serves(d) else { continue }
                k += 1
                guard k > first else { continue }
                q.put(UInt64(d.name.count), 1); q.raw(d.name)
                q.put(UInt64(d.instance), 4); q.put(0, 1); q.put(0, 4)
            }
            q.end()
        case 0x24:
            guard let name = m.field(1), name.count <= 64, let why = m.field(2), why.count <= 256 else {
                rejected += 1; refuse(&q, 1); return
            }
            Bytes.copy(name, into: crash); Bytes.copy(why, into: crash, at: 64)
            crashService = name.count; crashReason = why.count
            failures += 1
            q.success()
        default:
            rejected += 1; refuse(&q, 94)
        }
    }
}

public enum HexagonControlEvent: UInt8 { case beforePowerUp, afterPowerUp, beforeShutdown, afterShutdown }

/// Client of the control service a running coprocessor offers on QRTR.
public struct HexagonSubsystemControl<Link: MessageChannel, Clock: DriverClock> {
    public let link: UnsafeMutablePointer<QRTRLink<Link>>
    public var clock: Clock
    public let instance: UInt32
    public private(set) var lastError: UInt16 = 0
    var arena: StorageArena
    let storage: UnsafeMutableRawBufferPointer

    public init?(link: UnsafeMutablePointer<QRTRLink<Link>>, clock: Clock, profile: HexagonBootProfile, arena: inout StorageArena) {
        guard profile.controlInstance != 0 else { return nil }
        self.link = link; self.clock = clock; instance = profile.controlInstance
        storage = arena.bytes(2048)
        self.arena = StorageArena(storage)
        guard !arena.exhausted else { return nil }
    }

    mutating func call(_ id: UInt16, minimumVersion: UInt32, _ build: (inout QMIBuilder) -> Void) -> DriverStatus {
        link.pointee.pump()
        guard let s = link.pointee.find(0x2b, instance: instance) else { return .notReady }
        guard s.instance & 0xff >= minimumVersion else { return .unsupported }
        guard let p = link.pointee.bind(to: s.address) else { return .exhausted }
        defer { link.pointee.unbind(p) }
        arena = StorageArena(storage)
        guard var c = QMIClient(channel: HostedChannel(host: link, id: p), clock: clock, arena: &arena, mtu: 512) else { return .exhausted }
        let ok = c.call(id, build) != nil
        lastError = c.lastError
        return ok ? .success : (lastError == 0xffff ? .timedOut : .denied)
    }

    /// Asks for an orderly shutdown. Wait for
    /// `QualcommRemoteBoot.shutdownAcknowledged` before stopping it.
    public mutating func shutdown() -> DriverStatus { call(0x21, minimumVersion: 1) { _ in } }

    /// Tells this coprocessor that another one is changing state.
    public mutating func notify(_ other: RemoteProcessorRole, _ event: HexagonControlEvent) -> DriverStatus {
        call(0x23, minimumVersion: 2) { q in
            let n = Bytes.view(other.label)
            q.begin(1); q.put(UInt64(n.count), 1); q.raw(n); q.end()
            q.field(2, UInt64(event.rawValue))
            q.field(0x10, 0)
        }
    }
}
