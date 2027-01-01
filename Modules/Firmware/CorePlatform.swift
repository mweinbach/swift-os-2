import SwiftOSDriverCore

/// One processor as the device tree describes it.
public struct CoreCPU {
    /// Affinity bits of MPIDR_EL1.
    public var affinity: UInt64 = 0
    public var phandle: UInt32 = 0
    public var cluster: UInt32 = 0
    /// `capacity-dmips-mhz` scaled so that the fastest CPU is 1024.
    public var capacity: UInt32 = 1024
    public var startsWithPSCI = false

    public init(affinity: UInt64 = 0) { self.affinity = affinity & CoreCPU.affinityMask }

    public static var affinityMask: UInt64 { 0xff_00ff_ffff }

    /// Aff3:Aff2:Aff1:Aff0 packed as in GICR_TYPER.
    public static func packed(_ affinity: UInt64) -> UInt32 {
        UInt32(truncatingIfNeeded: affinity & 0xff_ffff) | UInt32(truncatingIfNeeded: (affinity >> 8) & 0xff00_0000)
    }
}

/// Devices that the core kernel stages need, found in the device tree.
public struct CorePlatform {
    public var distributor = MMIORange()
    public var redistributors = MMIORange()
    public var redistributorStride: UInt64 = 0
    public var physicalTimer = InterruptRoute()
    public var virtualTimer = InterruptRoute()
    public var watchdog = MMIORange()
    public var watchdogInterrupt = InterruptRoute()
    public var watchdogHertz: UInt64 = 0
    /// An extended SPI that some device in the tree uses.
    public var extendedSPI: UInt32 = 0
    public var extendedSPICount = 0
    public var cpuCount = 0
    public var clusters = 0
    /// CPUs beyond the room in the caller's table.
    public var droppedCPUs = 0

    public init() {}

    static func clusterNumber(_ name: UnsafeRawBufferPointer) -> UInt32? {
        guard Bytes.hasPrefix(name, "cluster"), name.count > 7, name.count < 12 else { return nil }
        var n: UInt32 = 0
        var i = 7
        while i < name.count {
            guard name[i] >= 48, name[i] <= 57 else { return nil }
            n = n * 10 + UInt32(name[i] - 48)
            i += 1
        }
        return n
    }

    /// Fills `cpus` with the boot CPU first and the others in tree order.
    public init(tree: DeviceTreeInventory?, boot: UInt64, cpus: UnsafeMutableBufferPointer<CoreCPU>) {
        guard cpus.count > 0 else { return }
        let boot = boot & CoreCPU.affinityMask
        cpus[0] = CoreCPU(affinity: boot)
        cpuCount = 1
        clusters = 1
        guard let tree else { return }

        var p = CorePlatform()
        var count = 1
        var clock: UInt32 = 0
        var inMap = false
        var cluster: UInt32?
        var mapped = false
        var rated = false
        cpus[0].capacity = 0

        tree.forEachNode { node in
            guard node.enabled else { return }
            if node.isCPU {
                var cpu = CoreCPU(affinity: node.rawAddress)
                cpu.phandle = node.phandle
                cpu.capacity = node.cell("capacity-dmips-mhz") ?? 0
                if cpu.capacity > 0 { rated = true }
                if let m = node.string("enable-method") { cpu.startsWithPSCI = Bytes.equal(m, "psci") }
                if cpu.affinity == boot { cpus[0] = cpu }
                else if count < cpus.count { cpus[count] = cpu; count += 1 }
                else { p.droppedCPUs += 1 }
                return
            }
            let first = node.interrupt
            if first.domain == .system && first.number >= 4096 {
                if p.extendedSPI == 0 { p.extendedSPI = first.number }
                p.extendedSPICount += 1
            }
            guard node.compatible.count > 0 else { return }
            if p.physicalTimer.domain == .none,
               node.isCompatible("arm,armv8-timer") || node.isCompatible("arm,armv7-timer") {
                let phys = node.interrupt(at: 1), virt = node.interrupt(at: 2)
                if phys.domain == .system && phys.number >= 16 && phys.number < 32 { p.physicalTimer = phys }
                if virt.domain == .system && virt.number >= 16 && virt.number < 32 { p.virtualTimer = virt }
            } else if !node.registers.isValid {
                return
            } else if !p.distributor.isValid && node.isCompatible("arm,gic-v3") {
                p.distributor = node.registers
                p.redistributors = node.auxiliaryRegisters
                p.redistributorStride = node.number("redistributor-stride") ?? 0
            } else if !p.watchdog.isValid && node.isCompatible("qcom,kpss-wdt") {
                p.watchdog = node.registers
                p.watchdogInterrupt = first
                clock = node.cell("clocks") ?? 0
            }
        }
        // The clock and the topology may come before the nodes they refer to.
        tree.forEachNode { node in
            if clock != 0 && node.phandle == clock && node.isCompatible("fixed-clock") {
                p.watchdogHertz = node.number("clock-frequency") ?? 0
            }
            if node.depth <= 2 {
                inMap = node.depth == 2 && Bytes.equal(node.name, "cpu-map")
                cluster = nil
            }
            guard inMap else { return }
            if node.depth == 3 { cluster = Self.clusterNumber(node.name) }
            if let c = cluster, let handle = node.cell("cpu"), handle != 0 {
                var i = 0
                while i < count {
                    if cpus[i].phandle == handle { cpus[i].cluster = c; mapped = true }
                    i += 1
                }
            }
        }

        var fastest: UInt32 = 0
        var i = 0
        while i < count { fastest = max(fastest, cpus[i].capacity); i += 1 }
        i = 0
        while i < count {
            if !mapped {
                // Without a cpu-map, group by the level above the core index.
                let a = cpus[i].affinity
                cpus[i].cluster = UInt32(truncatingIfNeeded: (a & 0xff) == 0 && Self.coresInAff1(cpus, count)
                    ? (a >> 16) & 0xff : (a >> 8) & 0xffff)
            }
            cpus[i].capacity = rated && cpus[i].capacity > 0
                ? max(1, UInt32(UInt64(cpus[i].capacity) * 1024 / UInt64(fastest))) : 1024
            var seen = false
            var k = 0
            while k < i { if cpus[k].cluster == cpus[i].cluster { seen = true }; k += 1 }
            if !seen { p.clusters += 1 }
            i += 1
        }
        p.cpuCount = count
        self = p
    }

    static func coresInAff1(_ cpus: UnsafeMutableBufferPointer<CoreCPU>, _ count: Int) -> Bool {
        var i = 0
        while i < count { if cpus[i].affinity & 0xff != 0 { return false }; i += 1 }
        return count > 1
    }
}
