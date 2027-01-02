import SwiftOSDriverCore

/// What an early kernel learns from the handoff record and the device tree.
public struct BringUpPlatform {
    public enum TreeState: UInt8 { case absent, valid, malformed }

    public var tree = TreeState.absent
    public var model = UnsafeRawBufferPointer(start: nil, count: 0)
    public var family = SoCFamily.unknown
    public var board = KnownBoard.unknown
    public var cpus = 0
    public var devices = 0
    public var reservedRegions = 0
    public var noMapRegions = 0
    public var noMapBytes: UInt64 = 0
    /// True when the arena touches memory the tree says must stay unmapped.
    public var arenaOverlapsNoMap = false
    public var psci = PSCIConduitKind.none
    public var gicDistributor: UInt64 = 0
    public var gicRedistributor = MMIORange()
    public var serial = MMIORange()

    public var memoryRegions = 0
    public var usableBytes: UInt64 = 0
    public var reservedBytes: UInt64 = 0
    public var runtimeBytes: UInt64 = 0
    public var largestUsable = MMIORange()

    public init() {}

    static func string(_ b: UnsafeRawBufferPointer?) -> UnsafeRawBufferPointer {
        guard let b else { return UnsafeRawBufferPointer(start: nil, count: 0) }
        var n = 0
        while n < b.count && b[n] != 0 { n += 1 }
        return UnsafeRawBufferPointer(start: b.baseAddress, count: n)
    }

    static func matches(_ node: DeviceTreeNode, _ name: StaticString) -> Bool {
        var hit = false
        node.forEachCompatible { c in
            hit = Bytes.equal(c, name)
            return !hit
        }
        return hit
    }

    public init(record: HandoffRecord, memoryMap: EFIMemoryMap?, tree blob: DeviceTreeInventory?, treeGiven: Bool) {
        psci = record.psci
        gicDistributor = record.gicDistributor
        if record.gicRedistributor != 0 { gicRedistributor = MMIORange(base: record.gicRedistributor, length: 0) }

        if let map = memoryMap {
            memoryRegions = map.count
            usableBytes = map.totalBytes(.usable)
            reservedBytes = map.totalBytes(.reserved)
            runtimeBytes = map.totalBytes(.runtime)
            var i = 0
            while i < map.count {
                if let r = map.region(at: i), r.kind == .usable, r.range.length > largestUsable.length {
                    largestUsable = r.range
                }
                i += 1
            }
        }

        guard let t = blob else {
            tree = treeGiven ? .malformed : .absent
            return
        }
        model = Self.string(t.rootProperty("model"))
        family = t.socFamily
        board = t.board
        var p = self
        let arena = record.arena
        let ok = t.forEachNode { node in
            if node.isReservedMemory {
                p.reservedRegions += 1
                if node.noMap {
                    p.noMapRegions += 1
                    p.noMapBytes &+= node.registers.length
                    if node.registers.overlaps(arena) || node.auxiliaryRegisters.overlaps(arena) {
                        p.arenaOverlapsNoMap = true
                    }
                }
                return
            }
            guard node.enabled else { return }
            if node.isCPU { p.cpus += 1; return }
            if node.compatible.count > 0 { p.devices += 1 }
            guard node.registers.isValid else { return }
            if Self.matches(node, "arm,gic-v3") {
                p.gicDistributor = node.registers.base
                p.gicRedistributor = node.auxiliaryRegisters
            } else if !p.serial.isValid && Self.matches(node, "arm,pl011") {
                p.serial = node.registers
            }
        }
        self = p
        tree = ok ? .valid : .malformed
        if !ok { serial = MMIORange() }

        let conduit = Self.string(t.topLevelProperty("psci", "compatible"))
        if Bytes.equal(conduit, "arm,psci-1.0") || Bytes.equal(conduit, "arm,psci-0.2") {
            let method = Self.string(t.topLevelProperty("psci", "method"))
            if Bytes.equal(method, "smc") { psci = .smc }
            else if Bytes.equal(method, "hvc") { psci = .hvc }
        }
    }

    public func write(to w: inout TextWriter) {
        switch tree {
        case .absent: w.line("SWIFTOS:FDT=none")
        case .malformed: w.line("SWIFTOS:FDT=malformed")
        case .valid:
            w.text("SWIFTOS:MODEL="); w.sanitized(model); w.byte(10)
            w.text("SWIFTOS:BOARD="); w.text(board.label); w.text(" soc="); w.line(SoCProfile(family: family).label)
            w.text("SWIFTOS:CPUS="); w.decimal(UInt64(cpus))
            w.text(" devices="); w.decimal(UInt64(devices))
            w.text(" reserved="); w.decimal(UInt64(reservedRegions))
            w.text(" no-map="); w.decimal(UInt64(noMapRegions))
            w.text(" ("); w.decimal(noMapBytes >> 20); w.line(" MiB)")
            if arenaOverlapsNoMap { w.line("SWIFTOS:WARN arena overlaps a no-map region") }
        }
        w.text("SWIFTOS:MEMORY regions="); w.decimal(UInt64(memoryRegions))
        w.text(" usable="); w.decimal(usableBytes >> 20)
        w.text("MiB reserved="); w.decimal(reservedBytes >> 20)
        w.text("MiB runtime="); w.decimal(runtimeBytes >> 20)
        w.text("MiB largest="); w.span(largestUsable); w.byte(10)
        w.text("SWIFTOS:GIC d="); w.hex(gicDistributor)
        w.text(" r="); w.span(gicRedistributor)
        w.text(" psci=")
        switch psci {
        case .none: w.line("none")
        case .smc: w.line("smc")
        case .hvc: w.line("hvc")
        }
    }
}

public extension TextWriter {
    mutating func span(_ r: MMIORange) {
        hex(r.base)
        if r.length > 0 { byte(43); hex(r.length) }
    }
}

public enum BringUpExit: UInt8 { case link, reset, off }

/// How far a bring-up run goes. Each stage includes the ones before it.
public enum BringUpStage: UInt8 { case early, memory, interrupts, smp, devices, user }

/// Which hardware the device stage touches.
public enum BringUpProbe: UInt8 {
    case none
    /// Read-only looks at shared tables, sensors, and pins.
    case read
    /// Also asks firmware services questions.
    case query
    /// Also opens a shared-memory bridge to the secure world.
    case bridge
}

public enum BringUpHang: UInt8 { case none, bark, bite }

/// How an early kernel run ends, from its command line:
///
///     hold=SECONDS|forever     time the screen stays up (default 10)
///     exit=auto|link|reset|off where control goes afterwards
///     fault                    raise an exception on purpose
///     id=TOKEN                 echoed in the log
///     stage=early|memory|irq|smp|devices|user   last stage (default user)
///     devices                  log every device in startup order
///     probe=none|read|query|bridge   hardware the device stage touches
///     watchdog=SECONDS|off     watchdog timeout (default 10)
///     hang=bark|bite           stop responding, to test the watchdog
///     timer=virt               use the virtual timer
///     cpus=N                   start at most N CPUs
///     epoch=SECONDS            time since 1970 when the run was prepared
///     stay=SECONDS|forever     how long started drivers keep running
///     root=GUID control=GUID   partitions of an installed system
///     boot=N                   number the bootloader gave this start
///     trial                    a trial boot that ends in the USB link
public struct BringUpPlan {
    public static var defaultHold: UInt64 { 10 }
    /// Nil holds forever.
    public var hold: UInt64? = BringUpPlan.defaultHold
    public var exit = BringUpExit.reset
    public var fault = false
    public var stage = BringUpStage.user
    /// Zero leaves the watchdog off.
    public var watchdog: UInt64 = 10
    public var hang = BringUpHang.none
    public var virtualTimer = false
    public var cpuLimit = 0
    public var listDevices = false
    public var probe = BringUpProbe.query
    public var token = UnsafeRawBufferPointer(start: nil, count: 0)
    /// Comma-separated drivers to start, from `start=`.
    public var drivers = UnsafeRawBufferPointer(start: nil, count: 0)
    /// Seconds to keep started drivers running, from `stay=`.
    public var stay: UInt64 = 0
    /// Wall-clock seconds from `epoch=`, 0 when unknown.
    public var epoch: UInt64 = 0
    /// `stay=forever`: keep running, with a shell, until told to stop.
    public var resident = false
    /// Unique GUIDs of the installed data and control partitions.
    public var root = StorageGUID()
    public var control = StorageGUID()
    public var boot: UInt64 = 0
    /// Set by the bootloader for a slot that is not confirmed yet.
    public var trial = false
    public var installed: Bool { !root.isZero }
    /// True when an option was not understood or could not be honored.
    public var ignored = false

    public init(_ o: BootOptions, canReturn: Bool) {
        exit = canReturn ? .link : .reset
        if o.has("hold") {
            if o.is("hold", "forever") { hold = nil }
            else if let n = o.number("hold") { hold = min(n, 86400) }
            else { ignored = true }
        }
        if o.has("exit") && !o.is("exit", "auto") {
            if o.is("exit", "reset") { exit = .reset }
            else if o.is("exit", "off") { exit = .off }
            else if o.is("exit", "link") && canReturn { exit = .link }
            else { ignored = true }
        }
        fault = o.has("fault")
        if o.has("stage") {
            if o.is("stage", "early") { stage = .early }
            else if o.is("stage", "memory") { stage = .memory }
            else if o.is("stage", "irq") { stage = .interrupts }
            else if o.is("stage", "smp") { stage = .smp }
            else if o.is("stage", "devices") { stage = .devices }
            else if !o.is("stage", "user") { ignored = true }
        }
        if o.has("watchdog") {
            if o.is("watchdog", "off") { watchdog = 0 }
            else if let n = o.number("watchdog"), n > 0 { watchdog = min(n, 30) }
            else { ignored = true }
        }
        if o.has("hang") {
            if o.is("hang", "bark") { hang = .bark }
            else if o.is("hang", "bite") { hang = .bite }
            else { ignored = true }
        }
        if o.has("timer") {
            if o.is("timer", "virt") { virtualTimer = true }
            else if !o.is("timer", "phys") { ignored = true }
        }
        if o.has("cpus") {
            if let n = o.number("cpus"), n > 0 { cpuLimit = Int(min(n, 4096)) }
            else { ignored = true }
        }
        listDevices = o.has("devices")
        if o.has("probe") {
            if o.is("probe", "none") { probe = .none }
            else if o.is("probe", "read") { probe = .read }
            else if o.is("probe", "bridge") { probe = .bridge }
            else if !o.is("probe", "query") { ignored = true }
        }
        if let t = o.value("id") { token = t }
        if let d = o.value("start") {
            drivers = d
            if d.count == 0 { ignored = true }
        }
        if o.has("stay") {
            if o.is("stay", "forever") { resident = true }
            else if let n = o.number("stay") { stay = min(n, 86400) } else { ignored = true }
        }
        if o.has("root") || o.has("control") {
            if let r = o.value("root"), let c = o.value("control"), let a = StorageGUID(text: r), let b = StorageGUID(text: c), a != b {
                root = a; control = b
            } else { ignored = true }
        }
        trial = o.has("trial")
        if o.has("boot") {
            if let n = o.number("boot") { boot = n } else { ignored = true }
        }
        if o.has("epoch") {
            let v = o.value("epoch") ?? UnsafeRawBufferPointer(start: nil, count: 0)
            var n: UInt64 = 0, i = 0, good = v.count > 0 && v.count <= 12
            while good && i < v.count {
                if v[i] >= 48 && v[i] <= 57 { n = n * 10 + UInt64(v[i] - 48) } else { good = false }
                i += 1
            }
            if good { epoch = n } else { ignored = true }
        }
    }

    /// Whether `start=` names this driver or says `all`.
    public func starts(_ name: StaticString) -> Bool { Self.lists(drivers, name, wildcard: true) }
    /// Whether `start=` names this driver explicitly.
    public func names(_ name: StaticString) -> Bool { Self.lists(drivers, name, wildcard: false) }

    static func lists(_ list: UnsafeRawBufferPointer, _ name: StaticString, wildcard: Bool) -> Bool {
        var i = 0
        while i < list.count {
            var e = i
            while e < list.count && list[e] != 44 { e += 1 }
            let item = Bytes.part(list, i, e - i)
            if Bytes.equal(item, name) || (wildcard && Bytes.equal(item, "all")) { return true }
            i = e + 1
        }
        return false
    }

    public func runs(_ s: BringUpStage) -> Bool { stage.rawValue >= s.rawValue }

    public var exitName: StaticString {
        switch exit {
        case .link: return "link"
        case .reset: return "reset"
        case .off: return "off"
        }
    }
}
