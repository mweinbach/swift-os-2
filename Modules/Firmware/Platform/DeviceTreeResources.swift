import SwiftOSDriverCore

/// One entry of a `<&provider id ...>` list.
public struct DeviceTreeResourcesRef: Equatable {
    /// Index of the provider node in the tree.
    public var provider: Int
    /// First argument cell, or 0 when the provider takes none.
    public var id: UInt32
    /// Second argument cell, which holds the flags of a GPIO.
    public var extra: UInt32
    public var cells: Int

    public init(provider: Int, id: UInt32 = 0, extra: UInt32 = 0, cells: Int = 1) {
        self.provider = provider; self.id = id; self.extra = extra; self.cells = cells
    }
}

public enum DeviceTreeResourcesBias: UInt8 { case keep, none, down, up, hold }
public enum DeviceTreeResourcesDrive: UInt8 { case keep, input, low, high }

/// Settings for one pin from a `pinctrl-N` state.
public struct DeviceTreeResourcesPinConfig {
    public var provider: Int
    /// The node that holds the settings, for properties not decoded here.
    public var node: Int
    public var pin: UnsafeRawBufferPointer
    /// Empty when the state keeps the current function.
    public var function: UnsafeRawBufferPointer
    public var bias = DeviceTreeResourcesBias.keep
    /// Zero when the state keeps the current strength.
    public var milliamps: UInt8 = 0
    public var drive = DeviceTreeResourcesDrive.keep
}

/// Routes resolved resources to the controllers that own them. The kernel
/// implements this. Switching calls arrive once per holder, so controllers
/// behind shared clocks and domains must count their users.
public protocol DeviceTreeResourcesPlatform {
    mutating func setClock(_ clock: DeviceTreeResourcesRef, on: Bool) -> DriverStatus
    mutating func clockRate(_ clock: DeviceTreeResourcesRef) -> UInt64?
    mutating func setClockRate(_ clock: DeviceTreeResourcesRef, hertz: UInt64) -> UInt64?
    /// `input` is the position of `parent` in the provider's own `clocks`.
    mutating func setClockParent(_ clock: DeviceTreeResourcesRef, parent: DeviceTreeResourcesRef, input: Int?) -> DriverStatus
    /// Space-separated supply names on the provider node that this clock needs.
    mutating func clockSupplies(_ clock: DeviceTreeResourcesRef) -> UnsafeRawBufferPointer

    mutating func setReset(_ reset: DeviceTreeResourcesRef, asserted: Bool) -> DriverStatus

    mutating func setPowerDomain(_ domain: DeviceTreeResourcesRef, on: Bool) -> DriverStatus
    /// Called with the highest level any holder of the domain asks for.
    mutating func setPerformanceLevel(_ domain: DeviceTreeResourcesRef, level: UInt32) -> DriverStatus
    /// A device asked to turn off a domain it never turned on.
    mutating func dropIdleDomain(_ domain: DeviceTreeResourcesRef) -> DriverStatus

    /// Switches a regulator that is not a `regulator-fixed`. Calls are
    /// already combined across users.
    mutating func setRegulator(node: Int, limits: RegulatorLimits, on: Bool) -> DriverStatus
    mutating func setRegulatorVoltage(node: Int, limits: RegulatorLimits, minimumMicrovolts: UInt32, maximumMicrovolts: UInt32) -> DriverStatus
    /// Name of the `*-supply` on the regulator's parent node that feeds it.
    mutating func regulatorParent(node: Int) -> UnsafeRawBufferPointer

    /// Makes the pin an output at this electrical level.
    mutating func drivePin(_ pin: DeviceTreeResourcesRef, high: Bool) -> DriverStatus
    mutating func readPin(_ pin: DeviceTreeResourcesRef) -> Bool?
    mutating func configurePin(_ config: DeviceTreeResourcesPinConfig) -> DriverStatus

    mutating func setBus(from: DeviceTreeResourcesRef, to: DeviceTreeResourcesRef, on: Bool) -> DriverStatus
    mutating func delay(microseconds: UInt64)
}

public extension DeviceTreeResourcesPlatform {
    mutating func setClockParent(_ clock: DeviceTreeResourcesRef, parent: DeviceTreeResourcesRef, input: Int?) -> DriverStatus { .unsupported }
    mutating func clockSupplies(_ clock: DeviceTreeResourcesRef) -> UnsafeRawBufferPointer { Bytes.empty }
    mutating func setPerformanceLevel(_ domain: DeviceTreeResourcesRef, level: UInt32) -> DriverStatus { .unsupported }
    mutating func dropIdleDomain(_ domain: DeviceTreeResourcesRef) -> DriverStatus { .success }
    mutating func setRegulator(node: Int, limits: RegulatorLimits, on: Bool) -> DriverStatus { .unsupported }
    mutating func setRegulatorVoltage(node: Int, limits: RegulatorLimits, minimumMicrovolts: UInt32, maximumMicrovolts: UInt32) -> DriverStatus { .unsupported }
    mutating func regulatorParent(node: Int) -> UnsafeRawBufferPointer { Bytes.empty }
    mutating func setBus(from: DeviceTreeResourcesRef, to: DeviceTreeResourcesRef, on: Bool) -> DriverStatus { .unsupported }
    mutating func delay(microseconds: UInt64) {}
}

enum DeviceTreeResourcesLookup {
    case found(DeviceTreeResourcesRef)
    case absent
    case broken
}

// MARK: Tree helpers

extension DeviceTreeIndex {
    func resourceSpec(_ list: UnsafeRawBufferPointer, _ cells: StaticString, _ index: Int) -> DeviceTreeResourcesLookup {
        var o = 0, i = 0
        while o < list.count {
            guard let h = Bytes.be32(list, o) else { return .broken }
            o += 4
            if h == 0 {
                if i == index { return .absent }
                i += 1
                continue
            }
            guard let owner = node(phandle: h) else { return .broken }
            let n = Int(cell(owner, cells) ?? 0)
            guard n <= 8, Bytes.fits(list.count, at: o, length: n * 4) else { return .broken }
            if i == index {
                return .found(DeviceTreeResourcesRef(provider: owner, id: n > 0 ? Bytes.r32be(list, o) : 0,
                                                     extra: n > 1 ? Bytes.r32be(list, o + 4) : 0, cells: n))
            }
            o += n * 4
            i += 1
        }
        return .absent
    }

    func resourceSpec(_ node: Int, _ key: StaticString, _ cells: StaticString, _ index: Int) -> DeviceTreeResourcesLookup {
        guard let l = property(node, key) else { return .absent }
        return resourceSpec(l, cells, index)
    }

    @inline(never)
    func resourceCount(_ node: Int, _ key: StaticString, _ cells: StaticString) -> Int {
        guard let l = property(node, key) else { return 0 }
        var o = 0, i = 0
        while let h = Bytes.be32(l, o) {
            o += 4
            if h != 0 {
                guard let owner = self.node(phandle: h) else { break }
                let n = Int(cell(owner, cells) ?? 0)
                guard n <= 8, Bytes.fits(l.count, at: o, length: n * 4) else { break }
                o += n * 4
            }
            i += 1
        }
        return i
    }

    /// Position of `name` in a names list. An empty name means the first.
    func resourceIndex(_ node: Int, _ key: StaticString, _ name: UnsafeRawBufferPointer) -> Int? {
        if name.count == 0 { return 0 }
        guard let l = property(node, key) else { return nil }
        var i = 0
        while let s = StringList.item(l, i) {
            if Bytes.equal(s, name) { return i }
            i += 1
        }
        return nil
    }

    /// The `<name><suffix>` property, or the bare one when `name` is empty.
    func resourceProperty(_ node: Int, _ name: UnsafeRawBufferPointer, _ suffix: StaticString,
                          bare: StaticString? = nil) -> UnsafeRawBufferPointer? {
        let s = Bytes.view(suffix)
        var found: UnsafeRawBufferPointer?
        forEachProperty(node) { k, v in
            if name.count == 0 {
                if let b = bare, Bytes.equal(k, b) { found = v; return false }
            } else if k.count == name.count + s.count && Bytes.equal(Bytes.part(k, 0, name.count), name)
                        && Bytes.equal(Bytes.rest(k, from: name.count), s) {
                found = v; return false
            }
            return true
        }
        return found
    }

    /// The `index`th `*-supply` property of a node.
    func resourceSupply(_ node: Int, _ index: Int) -> (name: UnsafeRawBufferPointer, value: UnsafeRawBufferPointer)? {
        var i = 0
        var found: (name: UnsafeRawBufferPointer, value: UnsafeRawBufferPointer)?
        forEachProperty(node) { k, v in
            guard k.count > 7 && Bytes.hasSuffix(k, "-supply") else { return true }
            if i == index { found = (Bytes.part(k, 0, k.count - 7), v); return false }
            i += 1
            return true
        }
        return found
    }

    func resourceSupplyIndex(_ node: Int, _ name: UnsafeRawBufferPointer) -> Int? {
        var i = 0
        while let s = resourceSupply(node, i) {
            if name.count == 0 || Bytes.equal(s.name, name) { return i }
            i += 1
        }
        return nil
    }

    func resourceTarget(_ v: UnsafeRawBufferPointer?) -> Int? {
        guard let v, v.count >= 4 else { return nil }
        return node(phandle: Bytes.r32be(v, 0))
    }

    func resourcePin(_ node: Int, _ name: UnsafeRawBufferPointer, _ index: Int) -> DeviceTreeResourcesLookup {
        guard let l = resourceProperty(node, name, "-gpios", bare: "gpios") ?? resourceProperty(node, name, "-gpio", bare: "gpio")
        else { return .absent }
        return resourceSpec(l, "#gpio-cells", index)
    }

    func resourcePinState(_ node: Int, _ index: Int) -> UnsafeRawBufferPointer? {
        guard index >= 0, index < 100 else { return nil }
        var found: UnsafeRawBufferPointer?
        forEachProperty(node) { k, v in
            guard k.count > 8, k.count <= 10, Bytes.hasPrefix(k, "pinctrl-") else { return true }
            var n = 0, i = 8
            while i < k.count {
                guard k[i] >= 48 && k[i] <= 57 else { return true }
                n = n * 10 + Int(k[i] - 48); i += 1
            }
            if n == index { found = v; return false }
            return true
        }
        return found
    }

    func resourceContains(_ outer: Int, _ inner: Int) -> Bool { inner >= outer && inner < Int(nodes[outer].end) }

    /// The `k`th domain that powers provider `provider`.
    @inline(never)
    func resourceParentDomain(_ provider: Int, _ k: Int) -> DeviceTreeResourcesRef? {
        if case .found(let p) = resourceSpec(provider, "power-domains", "#power-domain-cells", k), p.provider != provider { return p }
        return nil
    }

    /// Settings of one pin configuration node and the pins they apply to.
    func resourcePinConfig(_ n: Int, _ provider: Int) -> (pins: UnsafeRawBufferPointer, config: DeviceTreeResourcesPinConfig, valid: Bool)? {
        guard let pins = property(n, "pins") ?? property(n, "groups") else { return nil }
        var c = DeviceTreeResourcesPinConfig(provider: provider, node: n, pin: Bytes.empty, function: Bytes.empty)
        var bias = 0, valid = true
        forEachProperty(n) { k, v in
            func rank(_ b: DeviceTreeResourcesBias, _ r: Int) { if r > bias { bias = r; c.bias = b } }
            if Bytes.equal(k, "function") { c.function = StringList.item(v, 0) ?? Bytes.empty }
            else if Bytes.equal(k, "bias-disable") { rank(.none, 4) }
            else if Bytes.equal(k, "bias-pull-up") { rank(.up, 3) }
            else if Bytes.equal(k, "bias-pull-down") { rank(.down, 2) }
            else if Bytes.equal(k, "bias-bus-hold") { rank(.hold, 1) }
            else if Bytes.equal(k, "drive-strength"), let m = Bytes.be32(v, 0) {
                if m > 255 { valid = false } else { c.milliamps = UInt8(m) }
            }
            else if Bytes.equal(k, "output-high") { c.drive = .high }
            else if Bytes.equal(k, "output-low") { if c.drive != .high { c.drive = .low } }
            else if (Bytes.equal(k, "input-enable") || Bytes.equal(k, "output-disable")) && c.drive == .keep { c.drive = .input }
            return true
        }
        return (pins, c, valid)
    }
}

public extension DeviceTreeIndex {
    /// The clock, reset, or domain a device names. Useful for reaching a
    /// controller directly.
    func resourceClock(_ node: Int, named name: StaticString) -> DeviceTreeResourcesRef? {
        guard node >= 0, node < count, let i = resourceIndex(node, "clock-names", Bytes.view(name)),
              case .found(let r) = resourceSpec(node, "clocks", "#clock-cells", i) else { return nil }
        return r
    }

    func resourceGPIO(_ node: Int, named name: StaticString, index: Int = 0) -> (ref: DeviceTreeResourcesRef, activeLow: Bool)? {
        guard node >= 0, node < count, case .found(let r) = resourcePin(node, Bytes.view(name), index) else { return nil }
        return (r, r.extra & 1 != 0)
    }

    /// Voltage limits and always-on flag of a regulator node. A missing
    /// maximum means no upper limit.
    func resourceLimits(_ node: Int) -> RegulatorLimits {
        guard node >= 0, node < count else { return RegulatorLimits(minimum: 0, maximum: 0) }
        let lo = cell(node, "regulator-min-microvolt") ?? 0
        let hi = cell(node, "regulator-max-microvolt") ?? UInt32.max
        return RegulatorLimits(minimum: lo, maximum: hi, alwaysOn: has(node, "regulator-always-on"))
    }
}

// MARK: Shared state

public struct DeviceTreeResourcesFault {
    public var status = DriverStatus.success
    public var what: StaticString = "none"
    public var device = -1
    public var provider = -1
    public var id: UInt32 = 0
    public var count = 0
}

struct DeviceTreeResourcesDevice {
    var node: Int
    var clocks = BitSet64()
    var domains = BitSet64()
    var supplies = BitSet64()
    var buses = BitSet64()
    var prepared = false
    var tuned: UInt64 = 0
}

struct DeviceTreeResourcesSupply {
    var node: Int
    var users = 0
    var seen = false
    var kept = false
    var live = false
}

struct DeviceTreeResourcesLevel {
    var domain: DeviceTreeResourcesRef
    var holder: Int
    var level: UInt32
}

/// State that every device on one tree shares: the platform, regulators,
/// and performance levels. Lives at a stable address.
public struct DeviceTreeResourcesHub<P: DeviceTreeResourcesPlatform> {
    public let tree: DeviceTreeIndex
    public var platform: P
    /// Fixed regulators found on, or marked `regulator-boot-on`, stay on.
    public var keepInherited: Bool
    /// Applies `assigned-clocks` the first time a device is used.
    public var autoAssign = true
    /// Holds the node's bus votes while any of its clocks or domains is on.
    public var autoBus = true
    public internal(set) var fault = DeviceTreeResourcesFault()
    var devices: FixedList<DeviceTreeResourcesDevice>
    var supplies: FixedList<DeviceTreeResourcesSupply>
    var levels: FixedList<DeviceTreeResourcesLevel>
    var woken = [16 of Int](repeating: -1)

    public static func storage(devices: Int = 128) -> Int {
        1024 + MemoryLayout<DeviceTreeResourcesHub>.stride + devices * MemoryLayout<DeviceTreeResourcesDevice>.stride
            + 96 * MemoryLayout<DeviceTreeResourcesSupply>.stride + 128 * MemoryLayout<DeviceTreeResourcesLevel>.stride
    }

    public static func make(tree: DeviceTreeIndex, platform: P, arena: inout StorageArena, devices: Int = 128,
                            keepInherited: Bool = true) -> UnsafeMutablePointer<DeviceTreeResourcesHub>? {
        guard devices > 0, devices <= 4096 else { return nil }
        let h = DeviceTreeResourcesHub(tree: tree, platform: platform, keepInherited: keepInherited,
                                       devices: FixedList(arena.table(DeviceTreeResourcesDevice.self, devices)),
                                       supplies: FixedList(arena.table(DeviceTreeResourcesSupply.self, 96)),
                                       levels: FixedList(arena.table(DeviceTreeResourcesLevel.self, 128)))
        guard !arena.exhausted else { return nil }
        return arena.place(h)
    }

    @discardableResult
    mutating func note(_ s: DriverStatus, _ what: StaticString, _ device: Int, _ r: DeviceTreeResourcesRef? = nil) -> DriverStatus {
        if s != .success {
            fault.status = s; fault.what = what; fault.device = device
            fault.provider = r?.provider ?? -1; fault.id = r?.id ?? 0; fault.count += 1
        }
        return s
    }

    public func describe(into w: inout TextWriter) {
        w.text("resources"); w.kv("devices", devices.count); w.kv("supplies", supplies.count); w.byte(10)
        var i = 0
        while i < supplies.count {
            let s = supplies[i]
            w.text("supply "); w.sanitized(tree.string(s.node, "regulator-name") ?? tree.name(s.node))
            w.text(s.live ? " on" : " off"); w.kv("users", s.users)
            if s.kept { w.text(" kept") }
            w.byte(10)
            i += 1
        }
        if fault.count > 0 {
            w.text("resource-fault"); w.kv("what", fault.what); w.kv("status", fault.status.label)
            if fault.device >= 0 { w.kv("device", bytes: tree.name(fault.device)) }
            if fault.provider >= 0 { w.kv("provider", bytes: tree.name(fault.provider)); w.kv("id", UInt64(fault.id)) }
            w.kv("count", fault.count); w.byte(10)
        }
    }

    // MARK: Clocks

    func fixedRate(_ r: DeviceTreeResourcesRef) -> UInt64? {
        tree.isCompatible(r.provider, "fixed-clock") ? UInt64(tree.cell(r.provider, "clock-frequency") ?? 0) : nil
    }

    /// Calls `body` for each supply a clock needs, stopping at a failure.
    mutating func eachClockSupply(_ r: DeviceTreeResourcesRef, _ on: Bool, limit: Int = .max) -> (DriverStatus, Int) {
        let all = platform.clockSupplies(r)
        var o = 0, n = 0
        while o < all.count && n < limit {
            var e = o
            while e < all.count && all[e] != 32 { e += 1 }
            if e > o {
                if let t = tree.resourceTarget(tree.resourceProperty(r.provider, Bytes.part(all, o, e - o), "-supply")) {
                    let s = on ? takeSupply(t, 0) : dropSupply(t, 0)
                    if s != .success && on { return (s, n) }
                }
                n += 1
            }
            o = e + 1
        }
        return (.success, n)
    }

    /// Powers the rails of a controller before its registers are used.
    /// They stay on, since other devices may rely on the same controller.
    mutating func wake(_ provider: Int) -> DriverStatus {
        var i = 0
        while i < 16 && woken[i] >= 0 {
            if woken[i] == provider { return .success }
            i += 1
        }
        let n = tree.resourceCount(provider, "power-domains", "#power-domain-cells")
        var k = 0
        while k < n {
            if case .found(let d) = tree.resourceSpec(provider, "power-domains", "#power-domain-cells", k), d.provider != provider {
                var s = applyRequired(provider, d, holder: -1 - provider, raiseOnly: true)
                if s == .success { s = switchDomain(d, true, 0) }
                if s != .success && s != .unsupported {
                    while k > 0 {
                        k -= 1
                        if case .found(let q) = tree.resourceSpec(provider, "power-domains", "#power-domain-cells", k), q.provider != provider {
                            _ = switchDomain(q, false, 0)
                        }
                    }
                    return s
                }
            }
            k += 1
        }
        if i < 16 { woken[i] = provider }
        return .success
    }

    mutating func switchClock(_ r: DeviceTreeResourcesRef, _ on: Bool) -> DriverStatus {
        if fixedRate(r) != nil { return .success }
        if on {
            let w = wake(r.provider)
            if w != .success { return w }
        }
        if !on {
            let s = platform.setClock(r, on: false)
            _ = eachClockSupply(r, false)
            return s
        }
        let (s, n) = eachClockSupply(r, true)
        guard s == .success else { _ = eachClockSupply(r, false, limit: n); return s }
        let c = platform.setClock(r, on: true)
        if c != .success { _ = eachClockSupply(r, false) }
        return c
    }

    mutating func rate(_ r: DeviceTreeResourcesRef) -> UInt64? {
        if let f = fixedRate(r) { return f > 0 ? f : nil }
        guard wake(r.provider) == .success else { return nil }
        return platform.clockRate(r)
    }

    mutating func tune(_ r: DeviceTreeResourcesRef, _ hz: UInt64) -> UInt64? {
        if let f = fixedRate(r) { return f == hz && f > 0 ? f : nil }
        guard wake(r.provider) == .success else { return nil }
        return platform.setClockRate(r, hertz: hz)
    }

    mutating func assign(_ node: Int) -> DriverStatus {
        guard let list = tree.property(node, "assigned-clocks") else { return .success }
        let parents = tree.property(node, "assigned-clock-parents")
        let rates = tree.property(node, "assigned-clock-rates")
        let wide = tree.property(node, "assigned-clock-rates-u64")
        var worst = DriverStatus.success, i = 0
        let total = tree.resourceCount(node, "assigned-clocks", "#clock-cells")
        while i < total {
            defer { i += 1 }
            guard case .found(let c) = tree.resourceSpec(list, "#clock-cells", i) else { continue }
            let w = wake(c.provider)
            if w != .success { return note(w, "assigned-power", node, c) }
            if let parents, case .found(let p) = tree.resourceSpec(parents, "#clock-cells", i) {
                var input: Int?
                if let own = tree.property(c.provider, "clocks") {
                    tree.forEachSpecifier(own, cells: "#clock-cells") { k, owner, args in
                        if input == nil && owner == p.provider && (args.count < 4 ? 0 : Bytes.r32be(args, 0)) == p.id { input = k }
                    }
                }
                let a = platform.setClockParent(c, parent: p, input: input)
                let s = note(a, "assigned-parent", node, c)
                if s != .success && worst == .success { worst = s }
            }
            var hz: UInt64 = 0
            if let wide { hz = Bytes.be64(wide, i * 8) ?? 0 } else if let rates { hz = UInt64(Bytes.r32be(rates, i * 4)) }
            if hz > 0 && tune(c, hz) == nil {
                note(.unsupported, "assigned-rate", node, c)
                if worst == .success { worst = .unsupported }
            }
        }
        return worst
    }

    // MARK: Domains

    mutating func switchDomain(_ r: DeviceTreeResourcesRef, _ on: Bool, _ depth: Int) -> DriverStatus {
        guard depth < 4 else { return .invalidArgument }
        let above = tree.resourceCount(r.provider, "power-domains", "#power-domain-cells")
        func parent(_ k: Int) -> DeviceTreeResourcesRef? { tree.resourceParentDomain(r.provider, k) }
        var k = 0
        if on {
            // The provider's own rails come up first.
            while k < above {
                if let p = parent(k) {
                    let s = switchDomain(p, true, depth + 1)
                    // Idle states above a provider, such as the system
                    // domain over RPMh, need no controller.
                    if s != .success && s != .unsupported {
                        while k > 0 { k -= 1; if let q = parent(k) { _ = switchDomain(q, false, depth + 1) } }
                        return s
                    }
                }
                k += 1
            }
            let s = platform.setPowerDomain(r, on: true)
            if s == .success { return s }
            while k > 0 { k -= 1; if let q = parent(k) { _ = switchDomain(q, false, depth + 1) } }
            return s
        }
        let s = platform.setPowerDomain(r, on: false)
        k = above
        while k > 0 { k -= 1; if let q = parent(k) { _ = switchDomain(q, false, depth + 1) } }
        return s
    }

    /// The domain at or above `r` whose provider owns operating point `opp`.
    func owner(of opp: Int, from r: DeviceTreeResourcesRef, _ depth: Int) -> DeviceTreeResourcesRef? {
        if tree.resourceContains(r.provider, opp) { return r }
        guard depth < 4 else { return nil }
        var k = 0
        let n = tree.resourceCount(r.provider, "power-domains", "#power-domain-cells")
        while k < n {
            if let p = tree.resourceParentDomain(r.provider, k), let o = owner(of: opp, from: p, depth + 1) { return o }
            k += 1
        }
        return nil
    }

    mutating func require(_ r: DeviceTreeResourcesRef, holder: Int, level: UInt32, raiseOnly: Bool = false) -> DriverStatus {
        let mine = levels.firstIndex { $0.domain == r && $0.holder == holder }
        var old = level
        if let mine {
            old = levels[mine].level
            if old == level || (raiseOnly && old > level) { return .success }
            levels[mine].level = level
        } else if !levels.append(DeviceTreeResourcesLevel(domain: r, holder: holder, level: level)) { return .exhausted }
        let s = platform.setPerformanceLevel(r, level: highest(r))
        if s != .success {
            if let mine { levels[mine].level = old } else { levels.remove(at: levels.count - 1) }
            return s == .unsupported ? .success : s
        }
        return .success
    }

    func highest(_ r: DeviceTreeResourcesRef) -> UInt32 {
        var m: UInt32 = 0, i = 0
        while i < levels.count { if levels[i].domain == r { m = max(m, levels[i].level) }; i += 1 }
        return m
    }

    mutating func unrequire(_ r: DeviceTreeResourcesRef, holder: Int, _ depth: Int) {
        if let i = levels.firstIndex({ $0.domain == r && $0.holder == holder }) {
            levels.swapRemove(i)
            _ = platform.setPerformanceLevel(r, level: highest(r))
        }
        guard depth < 4 else { return }
        var k = 0
        while levels.count > 0, let p = tree.resourceParentDomain(r.provider, k) {
            unrequire(p, holder: holder, depth + 1)
            k += 1
        }
    }

    /// Applies the `required-opps` of `node` that concern domain `r`.
    mutating func applyRequired(_ node: Int, _ r: DeviceTreeResourcesRef, holder: Int, raiseOnly: Bool = false) -> DriverStatus {
        guard let l = tree.property(node, "required-opps") else { return .success }
        var o = 0
        while let h = Bytes.be32(l, o) {
            o += 4
            guard let opp = tree.node(phandle: h), let level = tree.cell(opp, "opp-level"),
                  let d = owner(of: opp, from: r, 0) else { continue }
            let s = require(d, holder: holder, level: level, raiseOnly: raiseOnly)
            if s != .success { return s }
        }
        return .success
    }

    /// Raises the rail of a device's first domain to what `hz` needs.
    mutating func applyOperatingPoint(_ node: Int, _ hz: UInt64, holder: Int) -> DriverStatus {
        guard let table = tree.reference(node, "operating-points-v2"),
              case .found(let r) = tree.resourceSpec(node, "power-domains", "#power-domain-cells", 0) else { return .success }
        var best = -1, bestHz = UInt64.max, top = -1, topHz: UInt64 = 0
        tree.forEachChild(table) { c in
            guard tree[c].enabled, let f = tree.number(c, "opp-hz") else { return }
            if f >= hz && f < bestHz { best = c; bestHz = f }
            if f >= topHz { top = c; topHz = f }
        }
        let opp = best >= 0 ? best : top
        guard opp >= 0 else { return .success }
        if tree.has(opp, "required-opps") { return applyRequired(opp, r, holder: holder, raiseOnly: true) }
        if let level = tree.cell(opp, "opp-level") { return require(r, holder: holder, level: level, raiseOnly: true) }
        return .success
    }

    // MARK: Supplies

    mutating func feeder(_ node: Int) -> Int? {
        if let v = tree.property(node, "vin-supply") { return tree.resourceTarget(v) }
        let name = platform.regulatorParent(node: node)
        guard name.count > 0, let up = tree.parent(node) else { return nil }
        return tree.resourceTarget(tree.resourceProperty(up, name, "-supply"))
    }

    mutating func takeSupply(_ node: Int, _ depth: Int) -> DriverStatus {
        guard depth < 6 else { return .invalidArgument }
        guard tree[node].enabled else { return .notReady }
        var i = supplies.firstIndex { $0.node == node } ?? -1
        if i < 0 {
            guard supplies.append(DeviceTreeResourcesSupply(node: node)) else { return .exhausted }
            i = supplies.count - 1
        }
        if supplies[i].users > 0 { supplies[i].users += 1; return .success }
        if !supplies[i].live {
            let up = feeder(node)
            if let up {
                let s = takeSupply(up, depth + 1)
                if s != .success { return s }
            }
            let s = powerSupply(i)
            if s != .success {
                if let up { _ = dropSupply(up, depth + 1) }
                return s
            }
            supplies[i].live = true
        }
        supplies[i].users = 1
        return .success
    }

    mutating func powerSupply(_ i: Int) -> DriverStatus {
        let node = supplies[i].node, limits = tree.resourceLimits(node)
        let boot = tree.has(node, "regulator-boot-on")
        guard tree.isCompatible(node, "regulator-fixed") else {
            let s = platform.setRegulator(node: node, limits: limits, on: true)
            if s == .success && limits.alwaysOn { supplies[i].kept = true }
            return s
        }
        let high = tree.has(node, "enable-active-high")
        switch tree.resourcePin(node, Bytes.empty, 0) {
        case .broken: return .invalidArgument
        case .absent: return .success
        case .found(let pin):
            if !supplies[i].seen {
                supplies[i].seen = true
                let was = platform.readPin(pin)
                supplies[i].kept = limits.alwaysOn || (keepInherited && (boot || was == high))
            }
            var s = DriverStatus.success
            if let state = tree.resourcePinState(node, tree.resourceIndex(node, "pinctrl-names", Bytes.view("default")) ?? 0) {
                s = applyPins(state, node)
            }
            if s == .success { s = platform.drivePin(pin, high: high) }
            // Firmware already turned on a boot regulator whose pin we cannot reach.
            if s == .unsupported && (boot || limits.alwaysOn) { supplies[i].kept = true; return .success }
            guard s == .success else { return s }
            let wait = tree.cell(node, "startup-delay-us") ?? 0
            if wait > 0 { platform.delay(microseconds: UInt64(min(wait, 1_000_000))) }
            return .success
        }
    }

    mutating func dropSupply(_ node: Int, _ depth: Int) -> DriverStatus {
        guard depth < 6, let i = supplies.firstIndex({ $0.node == node }), supplies[i].users > 0 else { return .success }
        supplies[i].users -= 1
        guard supplies[i].users == 0 else { return .success }
        var s = DriverStatus.success
        if !supplies[i].kept {
            if tree.isCompatible(node, "regulator-fixed") {
                if case .found(let pin) = tree.resourcePin(node, Bytes.empty, 0) {
                    s = platform.drivePin(pin, high: !tree.has(node, "enable-active-high"))
                }
            } else { s = platform.setRegulator(node: node, limits: tree.resourceLimits(node), on: false) }
            if s == .success { supplies[i].live = false }
        }
        // A regulator that stays on keeps its feeder.
        if !supplies[i].live, let up = feeder(node) { return dropSupply(up, depth + 1) }
        return s
    }

    mutating func setVoltage(_ node: Int, _ lo: UInt32, _ hi: UInt32) -> DriverStatus {
        guard lo <= hi else { return .invalidArgument }
        let limits = tree.resourceLimits(node)
        guard let v = limits.choose(lo, hi) else { return .invalidArgument }
        if tree.isCompatible(node, "regulator-fixed") { return .success }
        return platform.setRegulatorVoltage(node: node, limits: limits, minimumMicrovolts: v, maximumMicrovolts: min(hi, limits.maximum))
    }

    // MARK: Pins

    mutating func applyPins(_ state: UnsafeRawBufferPointer, _ device: Int) -> DriverStatus {
        guard state.count % 4 == 0 else { return note(.invalidArgument, "pinctrl", device) }
        var o = 0
        while let h = Bytes.be32(state, o) {
            o += 4
            guard let top = tree.node(phandle: h) else { return note(.invalidArgument, "pinctrl", device) }
            var owner = tree.parent(top)
            while let p = owner, !tree.has(p, "compatible") { owner = tree.parent(p) }
            guard let provider = owner else { return note(.invalidArgument, "pinctrl", device) }
            var n = top
            while n < Int(tree[top].end) {
                let s = applyPinNode(n, provider)
                if s != .success { return note(s, "pinctrl", device, DeviceTreeResourcesRef(provider: provider)) }
                n += 1
            }
        }
        return .success
    }

    mutating func applyPinNode(_ n: Int, _ provider: Int) -> DriverStatus {
        guard let (pins, config, valid) = tree.resourcePinConfig(n, provider) else { return .success }
        guard valid else { return .invalidArgument }
        var c = config
        var i = 0
        while let p = StringList.item(pins, i) {
            c.pin = p
            let s = platform.configurePin(c)
            if s != .success { return s }
            i += 1
        }
        return .success
    }
}

// MARK: Per-device view

/// The resources of one device tree node. Each resource is held at most
/// once per node, so repeating a request has no effect. Resources the node
/// does not describe report `.unsupported`.
public struct DeviceTreeResources<P: DeviceTreeResourcesPlatform>: DeviceResources {
    public let hub: UnsafeMutablePointer<DeviceTreeResourcesHub<P>>
    public let node: Int
    let slot: Int

    /// Asking twice for the same node returns a view of the same state.
    public init?(hub: UnsafeMutablePointer<DeviceTreeResourcesHub<P>>, node: Int) {
        guard node >= 0, node < hub.pointee.tree.count else { return nil }
        self.hub = hub; self.node = node
        if let i = hub.pointee.devices.firstIndex({ $0.node == node }) { slot = i; return }
        guard hub.pointee.devices.append(DeviceTreeResourcesDevice(node: node)) else { return nil }
        slot = hub.pointee.devices.count - 1
    }

    var tree: DeviceTreeIndex { hub.pointee.tree }

    /// Applies `assigned-clocks`, `assigned-clock-parents`, and
    /// `assigned-clock-rates`.
    @discardableResult
    public func applyAssignedClocks() -> DriverStatus {
        hub.pointee.devices[slot].prepared = true
        return hub.pointee.assign(node)
    }

    func prepare() {
        // A failed assignment is recorded; the device may still work.
        if hub.pointee.autoAssign && !hub.pointee.devices[slot].prepared { applyAssignedClocks() }
    }

    enum Kind { case clock, reset, domain }

    func find(_ k: Kind, _ name: UnsafeRawBufferPointer) -> (Int, DeviceTreeResourcesLookup) {
        let list: StaticString, names: StaticString, cells: StaticString
        switch k {
        case .clock: list = "clocks"; names = "clock-names"; cells = "#clock-cells"
        case .reset: list = "resets"; names = "reset-names"; cells = "#reset-cells"
        case .domain: list = "power-domains"; names = "power-domain-names"; cells = "#power-domain-cells"
        }
        guard let l = tree.property(node, list), let i = tree.resourceIndex(node, names, name) else { return (0, .absent) }
        return (i, tree.resourceSpec(l, cells, i))
    }

    @discardableResult
    func note(_ s: DriverStatus, _ what: StaticString, _ r: DeviceTreeResourcesRef? = nil) -> DriverStatus {
        s == .success ? s : hub.pointee.note(s, what, node, r)
    }

    func missing(_ l: DeviceTreeResourcesLookup, _ what: StaticString) -> DriverStatus {
        if case .broken = l { return hub.pointee.note(.invalidArgument, what, node) }
        return .unsupported
    }

    // MARK: Clocks

    public func setClock(_ name: StaticString, on: Bool) -> DriverStatus { setClock(named: Bytes.view(name), on: on) }

    public func setClock(named name: UnsafeRawBufferPointer, on: Bool) -> DriverStatus {
        let (i, l) = find(.clock, name)
        guard case .found(let r) = l else { return missing(l, "clock") }
        return setClock(i, r, on)
    }

    func setClock(_ i: Int, _ r: DeviceTreeResourcesRef, _ on: Bool) -> DriverStatus {
        guard i < 64 else { return hub.pointee.note(.exhausted, "clock", node, r) }
        if on { prepare() }
        guard hub.pointee.devices[slot].clocks.contains(i) != on else { return .success }
        let s = note(hub.pointee.switchClock(r, on), "clock", r)
        if on { if s == .success { hub.pointee.devices[slot].clocks.insert(i) } }
        else { hub.pointee.devices[slot].clocks.remove(i) }
        followBuses()
        return s
    }

    func followBuses() {
        guard hub.pointee.autoBus else { return }
        let d = hub.pointee.devices[slot]
        let active = d.clocks.first != nil || d.domains.first != nil
        // A failed vote is recorded; the device may still work.
        if active != (d.buses.first != nil) { _ = setBuses(on: active) }
    }

    public var clockCount: Int { tree.resourceCount(node, "clocks", "#clock-cells") }

    public func setClock(index i: Int, on: Bool) -> DriverStatus {
        let l = tree.resourceSpec(node, "clocks", "#clock-cells", i)
        guard case .found(let r) = l else { return missing(l, "clock") }
        return setClock(i, r, on)
    }

    /// Switches every clock of the node, for nodes without `clock-names`.
    public func setAllClocks(on: Bool) -> DriverStatus {
        let n = clockCount
        var taken = BitSet64(), worst = DriverStatus.success, i = 0
        while i < n {
            let k = on ? i : n - 1 - i
            i += 1
            guard case .found(let r) = tree.resourceSpec(node, "clocks", "#clock-cells", k),
                  hub.pointee.devices[slot].clocks.contains(k) != on else { continue }
            let s = setClock(k, r, on)
            if s == .success { taken.insert(k); continue }
            if !on { worst = s; continue }
            var j = k - 1
            while j >= 0 { if taken.contains(j) { _ = setClock(index: j, on: false) }; j -= 1 }
            return s
        }
        return worst
    }

    public func clock(_ name: StaticString) -> DeviceTreeResourcesRef? { tree.resourceClock(node, named: name) }

    public func clockRate(_ name: StaticString) -> UInt64? {
        guard case .found(let r) = find(.clock, Bytes.view(name)).1 else { return nil }
        return hub.pointee.rate(r)
    }

    public func setClockRate(_ name: StaticString, hertz: UInt64) -> UInt64? {
        guard case .found(let r) = find(.clock, Bytes.view(name)).1, hertz > 0 else { return nil }
        prepare()
        if hertz > hub.pointee.devices[slot].tuned {
            let s = note(hub.pointee.applyOperatingPoint(node, hertz, holder: slot), "opp", r)
            guard s == .success else { return nil }
            hub.pointee.devices[slot].tuned = hertz
        }
        guard let got = hub.pointee.tune(r, hertz) else { hub.pointee.note(.unsupported, "rate", node, r); return nil }
        return got
    }

    // MARK: Resets

    public func setReset(_ name: StaticString, asserted: Bool) -> DriverStatus {
        let l = find(.reset, Bytes.view(name)).1
        guard case .found(let r) = l else { return missing(l, "reset") }
        let w = hub.pointee.wake(r.provider)
        guard w == .success else { return note(w, "reset", r) }
        return note(hub.pointee.platform.setReset(r, asserted: asserted), "reset", r)
    }

    // MARK: Domains

    public func setPowerDomain(_ name: StaticString, on: Bool) -> DriverStatus {
        let (i, l) = find(.domain, Bytes.view(name))
        guard case .found(let r) = l else { return missing(l, "domain") }
        return setDomain(i, r, on)
    }

    func setDomain(_ i: Int, _ r: DeviceTreeResourcesRef, _ on: Bool) -> DriverStatus {
        guard i < 64 else { return hub.pointee.note(.exhausted, "domain", node, r) }
        let held = hub.pointee.devices[slot].domains.contains(i)
        if on {
            if held { return .success }
            var s = hub.pointee.applyRequired(node, r, holder: slot, raiseOnly: true)
            if s == .success { s = hub.pointee.switchDomain(r, true, 0) }
            guard s == .success else {
                hub.pointee.unrequire(r, holder: slot, 0)
                return hub.pointee.note(s, "domain", node, r)
            }
            hub.pointee.devices[slot].domains.insert(i)
            followBuses()
            prepare()
            return .success
        }
        guard held else { return note(hub.pointee.platform.dropIdleDomain(r), "domain", r) }
        hub.pointee.devices[slot].domains.remove(i)
        hub.pointee.unrequire(r, holder: slot, 0)
        hub.pointee.devices[slot].tuned = 0
        followBuses()
        return note(hub.pointee.switchDomain(r, false, 0), "domain", r)
    }

    /// Switches every domain of the node, such as the rails of a clock
    /// controller.
    public func setAllPowerDomains(on: Bool) -> DriverStatus {
        let n = tree.resourceCount(node, "power-domains", "#power-domain-cells")
        var taken = BitSet64(), worst = DriverStatus.success, i = 0
        while i < n {
            let k = on ? i : n - 1 - i
            i += 1
            guard case .found(let r) = tree.resourceSpec(node, "power-domains", "#power-domain-cells", k),
                  hub.pointee.devices[slot].domains.contains(k) != on else { continue }
            let s = setDomain(k, r, on)
            if s == .success { taken.insert(k); continue }
            if !on { worst = s; continue }
            var j = k - 1
            while j >= 0 { if taken.contains(j), case .found(let q) = tree.resourceSpec(node, "power-domains", "#power-domain-cells", j) { _ = setDomain(j, q, false) }; j -= 1 }
            return s
        }
        return worst
    }

    public func setPerformanceLevel(_ name: StaticString, level: UInt32) -> DriverStatus {
        let l = find(.domain, Bytes.view(name)).1
        guard case .found(let r) = l else { return missing(l, "domain") }
        return note(hub.pointee.require(r, holder: slot, level: level), "level", r)
    }

    // MARK: Supplies

    func supply(_ name: UnsafeRawBufferPointer) -> (Int, Int)? {
        guard let i = tree.resourceSupplyIndex(node, name), let s = tree.resourceSupply(node, i),
              let t = tree.resourceTarget(s.value) else { return nil }
        return (i, t)
    }

    public func setSupply(_ name: StaticString, on: Bool) -> DriverStatus { setSupply(named: Bytes.view(name), on: on) }

    public func setSupply(named name: UnsafeRawBufferPointer, on: Bool) -> DriverStatus {
        guard let (i, t) = supply(name) else {
            return tree.resourceSupplyIndex(node, name) == nil ? .unsupported : hub.pointee.note(.invalidArgument, "supply", node)
        }
        guard i < 64 else { return hub.pointee.note(.exhausted, "supply", node) }
        guard hub.pointee.devices[slot].supplies.contains(i) != on else { return .success }
        let r = DeviceTreeResourcesRef(provider: t)
        if on {
            let s = note(hub.pointee.takeSupply(t, 0), "supply", r)
            if s == .success { hub.pointee.devices[slot].supplies.insert(i) }
            return s
        }
        hub.pointee.devices[slot].supplies.remove(i)
        return note(hub.pointee.dropSupply(t, 0), "supply", r)
    }

    public func setSupplyVoltage(_ name: StaticString, minimumMicrovolts: UInt32, maximumMicrovolts: UInt32) -> DriverStatus {
        guard let (_, t) = supply(Bytes.view(name)) else { return .unsupported }
        return note(hub.pointee.setVoltage(t, minimumMicrovolts, maximumMicrovolts), "voltage",
                                DeviceTreeResourcesRef(provider: t))
    }

    public func supplyLimits(_ name: StaticString) -> RegulatorLimits? {
        supply(Bytes.view(name)).map { tree.resourceLimits($0.1) }
    }

    // MARK: Pins

    public func setPin(_ name: StaticString, active: Bool) -> DriverStatus { setPin(name, index: 0, active: active) }

    public func setPin(_ name: StaticString, index: Int, active: Bool) -> DriverStatus {
        let l = tree.resourcePin(node, Bytes.view(name), index)
        guard case .found(let r) = l else { return missing(l, "pin") }
        return note(hub.pointee.platform.drivePin(r, high: active != (r.extra & 1 != 0)), "pin", r)
    }

    public func pin(_ name: StaticString) -> Bool? { pin(name, index: 0) }

    public func pin(_ name: StaticString, index: Int) -> Bool? {
        guard case .found(let r) = tree.resourcePin(node, Bytes.view(name), index), let v = hub.pointee.platform.readPin(r) else { return nil }
        return v != (r.extra & 1 != 0)
    }

    public func selectPins(_ state: StaticString) -> DriverStatus {
        guard let i = tree.resourceIndex(node, "pinctrl-names", Bytes.view(state)), let l = tree.resourcePinState(node, i)
        else { return .unsupported }
        return hub.pointee.applyPins(l, node)
    }

    // MARK: Buses

    /// Holds or drops the platform's default bandwidth vote on every
    /// interconnect path of the node.
    public func setBuses(on: Bool) -> DriverStatus {
        let n = tree.resourceCount(node, "interconnects", "#interconnect-cells") / 2
        var i = 0
        while i < min(n, 64) {
            defer { i += 1 }
            guard hub.pointee.devices[slot].buses.contains(i) != on,
                  case .found(let a) = tree.resourceSpec(node, "interconnects", "#interconnect-cells", i * 2),
                  case .found(let b) = tree.resourceSpec(node, "interconnects", "#interconnect-cells", i * 2 + 1) else { continue }
            let s = hub.pointee.platform.setBus(from: a, to: b, on: on)
            if on {
                if s == .unsupported { continue }
                guard s == .success else { return hub.pointee.note(s, "bus", node, a) }
                hub.pointee.devices[slot].buses.insert(i)
            } else { hub.pointee.devices[slot].buses.remove(i) }
        }
        return .success
    }

    /// Drops everything this node holds.
    public func releaseAll() {
        _ = setAllClocks(on: false)
        while let i = hub.pointee.devices[slot].supplies.first {
            hub.pointee.devices[slot].supplies.remove(i)
            if let s = tree.resourceSupply(node, i), let t = tree.resourceTarget(s.value) { _ = hub.pointee.dropSupply(t, 0) }
        }
        _ = setAllPowerDomains(on: false)
        _ = setBuses(on: false)
    }
}
