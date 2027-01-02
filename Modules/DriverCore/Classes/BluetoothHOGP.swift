/// HID over GATT host. Call `advance` whenever the GATT client is idle.
public struct BluetoothGATTInput {
    public enum Step: UInt8 {
        case idle, mtu, services, characteristics, map, descriptors, reference, subscribe, bootMode
        case batteryService, battery, batteryDescriptors, batterySubscribe, ready, refresh, failed
    }
    struct Report { var c: BluetoothGATTCharacteristic; var id: UInt8 = 0; var kind: UInt8 = 0; var cccd: UInt16 = 0; var ref: UInt16 = 0 }

    public private(set) var step = Step.idle
    /// ATT error behind a failure.
    public private(set) var error: UInt8 = 0
    var reports: FixedList<Report>
    let small: UnsafeMutableRawBufferPointer
    var at = 0
    var subscribed = 0
    var mode: UInt16 = 0
    var batteryChar: BluetoothGATTCharacteristic?
    var batteryCCCD: UInt16 = 0
    var started = false

    public init?(arena: inout StorageArena) {
        reports = FixedList(arena.table(Report.self, 16))
        small = arena.bytes(16)
        guard !arena.exhausted else { return nil }
    }

    public var isReady: Bool { step == .ready || step == .refresh }

    mutating func reset() { step = .idle; error = 0; reports.removeAll(); at = 0; subscribed = 0; mode = 0; batteryChar = nil; batteryCCCD = 0; started = false }
    public mutating func start() { reset(); step = .mtu }

    mutating func fail(_ e: UInt8) -> Int { step = .failed; error = e; return 0 }

    /// Issues the request for the current step, skipping steps with nothing to do.
    mutating func issue(_ g: inout BluetoothGATTClient, _ input: inout BluetoothInput, _ out: UnsafeMutableRawBufferPointer) -> Int {
        while true {
            var n = 0
            switch step {
            case .mtu: n = g.exchangeMTU(out)
            case .services: n = g.discoverServices(0, out)
            case .characteristics:
                guard let s = g.service(0x1812) else { return fail(BluetoothATT.notFound) }
                n = g.discoverCharacteristics(s, out)
            case .map:
                guard let c = g.characteristic(0x2a4b) else { step = .bootMode; continue }
                n = g.read(c.handle, into: input.descriptor, out)
            case .descriptors:
                guard at < reports.count else {
                    if subscribed == 0 && !input.boot { step = .bootMode; continue }
                    if subscribed == 0 { return fail(BluetoothATT.notFound) }
                    step = .batteryService; continue
                }
                n = g.discoverDescriptors(reports[at].c, out)
                if n == 0 { at += 1; continue }
            case .reference: n = g.read(reports[at].ref, into: small, out)
            case .subscribe: n = g.subscribe(reports[at].cccd, out)
            case .bootMode:
                reports.removeAll(); at = 0; subscribed = 0
                let kb = g.characteristic(0x2a22)
                guard let c = kb ?? g.characteristic(0x2a33), input.loadBoot(keyboard: kb != nil) else { return fail(BluetoothATT.notFound) }
                reports.append(Report(c: c, kind: 1))
                if let o = g.characteristic(0x2a32), kb != nil { reports.append(Report(c: o, kind: 2)) }
                step = .descriptors
                if mode != 0 { return withUnsafeBytes(of: UInt8(0)) { g.command(mode, $0, out) } }
                continue
            case .batteryService:
                guard let s = g.service(0x180f) else { step = .ready; return 0 }
                n = g.discoverCharacteristics(s, out)
            case .battery, .refresh:
                guard let c = batteryChar else { step = .ready; return 0 }
                n = g.read(c.handle, into: small, out)
            case .batteryDescriptors:
                guard let c = batteryChar, c.properties & 0x10 != 0 else { step = .ready; return 0 }
                n = g.discoverDescriptors(c, out)
                if n == 0 { step = .ready; return 0 }
            case .batterySubscribe: n = g.subscribe(batteryCCCD, out)
            case .idle, .ready, .failed: return 0
            }
            started = true
            return n
        }
    }

    /// Continues setup. Returns the length of the next ATT request in `out`.
    public mutating func advance(_ g: inout BluetoothGATTClient, _ input: inout BluetoothInput, _ out: UnsafeMutableRawBufferPointer) -> Int {
        guard !g.isBusy, step != .idle, step != .ready, step != .failed else { return 0 }
        if started {
            started = false
            let ok = g.state == .done
            if !ok && (BluetoothATT.needsSecurity(g.error) || g.error == 0xfe) {
                if step == .refresh || step.rawValue >= Step.batteryService.rawValue && g.error != 0xfe { step = .ready; return 0 }
                return fail(g.error)
            }
            switch step {
            case .mtu: step = .services
            case .services: guard ok else { return fail(g.error) }; step = .characteristics
            case .characteristics:
                guard ok else { return fail(g.error) }
                mode = g.characteristic(0x2a4e)?.handle ?? 0
                var i = 0
                while i < g.characteristics.count {
                    if g.characteristics[i].uuid == 0x2a4d { reports.append(Report(c: g.characteristics[i])) }
                    i += 1
                }
                step = .map
            case .map: step = ok && input.load(g.result) ? .descriptors : .bootMode
            case .descriptors:
                reports[at].cccd = g.descriptor(0x2902) ?? 0
                reports[at].ref = g.descriptor(0x2908) ?? 0
                if input.boot { next() }
                else if reports[at].ref != 0 { step = .reference }
                else { at += 1 }
            case .reference:
                if ok && g.result.count >= 2 { reports[at].id = g.result[0]; reports[at].kind = g.result[1] }
                next()
            case .subscribe:
                if ok { subscribed += 1 }
                at += 1; step = .descriptors
            case .batteryService:
                batteryChar = ok ? g.characteristic(0x2a19) : nil
                step = .battery
            case .battery, .refresh:
                if ok, g.result.count >= 1, g.result[0] <= 100 { input.battery = g.result[0] }
                step = step == .refresh ? .ready : .batteryDescriptors
            case .batteryDescriptors:
                batteryCCCD = g.descriptor(0x2902) ?? 0
                step = batteryCCCD != 0 ? .batterySubscribe : .ready
            case .batterySubscribe: step = .ready
            default: break
            }
        }
        return issue(&g, &input, out)
    }

    mutating func next() {
        let r = reports[at]
        if r.kind == 1 && r.cccd != 0 && r.c.properties & 0x10 != 0 { step = .subscribe }
        else { at += 1; step = .descriptors }
    }

    /// Schedules a fresh battery reading.
    public mutating func refreshBattery() -> Bool {
        guard step == .ready, batteryChar != nil else { return false }
        step = .refresh
        return true
    }

    /// Handles a notification or indication value.
    @discardableResult
    public func notified(_ handle: UInt16, _ v: UnsafeRawBufferPointer, _ input: inout BluetoothInput) -> Bool {
        if let c = batteryChar, c.handle == handle {
            if v.count >= 1 && v[0] <= 100 { input.battery = v[0] }
            return true
        }
        guard let i = reports.firstIndex({ $0.c.handle == handle && $0.kind == 1 }) else { return false }
        return input.feed(reports[i].id, v)
    }

    /// Builds the write for an output report.
    public func output(_ g: inout BluetoothGATTClient, id: UInt8, _ body: UnsafeRawBufferPointer, _ out: UnsafeMutableRawBufferPointer) -> Int {
        guard let i = reports.firstIndex({ $0.kind == 2 && $0.id == id }) else { return 0 }
        let c = reports[i].c
        return c.properties & 0x04 != 0 ? g.command(c.handle, body, out) : g.write(c.handle, body, out)
    }
}
