import SwiftOSDriverCore
import SwiftOSFirmware

/// The installation this kernel was started from.
struct BringUpSystem {
    var drive: UnsafeMutablePointer<BringUpDisk>
    var backing: UnsafeMutablePointer<CoreBacking>
    var control: VolumeSharedDisk<CoreNVMe>
    var layout: InstallLayout
    var record: InstallRecord
    var scratch: UnsafeMutableRawBufferPointer
    var rtc: PMICClock<CoreSPMI>?
    var writable = false
    var healthy = false
    var recovered = false
    /// What to leave for the bootloader when this run ends.
    var leaving = InstallRecord.State.failed
}

extension BringUpDrivers {
    /// The PCIe host that leads to internal storage.
    func storageHost() -> (node: Int, generic: Bool)? {
        let m = machine, t = tree
        var i = 0
        while let s = m.storage.at(i) {
            i += 1
            if s.behindPCI, let n = node(s.device) { return (n, false) }
        }
        if let n = t.find("pci-host-ecam-generic") { return (n, true) }
        return nil
    }

    /// Opens the internal drive and finds this installation on it. Writes
    /// are enabled only inside its data and control partitions.
    func openInstallation() -> Bool {
        let plan = core.host.plan
        guard plan.installed else { return failed("INSTALL", "arguments", .invalidArgument) }
        guard let (n, generic) = storageHost() else { return failed("INSTALL", "host", .unsupported) }
        guard let b = pci(n, cold: true) else { return failed("INSTALL", "link", .notReady) }
        if !generic { requireReset() }
        let scratch = bytes(3 * 4096)
        guard scratch.count == 3 * 4096 else { return failed("INSTALL", "memory", .exhausted) }
        var why = InstallProblem.missing
        var k = b.pointee.host.find(classCode: 0x010802)
        while let i = k {
            k = b.pointee.host.find(classCode: 0x010802, from: i + 1)
            guard let drive = attachNVMe(b, i) else { continue }
            guard let layout = InstallLayout.find(&drive.pointee.disk, root: plan.root, control: plan.control,
                                                  scratch: scratch, problem: &why) else { continue }
            let disk: UnsafeMutablePointer<CoreNVMe> = withUnsafeMutablePointer(to: &drive.pointee.disk) { $0 }
            var rw = false
            if !wants("fsro") {
                let s = disk.pointee.allowWrites(layout)
                rw = s == .success
                if !rw { report("INSTALL") { $0.kv("read-only", s.label) } }
            }
            guard let backing = place(CoreBacking.second(disk)),
                  let control = VolumeSharedDisk(disk, start: layout.control.start, blocks: layout.control.blocks, writable: rw)
            else { return failed("INSTALL", "memory", .exhausted) }
            var c = control
            let old = InstallRecord.read(&c, root: plan.root, scratch: scratch)
            var s = BringUpSystem(drive: drive, backing: backing, control: control, layout: layout,
                                  record: old ?? InstallRecord(root: plan.root), scratch: scratch)
            s.writable = rw
            s.rtc = hardwareClock()
            guard let kept = place(s) else { return failed("INSTALL", "memory", .exhausted) }
            d.pointee.shared.installation = kept
            let bs = disk.pointee.geometry.blockBytes, r = s.record, w0 = rw, rtc = hardwareSeconds(kept)
            report("INSTALL") { w in
                w.text(" root="); layout.root.write(&w)
                w.kv("data", layout.data.start); w.kv("mib", (layout.data.blocks * UInt64(bs)) >> 20)
                w.kv("control", layout.control.start); w.kv("rw", w0 ? 1 : 0)
                w.kv("boot", plan.boot); w.kv("previous", r.boot); w.kv("was", old == nil ? "none" : r.state.label)
                w.kv("rtc", rtc)
            }
            return true
        }
        let p = why
        return failed("INSTALL", "layout", .notReady) { $0.kv("problem", p.label) }
    }

    // MARK: Clock

    func hardwareClock() -> PMICClock<CoreSPMI>? {
        guard let p = pmic() else { return nil }
        let t = tree
        var found: PMICClock<CoreSPMI>?
        SPMIDiscovery.forEachBus(t) { b in
            guard found == nil, let i = p.pointee.buses.firstIndex({ $0.node == b.node }) else { return }
            let bus = p.pointee.buses[i].bus
            SPMIDiscovery.forEachPeripheral(t, b) { q in
                guard found == nil, q.kind == .clock, var c = SPMIDiscovery.clock(t, q, bus) else { return }
                if c.start() == .success && c.running { found = c }
            }
        }
        return found
    }

    func hardwareSeconds(_ s: UnsafeMutablePointer<BringUpSystem>) -> UInt64 {
        UInt64(s.pointee.rtc?.counter() ?? 0)
    }

    func setClock(_ t: UInt64) -> Bool {
        let up = now() / 1_000_000
        guard let f = d.pointee.shared.files, t > up, t < 4_102_444_800 else { return false }
        f.pointee.epoch = t - up
        return true
    }

    // MARK: Volumes

    func mountInstallation(_ f: UnsafeMutablePointer<BringUpFiles>) -> Bool {
        guard let s = d.pointee.shared.installation else { return false }
        let ns = f.pointee.ns, l = s.pointee.layout
        let carried = s.pointee.record.time(counter: hardwareSeconds(s))
        if carried > wallClock() { _ = setClock(carried) }
        let t = wallClock()
        report("CLOCK") { w in
            if t == 0 { w.text("=unknown") } else { w.text(" "); VolumeTime.write(t, to: &w); w.kv("epoch", t) }
        }
        if !l.system.isEmpty, let w = CoreVolumeDisk(shared: s.pointee.backing, start: l.system.start, blocks: l.system.blocks) {
            let e = ns.mount("system", device: w, memory: f.pointee.arena.bytes(128 << 10))
            if e == .ok { describeMount(f, "/system") } else { report("FS") { w in w.text(" /system"); w.kv("status", e.label) } }
        }
        var rw = s.pointee.writable
        guard let w = CoreVolumeDisk(shared: s.pointee.backing, start: l.data.start, blocks: l.data.blocks, writable: rw) else {
            return false
        }
        f.pointee.internalDisk = true
        var o = fileOptions(writable: rw)
        // A power cut leaves the mark behind. The mount still refuses a
        // volume whose two allocation tables disagree.
        o.allowDirty = true
        var e = ns.mount("data", device: w, memory: f.pointee.dataMemory, options: o)
        if rw && e != .ok {
            let why = e
            report("FS") { w in w.text(" /data"); w.kv("refused", why.label) }
            rw = false
            e = ns.mount("data", device: w, memory: f.pointee.dataMemory)
        }
        guard e == .ok else { let why = e; report("FS") { w in w.text(" /data"); w.kv("status", why.label) }; return false }
        f.pointee.data = true; f.pointee.dataWritable = rw
        describeMount(f, "/data")
        if rw, case .fat(let v)? = ns.backend(Bytes.view("/data")), v.wasDirty {
            s.pointee.recovered = true
            _ = ns.sync()
        }
        if ns.stat("/data/boot.log").value != nil && rw {
            _ = ns.remove("/data/boot.old")
            _ = ns.rename("/data/boot.log", to: "/data/boot.old")
        }
        return rw || wants("fsro")
    }

    // MARK: Health

    @discardableResult
    func record(_ s: UnsafeMutablePointer<BringUpSystem>, _ state: InstallRecord.State) -> Bool {
        guard s.pointee.writable else { return false }
        var r = s.pointee.record
        r.boot = core.host.plan.boot
        r.state = state
        let t = wallClock()
        if t != 0 { r.epoch = t; r.counter = hardwareSeconds(s) }
        let st = r.store(&s.pointee.control, scratch: s.pointee.scratch)
        let seq = r.sequence, boot = r.boot
        report("HEALTH") { w in
            w.kv("boot", boot); w.kv("state", state.label); w.kv("seq", seq)
            if st != .success { w.kv("status", st.label) }
        }
        guard st == .success else { return false }
        s.pointee.record = r
        return true
    }

    /// Tells the bootloader whether this start succeeded.
    func settle() {
        let plan = core.host.plan
        if let s = d.pointee.shared.installation {
            let f = d.pointee.shared.files
            let good = f?.pointee.dataWritable == true
            s.pointee.healthy = good
            s.pointee.leaving = good ? .up : .failed
            if good, let f {
                saveLog(f)
                if case .fat(let v)? = f.pointee.ns.backend(Bytes.view("/data")), !v.isWritable {
                    s.pointee.healthy = false; s.pointee.leaving = .failed
                }
            }
            if !record(s, s.pointee.leaving) && s.pointee.writable { s.pointee.healthy = false }
        }
        if plan.resident { startShell() }
    }

    /// Ends a resident run. Returns false when the request cannot be kept.
    func depart(_ exit: BringUpExit, link: Bool = false) -> Bool {
        if let s = d.pointee.shared.installation {
            if link {
                guard record(s, .link) else { return false }
                s.pointee.leaving = .link
            }
        } else if link && core.host.record.nextEntry == 0 && !core.host.plan.installed { return false }
        // Without a record the bootloader sees an unfinished start and
        // goes to the link by itself.
        if link { core.host.plan.exit = core.host.record.nextEntry != 0 ? .link : .reset }
        else { core.host.plan.exit = exit }
        core.host.plan.hold = 0
        d.pointee.finished = true
        return true
    }

    func conclude() {
        core.host.hushed = false
        guard let s = d.pointee.shared.installation, s.pointee.writable else { return }
        if s.pointee.leaving != s.pointee.record.state || s.pointee.record.boot != core.host.plan.boot
            || hardwareSeconds(s) == 0 { record(s, s.pointee.leaving) }
    }

    /// Keeps a system that failed after starting from restarting forever.
    func crashed() {
        guard core.host.plan.resident, let s = d.pointee.shared.installation, s.pointee.healthy,
              s.pointee.record.state == .up else { return }
        allow(seconds: 5)
        record(s, .failed)
    }

    /// A trial waits for the development computer to look it over. It ends
    /// by itself when that computer is absent or has gone quiet.
    func trialOver(_ began: UInt64, _ t: UInt64) -> Bool {
        guard let c = d.pointee.shared.console else { return !d.pointee.linkWatch.on || t - began > 90_000_000 }
        let heard = c.pointee.heard
        if heard > began { return t - heard > 300_000_000 }
        return t - began > (c.pointee.gadget.isConfigured ? 90_000_000 : 30_000_000)
    }

    func reside() {
        d.pointee.shared.console?.pointee.ready = true
        let plan = core.host.plan
        if plan.installed && d.pointee.shared.installation?.pointee.healthy != true {
            core.host.say("SWIFTOS:UNHEALTHY restarting into the USB link")
            core.host.hushed = false
            core.host.plan.exit = .reset
            core.host.plan.hold = 8
            return
        }
        report("SERVING") { $0.text(plan.trial ? " trial" : " forever") }
        d.pointee.finished = false
        greet()
        let began = now()
        var active = began, ticks = core.cpu(0).pointee[.ticks], checked = ticks
        var idle = false
        while !d.pointee.finished {
            allow(seconds: 20)
            poll()
            watchLink()
            let t = now()
            if let c = d.pointee.shared.console, c.pointee.heard > active { active = c.pointee.heard }
            if plan.trial && !d.pointee.finished && trialOver(began, t) {
                core.host.say("SWIFTOS:TRIAL over")
                if !depart(.reset, link: true) { d.pointee.finished = true; core.host.plan.exit = .reset; core.host.plan.hold = 0 }
                break
            }
            if t - active < 200_000 { AArch64.spinHint(); continue }
            // Sleep between polls only while the timer is known to wake us.
            ticks = core.cpu(0).pointee[.ticks]
            if ticks != checked { idle = true; checked = ticks }
            if idle { AArch64.waitForInterrupt() } else { AArch64.spinHint() }
        }
    }
}
