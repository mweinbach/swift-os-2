import SwiftOSDriverCore
import SwiftOSFirmware

typealias CoreWirelessChip = QCAWirelessDriver<BringUpRegisters, CorePCIConfig, BringUpDriverClock, CoreDMA, BringUpFirmware>
typealias CoreMLME = WirelessMLME<CoreWirelessChip, BringUpDriverClock, BringUpRandom>
typealias CoreWireless = WirelessStation<CoreMLME, BringUpDriverClock>

struct BringUpWireless {
    var station: CoreWireless
    var function: BringUpPCIFunction
    var frame: UnsafeMutableRawBufferPointer
    var network: UnsafeMutablePointer<BringUpNetwork<CoreMLME>>?
    var next: UInt64 = 0
    var seen = WirelessState.off
}

extension BringUpDrivers {
    /// Trains the link to the Wi-Fi module, powering the module first.
    func wirelessBus() -> UnsafeMutablePointer<BringUpPCI>? {
        let m = machine
        guard let n = node(m.wireless.device), tree.isCompatible(n, "pci17cb,1107"), let host = node(m.wireless.bus),
              let power = radioPower() else { failed("WIFI", "find", .unsupported); return nil }
        return pci(host, cold: true, power: { c, on in
            guard let c else { return DriverStatus.invalidArgument.rawValue }
            return c.assumingMemoryBound(to: CoreRadioPower.self).pointee.set(.wifi, on: on).rawValue
        }, context: UnsafeMutableRawPointer(power))
    }

    func startWireless() -> Bool {
        let m = machine
        guard let n = node(m.wireless.device) else { return failed("WIFI", "find", .unsupported) }
        let fw = firmware
        guard fw.image("ath12k/WCN7850/hw2.0/firmware-2.bin") != nil || fw.image("ath12k/WCN7850/hw2.0/amss.bin") != nil
                || fw.image("ath12k/WCN7850/hw2.0/amssall_hmt.bin") != nil || fw.image("amssall_hmt.bin") != nil else {
            return failed("WIFI", "firmware", .notReady)
        }
        guard let bus = wirelessBus() else { return false }
        guard let i = bus.pointee.host.find(vendor: 0x17cb, device: 0x1107) else { return failed("WIFI", "chip", .notReady) }
        guard let fn = pciFunction(bus, i, budget: 96 << 20, mappings: 1024) else { return false }
        requireReset()

        var o = QCAWirelessOptions()
        o.address = m.wireless.address
        if wants("trace") {
            o.progress = { step in
                guard let k = BringUpDrivers.current else { return }
                k.report("WIFI") { $0.kv("step", Int(step)) }
                k.pushTrace()
            }
        }
        if let v = tree.string(n, "qcom,calibration-variant") ?? tree.string(n, "qcom,ath12k-calibration-variant"),
           let name = HardwareName(v) { o.variant = name }
        let at = fn.device.location, config = bus.pointee.host.config
        let cache = table(WirelessBeacon.self, 128), frame = bytes(2048)
        guard cache.count == 128, frame.count == 2048,
              let chip = withArena({ CoreWirelessChip(bar: fn.regs, config: config, clock: clock, dma: fn.dma, firmware: fw,
                                                      arena: &$0, bus: at.bus, device: at.device, function: at.function, options: o) }),
              let mlme = withArena({ CoreMLME(link: chip, clock: clock, random: BringUpRandom(), arena: &$0, beacons: 128, receiveSlots: 64) }),
              let k = place(BringUpWireless(station: CoreWireless(radio: mlme, clock: clock, storage: cache), function: fn, frame: frame))
        else { bus.pointee.quiesce(i); return failed("WIFI", "setup", .invalidArgument) }

        var s = k.pointee.station.setRadioEnabled(true)
        block { chip.describe(&$0) }
        guard s == .success else { _ = stopWireless(k); return false }
        block { chip.describeChannels(&$0) }
        report("WIFI") { w in w.kv("addr", hex: chip.address) }

        s = k.pointee.station.startScan()
        if s == .success { _ = wait(ms: 16_000) { k.pointee.station.poll(); return k.pointee.station.state != .scanning } }
        else { failed("WIFI", "scan", s) }
        let found = k.pointee.station.cache
        // Named networks first, a dozen from each band.
        var j = 0, low = 0, shownLow = 0, shownHigh = 0
        while let b = found.entries.at(j) {
            j += 1
            let net = b.network, isLow = net.frequencyMHz < 3000
            if isLow { low += 1 }
            if net.ssid.count == 0 || (isLow ? shownLow : shownHigh) >= 12 { continue }
            if isLow { shownLow += 1 } else { shownHigh += 1 }
            report("WIFINET") { w in
                w.kv("bssid", hex: net.bssid); w.kv("mhz", Int(net.frequencyMHz))
                w.text(" rssi="); w.signed(Int64(net.signalDBm))
                w.kv("security", net.security.label)
                if net.ssid.count > 0 { net.ssid.withBytes { w.kv("ssid", bytes: $0) } }
            }
        }
        let l = low
        report("WIFISCAN") { w in w.kv("networks", found.count); w.kv("low", l); w.kv("reason", Int(chip.diagnostics.scanReason)) }

        if let file = fw.image("swiftos/wifi") ?? savedFile("/data/wifi", limit: 1024) {
            if let c = WirelessCredential(file) { join(k, c) } else { failed("WIFI", "credential", .invalidArgument) }
        }
        k.pointee.seen = k.pointee.station.state
        return keep("wifi", k, poll: { BringUpDrivers.current?.pollWireless($0.assumingMemoryBound(to: BringUpWireless.self)) },
                    stop: { BringUpDrivers.current?.stopWireless($0.assumingMemoryBound(to: BringUpWireless.self)) ?? true })
    }

    func join(_ k: UnsafeMutablePointer<BringUpWireless>, _ c: WirelessCredential) {
        guard let net = c.choose(k.pointee.station.cache) else { failed("WIFI", "network", .notReady); return }
        // Naming an open network in the credential file is the consent.
        k.pointee.station.allowOpen = net.security == .open
        let s = k.pointee.station.associate(with: net, credential: c.secret)
        if s == .success { _ = wait(ms: 16_000) { k.pointee.station.poll(); return k.pointee.station.state != .associating } }
        let joined = k.pointee.station.state == .associated, why = k.pointee.station.lastReason
        let mlme = k.pointee.station.radio
        block { mlme.describe(&$0) }
        report("WIFI") { w in
            w.kv(joined ? "joined" : "refused", hex: net.bssid); w.kv("mhz", Int(net.frequencyMHz)); w.kv("security", net.security.label)
            if s != .success { w.kv("status", s.label) }
            if !joined { w.kv("reason", Int(why)) }
        }
        if joined { k.pointee.network = startNetwork(mlme); d.pointee.shared.network = k.pointee.network }
        block { mlme.link.describe(&$0) }
    }

    func pollWireless(_ k: UnsafeMutablePointer<BringUpWireless>) {
        let t = now()
        guard t >= k.pointee.next else { return }
        k.pointee.next = t + 2000
        k.pointee.station.poll()
        var link = k.pointee.station.radio
        if let n = k.pointee.network, !n.pointee.down { n.pointee.poll() }
        else { while case .frame = link.receive(into: k.pointee.frame) {} }
        let s = k.pointee.station.state
        guard s != k.pointee.seen else { return }
        k.pointee.seen = s
        let why = k.pointee.station.lastReason
        report("WIFI") { w in w.kv("state", Int(s.rawValue)); w.kv("reason", Int(why)) }
        block { link.describe(&$0) }
    }

    func stopWireless(_ k: UnsafeMutablePointer<BringUpWireless>) -> Bool {
        if let n = k.pointee.network { describeNetwork(n) }
        d.pointee.shared.network = nil
        let s = k.pointee.station.setRadioEnabled(false)
        k.pointee.function.bus.pointee.quiesce(k.pointee.function.index)
        return s == .success
    }
}
