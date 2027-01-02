/// Lets several class drivers use one host controller.
public struct USBSharedHost<H: USBHostController>: USBHostController {
    public let host: UnsafeMutablePointer<H>
    public init(_ host: UnsafeMutablePointer<H>) { self.host = host }
    public var portCount: Int { host.pointee.portCount }
    public func portSpeed(_ port: Int) -> USBSpeed { host.pointee.portSpeed(port) }
    public func resetPort(_ port: Int) -> DriverStatus { host.pointee.resetPort(port) }
    public func attach(port: Int) -> UInt8? { host.pointee.attach(port: port) }
    public func detach(slot: UInt8) { host.pointee.detach(slot: slot) }
    public func control(slot: UInt8, _ setup: USBSetup, _ data: UnsafeMutableRawBufferPointer) -> Int? {
        host.pointee.control(slot: slot, setup, data)
    }
    public func configure(slot: UInt8, _ endpoint: USBEndpointDescriptor) -> DriverStatus {
        host.pointee.configure(slot: slot, endpoint)
    }
    public func transfer(slot: UInt8, endpoint: UInt8, _ buffer: DMABuffer) -> UInt64? {
        host.pointee.transfer(slot: slot, endpoint: endpoint, buffer)
    }
    public func completion(_ cookie: UInt64) -> Int? { host.pointee.completion(cookie) }
    public func cancel(_ cookie: UInt64) -> DriverStatus { host.pointee.cancel(cookie) }
    public func clearHalt(slot: UInt8, endpoint: UInt8) -> DriverStatus { host.pointee.clearHalt(slot: slot, endpoint: endpoint) }
}

/// Shares one allocator, such as a `BumpDMA`, between a host controller
/// and its class drivers.
public struct USBSharedDMA<M: DeviceDMA>: DeviceDMA {
    public let dma: UnsafeMutablePointer<M>
    public init(_ dma: UnsafeMutablePointer<M>) { self.dma = dma }
    public func allocate(bytes: Int, alignment: Int) -> DMABuffer? { dma.pointee.allocate(bytes: bytes, alignment: alignment) }
    public func free(_ b: DMABuffer) { dma.pointee.free(b) }
    public func syncForDevice(_ b: DMABuffer) { dma.pointee.syncForDevice(b) }
    public func syncForCPU(_ b: DMABuffer) { dma.pointee.syncForCPU(b) }
}

public extension USBHostController {
    /// A control request without data.
    mutating func request(slot: UInt8, _ setup: USBSetup) -> Bool {
        control(slot: slot, setup, Bytes.emptyMutable) != nil
    }

    /// Runs one transfer to completion. On timeout the transfer is
    /// cancelled and `USBTransferError.timedOut` returned, or `.stuck` when
    /// the controller may still use the buffer.
    mutating func exchange<C: DriverClock>(slot: UInt8, endpoint: UInt8, _ buffer: DMABuffer,
                                           microseconds: UInt64, clock: inout C) -> Int {
        guard let cookie = transfer(slot: slot, endpoint: endpoint, buffer) else { return USBTransferError.gone }
        var r: Int?
        _ = clock.wait(microseconds: microseconds) { r = completion(cookie); return r != nil }
        if let r { return r }
        if cancel(cookie) == .success { return USBTransferError.timedOut }
        return completion(cookie) ?? USBTransferError.stuck
    }
}

/// One interface of an enumerated device with its first endpoints.
public struct USBHostInterface {
    public var info = USBInterfaceDescriptor(number: 0, endpoints: 0, classCode: 0)
    public var input: USBEndpointDescriptor?
    public var output: USBEndpointDescriptor?
    public init() {}
    public var kind: DeviceClass { USBDescriptors.classify(info.classCode) }
    /// Bulk-only transport carrying SCSI commands.
    public var isStorage: Bool {
        let sub = (info.classCode >> 8) & 0xff
        return info.classCode & 0xff00ff == 0x080050 && (sub == 6 || sub == 5 || sub == 2)
            && input?.transferType == 2 && output?.transferType == 2
    }
    public var isKeyboard: Bool { info.classCode == 0x030101 && input?.transferType == 3 }
}

public struct USBHostDevice {
    public var port: Int
    public var slot: UInt8
    public var speed: USBSpeed
    public var descriptor: USBDeviceDescriptor
    public var configuration: UInt8 = 0
    public var product = HardwareName()
    public internal(set) var interfaceCount = 0
    var interfaces = [6 of USBHostInterface](repeating: USBHostInterface())

    public func interface(_ i: Int) -> USBHostInterface? { i >= 0 && i < interfaceCount ? interfaces[i] : nil }

    /// The first interface that satisfies `match`.
    public func find(_ match: (USBHostInterface) -> Bool) -> USBHostInterface? {
        var i = 0
        while i < interfaceCount { if match(interfaces[i]) { return interfaces[i] }; i += 1 }
        return nil
    }

    public func describe(_ w: inout TextWriter) {
        w.text("usb-device"); w.kv("port", port); w.kv("slot", Int(slot)); w.kv("speed", Int(speed.rawValue))
        w.kv("id", hex: UInt64(descriptor.vendor) << 16 | UInt64(descriptor.product))
        if !product.isEmpty { w.byte(32); w.text("name="); w.name(product) }
        var i = 0
        while i < interfaceCount { w.kv("if", hex: UInt64(interfaces[i].info.classCode)); i += 1 }
        w.byte(10)
    }
}

public enum USBEnumerationStep: UInt8 { case idle, reset, attach, device, configuration, select, done }

/// Brings up devices on root ports and selects their first configuration.
/// Endpoints are left for class drivers to configure.
public struct USBEnumerator {
    public static var scratchBytes: Int { 1024 }
    let scratch: UnsafeMutableRawBufferPointer
    public private(set) var step = USBEnumerationStep.idle
    public private(set) var status = DriverStatus.success

    /// `scratch` needs `scratchBytes`.
    public init?(scratch: UnsafeMutableRawBufferPointer) {
        guard scratch.count >= Self.scratchBytes else { return nil }
        self.scratch = scratch
    }

    mutating func fail(_ s: DriverStatus) -> USBHostDevice? { status = s; return nil }

    public mutating func enumerate<H: USBHostController>(_ host: inout H, port: Int) -> USBHostDevice? {
        step = .reset; status = .success
        let r = host.resetPort(port)
        guard r == .success else { return fail(r) }
        step = .attach
        guard let slot = host.attach(port: port) else { return fail(.fault) }
        if let d = identify(&host, port, slot) { step = .done; return d }
        host.detach(slot: slot)
        return fail(.fault)
    }

    /// Enumerates every occupied port and returns how many devices were added.
    @discardableResult
    public mutating func scan<H: USBHostController>(_ host: inout H, into out: inout FixedList<USBHostDevice>) -> Int {
        var p = 0, n = 0
        while p < host.portCount && !out.isFull {
            if let d = enumerate(&host, port: p) { out.append(d); n += 1 }
            p += 1
        }
        return n
    }

    mutating func identify<H: USBHostController>(_ host: inout H, _ port: Int, _ slot: UInt8) -> USBHostDevice? {
        step = .device
        let b = Bytes.frozen(scratch)
        var tries = 0, n18: Int?
        while tries < 3 && n18 != 18 { n18 = host.control(slot: slot, USBSetup(0x80, 6, 0x100, 0, 18), scratch); tries += 1 }
        guard n18 == 18, let desc = USBDeviceDescriptor(b), desc.configurations > 0 else { return nil }
        let productIndex = b[15]
        var d = USBHostDevice(port: port, slot: slot, speed: host.portSpeed(port), descriptor: desc)

        step = .configuration
        guard host.control(slot: slot, USBSetup(0x80, 6, 0x200, 0, 9), scratch) == 9, b[1] == 2 else { return nil }
        let total = Int(Bytes.r16(b, 2))
        guard total >= 9 else { return nil }
        let want = min(total, scratch.count)
        guard let got = host.control(slot: slot, USBSetup(0x80, 6, 0x200, 0, UInt16(want)), scratch),
              got >= 9, got <= want, b[1] == 2, b[0] >= 9, Int(b[0]) <= got else { return nil }
        d.configuration = b[5]
        guard d.configuration != 0 else { return nil }
        var o = Int(b[0]), current = -1
        while o + 2 <= got {
            let n = Int(b[o])
            // A truncated tail of an oversized descriptor ends the walk.
            guard n >= 2 else { return nil }
            if n > got - o { if total > got { break }; return nil }
            if b[o + 1] == 4 {
                guard n >= 9 else { return nil }
                current = -1
                if b[o + 3] == 0 && d.interfaceCount < 6 {
                    current = d.interfaceCount; d.interfaceCount += 1
                    d.interfaces[current].info = USBInterfaceDescriptor(number: b[o + 2], endpoints: b[o + 4],
                        classCode: UInt32(b[o + 5]) << 16 | UInt32(b[o + 6]) << 8 | UInt32(b[o + 7]))
                }
            } else if b[o + 1] == 5 && current >= 0 {
                guard n >= 7 else { return nil }
                let e = USBEndpointDescriptor(address: b[o + 2], attributes: b[o + 3], maxPacket: Bytes.r16(b, o + 4) & 0x7ff, interval: b[o + 6])
                if e.maxPacket > 0 && e.address & 0xf != 0 {
                    if e.isIn { if d.interfaces[current].input == nil { d.interfaces[current].input = e } }
                    else if d.interfaces[current].output == nil { d.interfaces[current].output = e }
                }
            }
            o += n
        }

        if productIndex != 0, let n = host.control(slot: slot, USBSetup(0x80, 6, 0x300 | UInt16(productIndex), 0x409, 255), scratch),
           n >= 2, b[1] == 3 {
            var i = 2
            let end = min(n, Int(b[0]), 255)
            while i + 1 < end && Int(d.product.count) < HardwareName.capacity {
                let c = Bytes.r16(b, i)
                d.product.append(c > 0x20 && c < 0x7f ? UInt8(c) : 0x5f)
                i += 2
            }
        }
        step = .select
        return host.request(slot: slot, USBSetup(0, 9, UInt16(d.configuration))) ? d : nil
    }
}

// MARK: - Keyboard

/// Boot-protocol USB keyboard.
public struct USBKeyboard<H: USBHostController, M: DeviceDMA>: InputSource {
    public var host: H
    public var dma: M
    public let slot: UInt8
    public let interface: UInt8
    let endpoint: UInt8
    let buffer: DMABuffer
    var cookie: UInt64?
    var held: UInt64 = 0, target: UInt64 = 0
    var dirty = false
    var failures = 0
    var closed = false
    public private(set) var gone = false
    public private(set) var reports = 0
    public private(set) var lastError = 0

    public var kind: InputKind { .keyboard }

    public init?(host: H, dma: M, slot: UInt8, interface i: USBHostInterface) {
        guard i.isKeyboard, let e = i.input else { return nil }
        var h = host, m = dma
        guard let b = m.allocate(bytes: 64, alignment: 64) else { return nil }
        guard b.cpu.count >= 8, h.configure(slot: slot, e) == .success else { m.free(b); return nil }
        let n = UInt16(i.info.number)
        _ = h.request(slot: slot, USBSetup(0x21, 0x0b, 0, n)) // Boot protocol.
        _ = h.request(slot: slot, USBSetup(0x21, 0x0a, 0, n)) // Report on change only.
        self.host = h; self.dma = m; self.slot = slot; interface = i.info.number; endpoint = e.address; buffer = b
    }

    public init?(host: H, dma: M, device: USBHostDevice) {
        guard let i = device.find({ $0.isKeyboard }) else { return nil }
        self.init(host: host, dma: dma, slot: device.slot, interface: i)
    }

    static func key(_ r: UInt64, _ i: Int) -> UInt8 { UInt8(truncatingIfNeeded: r >> UInt64(i * 8)) }
    static func has(_ r: UInt64, _ k: UInt8) -> Bool {
        var i = 2
        while i < 8 { if key(r, i) == k { return true }; i += 1 }
        return false
    }
    static func put(_ r: UInt64, _ i: Int, _ k: UInt8) -> UInt64 { r & ~(0xff << UInt64(i * 8)) | UInt64(k) << UInt64(i * 8) }

    /// The next difference between the keys reported and the keys held.
    mutating func difference() -> InputSignal? {
        var i = 2
        while i < 8 {
            let k = Self.key(held, i)
            if k != 0 && !Self.has(target, k) {
                held = Self.put(held, i, 0)
                return .key(usage: 0x70000 | UInt32(k), down: false)
            }
            i += 1
        }
        let diff = UInt8(truncatingIfNeeded: held ^ target)
        if diff != 0 {
            let bit = diff.trailingZeroBitCount
            held ^= 1 << UInt64(bit)
            return .key(usage: 0x700e0 + UInt32(bit), down: held & (1 << UInt64(bit)) != 0)
        }
        i = 2
        while i < 8 {
            let k = Self.key(target, i)
            if k != 0 && !Self.has(held, k) {
                var j = 2
                while j < 8 && Self.key(held, j) != 0 { j += 1 }
                if j < 8 { held = Self.put(held, j, k); return .key(usage: 0x70000 | UInt32(k), down: true) }
            }
            i += 1
        }
        return nil
    }

    mutating func arm() {
        guard cookie == nil, !gone else { return }
        cookie = host.transfer(slot: slot, endpoint: endpoint, buffer.slice(0, 8) ?? buffer)
        if cookie == nil { fail(USBTransferError.gone) }
    }

    mutating func fail(_ e: Int) {
        lastError = e; failures += 1
        if e == USBTransferError.gone || failures > 8 {
            gone = true; target = 0; dirty = held != 0
        } else if e == USBTransferError.stall { _ = host.clearHalt(slot: slot, endpoint: endpoint) }
    }

    public mutating func next() -> InputSignal? {
        var tries = 0
        while tries < 8 {
            tries += 1
            if dirty {
                if let s = difference() { return s }
                dirty = false
                return .sync
            }
            arm()
            guard let c = cookie else { if dirty { continue }; return nil }
            guard let n = host.completion(c) else { return nil }
            cookie = nil
            guard n >= 0 else { fail(n); continue }
            failures = 0
            guard n >= 3 else { continue }
            dma.syncForCPU(buffer)
            var r: UInt64 = UInt64(buffer.cpu[0])
            var i = 2, rollover = false
            while i < min(n, 8) {
                let k = buffer.cpu[i]
                if k >= 1 && k <= 3 { rollover = true } else if k > 3 && k < 0xe0 { r = Self.put(r, i, k) }
                i += 1
            }
            reports += 1
            // Too many keys at once: keep the previous set.
            if rollover { r = held & ~0xff | (r & 0xff) }
            target = r
            dirty = r & 0xff != held & 0xff || !same(r, held)
        }
        return nil
    }

    func same(_ a: UInt64, _ b: UInt64) -> Bool {
        var i = 2
        while i < 8 {
            let x = Self.key(a, i), y = Self.key(b, i)
            if (x != 0 && !Self.has(b, x)) || (y != 0 && !Self.has(a, y)) { return false }
            i += 1
        }
        return true
    }

    /// Bit 0 Num Lock, bit 1 Caps Lock, bit 2 Scroll Lock.
    public mutating func setLights(_ mask: UInt8) -> DriverStatus {
        let req = USBSetup(0x21, 9, 0x200, UInt16(interface), 1), sl = slot
        var v = mask, h = host
        let n = withUnsafeMutableBytes(of: &v) { h.control(slot: sl, req, $0) }
        host = h
        return n == 1 ? .success : .fault
    }

    public mutating func close() {
        guard !closed else { return }
        closed = true; gone = true
        if let c = cookie {
            cookie = nil
            guard host.cancel(c) == .success || host.completion(c) != nil else { return }
        }
        dma.free(buffer)
    }
}
