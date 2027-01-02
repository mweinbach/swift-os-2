import SwiftOSDriverCore

/// A platform that drives nothing. Serves as the fallback for providers
/// the kernel has no controller for.
public struct DeviceTreeResourcesNone: DeviceTreeResourcesPlatform {
    public init() {}
    public func setClock(_ clock: DeviceTreeResourcesRef, on: Bool) -> DriverStatus { .unsupported }
    public func clockRate(_ clock: DeviceTreeResourcesRef) -> UInt64? { nil }
    public func setClockRate(_ clock: DeviceTreeResourcesRef, hertz: UInt64) -> UInt64? { nil }
    public func setReset(_ reset: DeviceTreeResourcesRef, asserted: Bool) -> DriverStatus { .unsupported }
    public func setPowerDomain(_ domain: DeviceTreeResourcesRef, on: Bool) -> DriverStatus { .unsupported }
    public func drivePin(_ pin: DeviceTreeResourcesRef, high: Bool) -> DriverStatus { .unsupported }
    public func readPin(_ pin: DeviceTreeResourcesRef) -> Bool? { nil }
    public func configurePin(_ config: DeviceTreeResourcesPinConfig) -> DriverStatus { .unsupported }
}

/// Where the RPMh controller for the application processors sits.
public struct DeviceTreeResourcesRSC {
    public var node: Int
    public var range: MMIORange
    public var driver: UInt32
    public var setOffset: UInt64
    public var config: UnsafeRawBufferPointer

    public init?(_ tree: DeviceTreeIndex) {
        guard let n = tree.find("qcom,rpmh-rsc") else { return nil }
        node = n
        driver = tree.cell(n, "qcom,drv-id") ?? 0
        guard driver < 4, let o = tree.cell(n, "qcom,tcs-offset") else { return nil }
        setOffset = UInt64(o)
        config = tree.property(n, "qcom,tcs-config") ?? Bytes.empty
        let names: StaticString = driver == 0 ? "drv-0" : driver == 1 ? "drv-1" : driver == 2 ? "drv-2" : "drv-3"
        let i = tree.property(n, "reg-names").flatMap { StringList.index(of: names, in: $0) } ?? 0
        guard let r = tree.range(n, i) else { return nil }
        range = r
    }
}

/// Connects the Glymur clock, RPMh, and pin controllers to the tree.
/// Providers it does not know go to `fallback`.
public struct DeviceTreeResourcesGlymur<R: RegisterAccess, C: DriverClock, T: RPMhTransport, F: DeviceTreeResourcesPlatform>: DeviceTreeResourcesPlatform {
    public let tree: DeviceTreeIndex
    public var clocks: GlymurClockSet<R, C>
    public var rpmh: UnsafeMutablePointer<GlymurRPMh<T>>?
    public var pins: UnsafeMutablePointer<TLMM<R>>?
    public var fallback: F
    /// Maps the registers of a clock controller on first use. The resolver
    /// has powered that controller's rails by then.
    public var map: ((MMIORange) -> R?)?
    var timer: C
    var nodes = [8 of Int](repeating: -1)
    let domainNode: Int
    let clockNode: Int
    public let pinNode: Int

    public init(tree: DeviceTreeIndex, clocks: GlymurClockSet<R, C>, rpmh: UnsafeMutablePointer<GlymurRPMh<T>>? = nil,
                pins: UnsafeMutablePointer<TLMM<R>>? = nil, fallback: F, map: ((MMIORange) -> R?)? = nil) {
        self.tree = tree; self.clocks = clocks; self.rpmh = rpmh; self.pins = pins; self.fallback = fallback
        self.map = map; timer = clocks.timer
        domainNode = tree.find(GlymurRPMhNames.domainCompatible) ?? -1
        clockNode = tree.find(GlymurRPMhNames.clockCompatible) ?? -1
        pinNode = tree.find(GlymurPins.compatible) ?? -1
        var i = 0
        while let b = GlymurClockBlock(rawValue: UInt8(i)) {
            nodes[i] = tree.find(GlymurClocks.table(b).compatible) ?? -1
            i += 1
        }
    }

    public func node(_ b: GlymurClockBlock) -> Int? { nodes[Int(b.rawValue)] >= 0 ? nodes[Int(b.rawValue)] : nil }

    /// Pins the secure world owns, for `TLMM.glymur`.
    public static func reservedPins(_ tree: DeviceTreeIndex) -> UnsafeRawBufferPointer {
        tree.find(GlymurPins.compatible).flatMap { tree.property($0, "gpio-reserved-ranges") } ?? Bytes.empty
    }

    public func kind(_ provider: Int) -> GlymurClockBlock? {
        var i = 0
        while i < 8 { if nodes[i] == provider && provider >= 0 { return GlymurClockBlock(rawValue: UInt8(i)) }; i += 1 }
        return nil
    }

    /// Loads a clock controller through `map`.
    @discardableResult
    public mutating func load(_ b: GlymurClockBlock) -> DriverStatus {
        if clocks.block(b) != nil { return .success }
        guard let n = node(b) else { return .unsupported }
        guard let map, let r = tree.range(n), let regs = map(r) else { return .notReady }
        return clocks.add(b, regs: regs)
    }

    mutating func block(_ b: GlymurClockBlock) -> UnsafeMutablePointer<ClockBlock<R, C>>? {
        if let p = clocks.block(b) { return p }
        return load(b) == .success ? clocks.block(b) : nil
    }

    public mutating func setClock(_ c: DeviceTreeResourcesRef, on: Bool) -> DriverStatus {
        if let b = kind(c.provider) {
            guard let p = block(b) else { return .notReady }
            return on ? p.pointee.enable(clock: c.id) : p.pointee.disable(clock: c.id)
        }
        if c.provider == clockNode {
            guard let rpmh else { return .notReady }
            return on ? rpmh.pointee.enable(clock: c.id) : rpmh.pointee.disable(clock: c.id)
        }
        return fallback.setClock(c, on: on)
    }

    public mutating func clockRate(_ c: DeviceTreeResourcesRef) -> UInt64? {
        if let b = kind(c.provider) { return block(b)?.pointee.rate(clock: c.id) }
        if c.provider == clockNode { return rpmh?.pointee.rate(clock: c.id) }
        return fallback.clockRate(c)
    }

    public mutating func setClockRate(_ c: DeviceTreeResourcesRef, hertz: UInt64) -> UInt64? {
        if let b = kind(c.provider) { return block(b)?.pointee.setRate(clock: c.id, hertz: hertz) }
        if c.provider == clockNode { return rpmh?.pointee.setRate(clock: c.id, hertz: hertz) }
        return fallback.setClockRate(c, hertz: hertz)
    }

    public mutating func setClockParent(_ c: DeviceTreeResourcesRef, parent: DeviceTreeResourcesRef, input: Int?) -> DriverStatus {
        guard let b = kind(c.provider) else { return fallback.setClockParent(c, parent: parent, input: input) }
        guard let p = block(b) else { return .notReady }
        if parent.provider == c.provider { return p.pointee.setParent(clock: c.id, parent: parent.id) }
        guard let input else { return .invalidArgument }
        return p.pointee.setParent(clock: c.id, input: input)
    }

    public mutating func clockSupplies(_ c: DeviceTreeResourcesRef) -> UnsafeRawBufferPointer {
        if let b = kind(c.provider) { return b == .tcsr ? Bytes.view(GlymurClocks.tcsrSupplies(c.id)) : Bytes.empty }
        return fallback.clockSupplies(c)
    }

    public mutating func setReset(_ r: DeviceTreeResourcesRef, asserted: Bool) -> DriverStatus {
        guard let b = kind(r.provider) else { return fallback.setReset(r, asserted: asserted) }
        guard let p = block(b) else { return .notReady }
        return p.pointee.setReset(r.id, asserted: asserted)
    }

    public mutating func setPowerDomain(_ d: DeviceTreeResourcesRef, on: Bool) -> DriverStatus {
        if let b = kind(d.provider) {
            guard let p = block(b) else { return .notReady }
            return p.pointee.setPowered(domain: d.id, on)
        }
        if d.provider == domainNode { return rpmh?.pointee.setPowered(domain: d.id, on) ?? .notReady }
        return fallback.setPowerDomain(d, on: on)
    }

    public mutating func setPerformanceLevel(_ d: DeviceTreeResourcesRef, level: UInt32) -> DriverStatus {
        if kind(d.provider) != nil { return .unsupported }
        if d.provider == domainNode { return rpmh?.pointee.setPerformanceLevel(domain: d.id, level: level) ?? .notReady }
        return fallback.setPerformanceLevel(d, level: level)
    }

    public mutating func dropIdleDomain(_ d: DeviceTreeResourcesRef) -> DriverStatus {
        if let b = kind(d.provider) {
            // Only the GPU core switch is dropped without being taken.
            guard b == .gxclkctl, let p = block(b) else { return .success }
            return p.pointee.forceOff(domain: d.id)
        }
        return d.provider == domainNode ? .success : fallback.dropIdleDomain(d)
    }

    func group(_ node: Int) -> (Int, UnsafeRawBufferPointer)? {
        guard let g = tree.parent(node), let c = tree.string(g, "compatible"), GlymurRPMhNames.isRegulatorGroup(c) else { return nil }
        return (g, c)
    }

    func regulator(_ node: Int, _ g: Int, _ c: UnsafeRawBufferPointer, _ limits: RegulatorLimits) -> UInt32? {
        guard let rpmh, let id = tree.string(g, "qcom,pmic-id") else { return nil }
        return rpmh.pointee.addRegulator(compatible: c, pmic: id, node: tree.name(node), limits: limits,
                                         mode: tree.cell(node, "regulator-initial-mode"))
    }

    public mutating func setRegulator(node: Int, limits: RegulatorLimits, on: Bool) -> DriverStatus {
        guard let (g, c) = group(node) else { return fallback.setRegulator(node: node, limits: limits, on: on) }
        guard let rpmh else { return .notReady }
        guard let r = regulator(node, g, c, limits) else { return .invalidArgument }
        return rpmh.pointee.setEnabled(regulator: r, on)
    }

    public mutating func setRegulatorVoltage(node: Int, limits: RegulatorLimits, minimumMicrovolts: UInt32, maximumMicrovolts: UInt32) -> DriverStatus {
        guard let (g, c) = group(node) else {
            return fallback.setRegulatorVoltage(node: node, limits: limits, minimumMicrovolts: minimumMicrovolts, maximumMicrovolts: maximumMicrovolts)
        }
        guard let rpmh else { return .notReady }
        guard let r = regulator(node, g, c, limits) else { return .invalidArgument }
        return rpmh.pointee.setVoltage(regulator: r, minimumMicrovolts: minimumMicrovolts, maximumMicrovolts: maximumMicrovolts)
    }

    public mutating func regulatorParent(node: Int) -> UnsafeRawBufferPointer {
        guard let (_, c) = group(node) else { return fallback.regulatorParent(node: node) }
        return GlymurRPMhNames.regulator(compatible: c, node: tree.name(node))?.supply ?? Bytes.empty
    }

    public mutating func drivePin(_ p: DeviceTreeResourcesRef, high: Bool) -> DriverStatus {
        guard p.provider == pinNode else { return fallback.drivePin(p, high: high) }
        return pins?.pointee.drive(line: p.id, high: high) ?? .notReady
    }

    public mutating func readPin(_ p: DeviceTreeResourcesRef) -> Bool? {
        guard p.provider == pinNode else { return fallback.readPin(p) }
        return pins?.pointee.read(line: p.id)
    }

    public mutating func configurePin(_ c: DeviceTreeResourcesPinConfig) -> DriverStatus {
        guard c.provider == pinNode else { return fallback.configurePin(c) }
        guard let pins else { return .notReady }
        let bias: GlymurPinBias?
        switch c.bias {
        case .keep: bias = nil
        case .none: bias = GlymurPinBias.none
        case .down: bias = .down
        case .up: bias = .up
        case .hold: bias = .hold
        }
        let out: Bool? = c.drive == .high ? true : c.drive == .low ? false : nil
        return pins.pointee.applyGlymur(pin: c.pin, function: c.function, bias: bias, milliamps: c.milliamps > 0 ? c.milliamps : nil,
                                        output: out, input: c.drive == .input)
    }

    func path(_ a: DeviceTreeResourcesRef, _ b: DeviceTreeResourcesRef) -> GlymurBusPath? {
        guard let x = tree.string(a.provider, "compatible"), let y = tree.string(b.provider, "compatible") else { return nil }
        return GlymurBusPath.find(from: x, a.id, to: y, b.id)
    }

    /// The path behind an `interconnect-names` entry of `node`, for
    /// drivers that vote through `GlymurRPMh` themselves.
    public func busPath(_ node: Int, named name: StaticString = "") -> GlymurBusPath? {
        guard node >= 0, node < tree.count, let i = tree.resourceIndex(node, "interconnect-names", Bytes.view(name)),
              case .found(let a) = tree.resourceSpec(node, "interconnects", "#interconnect-cells", i * 2),
              case .found(let b) = tree.resourceSpec(node, "interconnects", "#interconnect-cells", i * 2 + 1) else { return nil }
        return path(a, b)
    }

    public mutating func setBus(from a: DeviceTreeResourcesRef, to b: DeviceTreeResourcesRef, on: Bool) -> DriverStatus {
        guard let path = path(a, b) else { return fallback.setBus(from: a, to: b, on: on) }
        guard let rpmh else { return .notReady }
        return on ? rpmh.pointee.hold(path) : rpmh.pointee.release(path)
    }

    public mutating func delay(microseconds: UInt64) { timer.delay(microseconds: microseconds) }
}
