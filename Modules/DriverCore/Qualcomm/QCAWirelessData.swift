// Data path of the WCN7850: classifier transmit, reordered receive, and
// buffer recycling.

extension QCAWirelessRings {
    static var bootBytes: Int { 20480 + 32 * 8192 }
    static var routerBytes: Int { 48 << 10 }
    static var eventBytes: Int { 64 << 10 }
    static var arenaBytes: Int {
        routerBytes + eventBytes + 26 * MemoryLayout<QCAWirelessRing>.stride + 116 * MemoryLayout<DMABuffer>.stride
            + 128 * MemoryLayout<QCAWirelessEvent>.stride + 48 * MemoryLayout<QCAWirelessChannel>.stride + 12288
    }
    static var linkBase: Int { (receiveBuffers + transmitBuffers + 2 * monitorBuffers) * bufferBytes }
}

extension QCAWirelessCore {
    func dataBuffer(_ i: Int) -> DMABuffer { dataMemory.slice(i * 2048, 2048) ?? dataMemory }
    func queue(_ tid: Int) -> DMABuffer { queueMemory.slice(tid * L.queueStride, L.queueStride) ?? queueMemory }

    // MARK: Setup

    mutating func startDataPath() {
        reorderPending = 0; reorderNumber = 0; nextRing = 0
        var i = L.idle
        while i < L.total { if i < L.receive || i >= L.hardware { enableRing(i) }; i += 1 }

        let links = dataMemory.device + UInt64(L.linkBase)
        let pool = Bytes.part(dataMemory.cpu, L.linkBase, L.linkDescriptors * 128)
        Bytes.zero(pool)
        if let p = dataMemory.slice(L.linkBase, pool.count) { dma.pointee.syncForDevice(p) }
        i = 0
        while i < L.linkDescriptors - 1 {
            L.address(links + UInt64(i * 128), manager: 1, cookie: i << 3, rings[L.idle].slot(i).cpu)
            i += 1
        }
        dma.pointee.syncForDevice(rings[L.idle].memory)
        rings[L.idle].host = i
        publish(L.idle)

        pci.regs.modify32(0xa3_8000, set: 0xc)
        pci.regs.modify32(0xa3_8b7c, clear: 0x1fe_0000)
        write(100_000, 0xa3_8b08); write(100_000, 0xa3_8b0c); write(100_000, 0xa3_8b10); write(40_000, 0xa3_8b14)
        write(0x4321_4321, 0xa3_800c); write(0x4321_4321, 0xa3_8010)
        // Native framing, indexed lookup on the receiver address, and an
        // interface check.
        write(0x4a02, 0xa4_408c)

        i = 0
        while i < L.receiveBuffers { post(i); i += 1 }
        publish(L.refill)
        i = 0
        while i < 2 * L.monitorBuffers {
            let ring = L.monitor0 + i / L.monitorBuffers
            if let s = produce(ring) {
                L.address(dataBuffer(L.receiveBuffers + L.transmitBuffers + i).device, manager: 6, cookie: i, s.cpu)
                dma.pointee.syncForDevice(s)
            }
            i += 1
        }
        publish(L.monitor0); publish(L.monitor0 + 1)
    }

    mutating func startReceiveRings() {
        var i = 0
        while i < L.receiveRings { enableRing(L.receive + i); i += 1 }
    }

    mutating func post(_ i: Int) {
        guard let s = produce(L.refill) else { posted[i] = 0; return }
        let b = dataBuffer(i)
        Bytes.w32(0, b.cpu, 132); Bytes.w64(0, b.cpu, 144)
        if let d = b.slice(128, 64) { dma.pointee.syncForDevice(d) }
        L.address(b.device, manager: 6, cookie: i, s.cpu)
        dma.pointee.syncForDevice(s)
        posted[i] = 1
    }

    /// Takes a buffer back from the device. Nil for a stray descriptor.
    mutating func claim(_ d: UnsafeRawBufferPointer, _ o: Int = 0) -> Int? {
        let i = L.cookie(d, o)
        guard i < L.receiveBuffers, posted[i] != 0 else { diag.malformed &+= 1; return nil }
        posted[i] = 0
        return i
    }

    // MARK: Data control messages

    mutating func sendDataControl(_ n: Int) -> DriverStatus {
        if !rings[L.dataOut].hasRoom {
            _ = until { $0.pump(); return $0.dead || $0.rings[L.dataOut].hasRoom }
            if dead { return .fault }
        }
        let s = sendEngine(L.dataOut, endpoint: dataEnd, sequence: dataSeq, credit: false, Bytes.frozen(scratch, n))
        dataSeq &+= 1
        return s == .busy ? .timedOut : s
    }

    func blank(_ n: Int) -> UnsafeMutableRawBufferPointer {
        let b = Bytes.part(scratch, 0, n)
        Bytes.zero(b)
        return b
    }

    mutating func sendDataControl(_ a: UInt32, _ b: UInt32) -> DriverStatus {
        Bytes.w32(a, scratch, 0); Bytes.w32(b, scratch, 4)
        return sendDataControl(8)
    }

    mutating func announce(_ i: Int, mac: UInt32, id: UInt32, kind: UInt32) -> DriverStatus {
        let r = rings[i], e = UInt32(r.entry / 4), m = blank(52)
        Bytes.w32(11 | mac << 8 | id << 16 | kind << 24, m, 0)
        Bytes.w64(r.memory.device, m, 4)
        Bytes.w32(UInt32(r.count) * e | e << 16 | (kind == 1 ? 0x200_0000 : 0), m, 12)
        Bytes.w64(r.source ? hostPointer(i) : devicePointer(i), m, 16)
        Bytes.w64(r.source ? devicePointer(i) : hostPointer(i), m, 24)
        Bytes.w32((r.source ? 25 : 32) << 16 | (id == 0 || id == 5 ? 0 : e), m, 44)
        if r.source { Bytes.w32(UInt32(r.count >> 3) * e, m, 48) }
        return sendDataControl(52)
    }

    mutating func startFirmwareRings() -> DriverStatus {
        var s = announce(L.refill, mac: 0, id: 5, kind: 2)
        var k = 0
        while k < 2 && s == .success { s = announce(L.mac0 + k, mac: UInt32(k + 1), id: 0, kind: 1); k += 1 }
        if s == .success { s = announce(L.dmaErrors, mac: 1, id: 7, kind: 0) }
        k = 0
        while k < 2 && s == .success { s = announce(L.monitor0 + k, mac: UInt32(k + 1), id: 1, kind: 1); k += 1 }
        k = 0
        while k < 2 && s == .success {
            let m = blank(68)
            Bytes.w32(12 | UInt32(k + 1) << 8 | 0x1400_0000, m, 0)
            Bytes.w32(2048, m, 4)
            Bytes.w32(0x100_0000, m, 16); Bytes.w32(0x124_0000, m, 20); Bytes.w32(0xd, m, 24)
            Bytes.w32(400 | 272 << 16, m, 28); Bytes.w32(144 << 16, m, 32)
            s = sendDataControl(68)
            k += 1
        }
        return s
    }

    mutating func receiveDataControl(_ b: UnsafeRawBufferPointer) {
        guard b.count >= 4 else { diag.malformed &+= 1; return }
        let w = Bytes.r32(b, 0)
        switch w & 0xff {
        case 0: dataVersion = w; seen.insert(QCAWirelessSignal.version.rawValue)
        case 3, 30, 43:
            guard b.count >= 12 else { diag.malformed &+= 1; return }
            // Firmware also maps the station itself.
            guard link.bssid != 0, LinkAddress.read(b, 4) == link.bssid else { return }
            let index = w & 0xff == 43 ? Bytes.r16(b, 12) : Bytes.r16(b, 10)
            let hash = w & 0xff == 43 ? Bytes.r16(b, 14) : Bytes.r16(b, 12)
            link.peerID = w >> 16
            link.search = w & 0xff == 3 ? 0 : UInt32(index) | UInt32(hash & 0xf) << 20
            link.mapped = true
            seen.insert(QCAWirelessSignal.mapped.rawValue)
        case 4, 31:
            if link.mapped && w >> 16 == link.peerID { link.mapped = false; seen.insert(QCAWirelessSignal.unmapped.rawValue) }
        default: break
        }
    }

    // MARK: Reorder queues

    mutating func createQueues() -> DriverStatus {
        link.queues = true
        var tid = 0
        while tid <= 16 {
            let q = queue(tid)
            Bytes.zero(q.cpu)
            let ac: UInt32 = tid == 1 || tid == 2 ? 1 : tid == 4 || tid == 5 ? 2 : tid == 6 || tid == 7 ? 3 : 0
            Bytes.w32(0xddbe_ef84, q.cpu, 0)
            Bytes.w32(UInt32(tid), q.cpu, 4)
            Bytes.w32(3 | ac << 5 | 0x800_0000 | (tid == 16 ? 0x100 : 0x800), q.cpu, 8)
            if tid < 16 {
                Bytes.w32(0xadbe_ef94, q.cpu, 128); Bytes.w32(0xbdbe_ef94, q.cpu, 256); Bytes.w32(0xcdbe_ef94, q.cpu, 384)
            }
            dma.pointee.syncForDevice(q)
            let r = peerRecord(0x6013, 549, 36)
            Bytes.w32(UInt32(tid), r, 12); Bytes.w64(q.device, r, 16)
            Bytes.w32(UInt32(tid), r, 24); Bytes.w32(1, r, 28); Bytes.w32(1, r, 32)
            let s = sendControl()
            guard s == .success else { return s }
            tid += 1
        }
        return .success
    }

    mutating func reorderAll(_ tag: UInt32, _ a: UInt32, _ b: UInt32, _ c: UInt32, wide: UInt32 = 0) -> DriverStatus {
        var tid = 0
        while tid <= 16 {
            guard let s = produce(L.reorderCommand) else { return .exhausted }
            reorderNumber = reorderNumber % 0xffff + 1
            Bytes.w32(tag << 1 | 36 << 10, s.cpu, 0)
            Bytes.w32(reorderNumber | 0x1_0000, s.cpu, 8)
            Bytes.w32(UInt32(truncatingIfNeeded: queue(tid).device), s.cpu, 12)
            Bytes.w32(a | (tid < 16 ? wide : 0), s.cpu, 16)
            Bytes.w32(b, s.cpu, 20); Bytes.w32(c, s.cpu, 24)
            dma.pointee.syncForDevice(s)
            reorderPending += 1
            tid += 1
        }
        publish(L.reorderCommand)
        _ = until(min(options.timeout, 1_000_000)) { $0.pump(); return $0.dead || $0.reorderPending == 0 }
        if dead { return .fault }
        if reorderPending > 0 { reorderPending = 0; diag.code = 0x5200_1000 | tag; return .timedOut }
        return .success
    }

    /// Turns on hardware replay checks with a 48-bit counter.
    mutating func guardQueues() -> DriverStatus { reorderAll(0x153, 0x6288_0000, 0x800_0000, 0x401) }

    mutating func dropQueues() -> DriverStatus {
        link.queues = false
        let s = reorderAll(0x153, 0x200, 0x1_0000, 1)
        return s == .success ? reorderAll(0x11b, 0x100, 0, 0, wide: 0x8000) : s
    }

    // MARK: Transmit

    mutating func sendData(_ e: UnsafeRawBufferPointer) -> DriverStatus {
        guard running, !dead, link.up else { return .notReady }
        guard e.count >= 14, e.count <= 1600 else { return .invalidArgument }
        let type = Bytes.r16be(e, 12)
        guard link.authorized || type == 0x888e else { return .denied }
        if transmitBusy.count >= L.transmitBuffers { pump() }
        guard !dead else { return .fault }
        guard let i = transmitBusy.claim(below: L.transmitBuffers) else { return .busy }
        guard let s = produce(L.transmit) else { transmitBusy.remove(i); return .busy }
        let b = dataBuffer(L.receiveBuffers + i)
        var w = ByteWriter(b.cpu)
        w.u16(link.cipher != 7 ? 0x4108 : 0x0108); w.u16(0)
        LinkAddress.write(link.bssid, &w); w.raw(Bytes.part(e, 6, 6)); w.raw(Bytes.part(e, 0, 6))
        w.u16(link.sequence << 4)
        link.sequence = (link.sequence &+ 1) & 0xfff
        if type >= 0x600 {
            w.u32(0x0003_aaaa); w.u16(type == 0x80f3 || type == 0x8137 ? 0xf800 : 0)
            w.raw(Bytes.rest(e, from: 12))
        } else { w.raw(Bytes.part(e, 14, min(Int(type), e.count - 14))) }
        let n = w.count
        if let used = b.slice(0, n) { dma.pointee.syncForDevice(used) }
        L.address(b.device, manager: 5, cookie: i, s.cpu)
        Bytes.w32(1 << 16, s.cpu, 12)
        Bytes.w32(UInt32(n), s.cpu, 16)
        Bytes.w32(1, s.cpu, 20)
        Bytes.w32(link.search, s.cpu, 24)
        dma.pointee.syncForDevice(s)
        publish(L.transmit)
        diag.sent &+= 1
        return .success
    }

    // MARK: Recycling

    mutating func reclaim() {
        var any = false
        while let s = consume(L.transmitted) {
            any = true
            let d = Bytes.frozen(s.cpu), info = Bytes.r32(d, 8)
            let reason = (info >> 13) & 0xf
            if info & 7 == 3 && reason == 5 { continue }
            let i = L.cookie(d)
            guard transmitBusy.contains(i) else { diag.malformed &+= 1; continue }
            transmitBusy.remove(i)
            if reason != 0 { diag.sendFailed &+= 1 }
        }
        if any { publish(L.transmitted) }

        any = false
        while let s = consume(L.reorderStatus) {
            any = true
            let st = Bytes.r32(Bytes.frozen(s.cpu), 8) >> 26 & 3
            if st != 0 { diag.code = 0x5200_2000 | st }
            if reorderPending > 0 { reorderPending -= 1 }
        }
        if any { publish(L.reorderStatus) }

        var freed = drainLost(L.exceptions)
        if drainLost(L.dmaErrors) { freed = true }
        if freed { publish(L.refill); publish(L.release) }
    }

    mutating func drainLost(_ ring: Int) -> Bool {
        var any = false
        while rings[ring].hasData {
            // Hold the entry until its link descriptor can be returned.
            if !rings[L.release].hasRoom { observe(L.release); if !rings[L.release].hasRoom { break } }
            guard let s = consume(ring) else { break }
            any = true
            let d = Bytes.frozen(s.cpu)
            if ring == L.exceptions && Bytes.r32(d, 28) & 1 == 0 {
                if let i = claim(d) { post(i); diag.dropped &+= 1 }
                continue
            }
            let a = UInt64(Bytes.r32(d, 0)), base = dataMemory.device + UInt64(L.linkBase)
            guard a >= base, a < base + UInt64(L.linkDescriptors * 128), a & 127 == 0,
                  let l = dataMemory.slice(L.linkBase + Int(a - base), 128), let out = produce(L.release) else {
                diag.malformed &+= 1; continue
            }
            dma.pointee.syncForCPU(l)
            let list = Bytes.frozen(l.cpu)
            var k = 0
            while k < 6 && Bytes.r32(list, 32 + k * 16) != 0 {
                if let i = claim(list, 32 + k * 16) { post(i); diag.dropped &+= 1 }
                k += 1
            }
            Bytes.w64(Bytes.r64(d, 0), out.cpu, 0)
            Bytes.w32(0x44, out.cpu, 8)
            dma.pointee.syncForDevice(out)
        }
        if any { publish(ring) }
        return any
    }

    mutating func discardData() {
        pump()
        var k = 0
        while k < 4 && !dead { _ = receiveData(Bytes.emptyMutable); k += 1 }
        scattered = BitSet64()
    }

    // MARK: Receive

    mutating func receiveData(_ out: UnsafeMutableRawBufferPointer) -> WirelessLinkEvent {
        var budget = 256
        var found = false, event = WirelessLinkEvent.none
        var touched = BitSet64()
        while budget > 0 && !found && !dead {
            var k = 0, ring = -1
            while k <= L.receiveRings {
                let c = (nextRing + k) % (L.receiveRings + 1)
                let r = c < L.receiveRings ? L.receive + c : L.receiveErrors
                if rings[r].hasData { ring = r; nextRing = (c + 1) % (L.receiveRings + 1); break }
                k += 1
            }
            guard ring >= 0, let s = consume(ring) else { break }
            budget -= 1
            touched.insert(ring)
            let d = Bytes.frozen(s.cpu)
            let side = ring == L.receiveErrors
            let info = Bytes.r32(d, side ? 8 : 28), msdu = Bytes.r32(d, side ? 20 : 16)
            if side && (info & 0x1c0 != 0 || (info & 7 != 1 && info & 7 != 2)) { diag.malformed &+= 1; continue }
            guard let i = claim(d) else { continue }
            // Frames without a queue, group traffic among them, arrive on
            // the error ring with code zero.
            let good = side ? info & 0x7f00_0007 == 2 : (info >> 1) & 3 == 1
            let more = msdu & 4 != 0
            if more || scattered.contains(ring) {
                if more { scattered.insert(ring) } else { scattered.remove(ring) }
                diag.dropped &+= 1
            } else if !good || !link.mapped {
                if side && info & 7 == 2 && info >> 26 == 11 { diag.replayed &+= 1 } else { diag.dropped &+= 1 }
            } else {
                let b = dataBuffer(i)
                dma.pointee.syncForCPU(b)
                event = decode(Bytes.frozen(b.cpu), peer: Bytes.r32(d, side ? 16 : 12) & 0x3fff, first: msdu & 1 != 0, out)
                if case .data = event { found = true }
            }
            post(i)
        }
        if !touched.isEmpty {
            var r = L.receiveErrors
            while r < L.hardware { if touched.contains(r) { publish(r) }; r += 1 }
            publish(L.refill)
        }
        return event
    }

    mutating func drop() -> WirelessLinkEvent { diag.dropped &+= 1; return .none }

    mutating func decode(_ b: UnsafeRawBufferPointer, peer: UInt32, first: Bool, _ out: UnsafeMutableRawBufferPointer) -> WirelessLinkEvent {
        let status = Bytes.r32(b, 132), flags = Bytes.r32(b, 128)
        guard status >> 31 != 0 else { diag.malformed &+= 1; return .none }
        guard flags & 0xb803_1000 == 0 else { return drop() }
        let n = Int(Bytes.r32(b, 80) & 0x3fff), at = 400 + Int((Bytes.r16(b, 50) >> 10) & 3)
        guard n >= 14, at + n <= b.count else { diag.malformed &+= 1; return .none }
        let f = Bytes.part(b, at, n)
        let format = (Bytes.r32(b, 84) >> 8) & 3
        let valid = Bytes.r32(b, 196), start = Bytes.r32(b, 180), extra = Bytes.r32(b, 200)
        let fc = valid & 1 != 0 ? Bytes.r16(b, 208) : format < 2 ? Bytes.r16(f, 0) : 0
        let known = valid & 1 != 0 || format < 2
        // The receiver address decides which key applies.
        let from: UInt64, group: Bool
        if format < 2 { from = LinkAddress.read(f, 10); group = f[4] & 1 != 0 }
        else if valid & 8 != 0 { from = LinkAddress.read(b, 218); group = b[212] & 1 != 0 }
        else { from = link.bssid; group = flags & 4 != 0 }
        let ours = peer == link.peerID & 0x3fff || UInt32(Bytes.r16(b, 194)) == link.peerID
        guard from == link.bssid, ours || (group && (format < 2 || valid & 8 != 0)) else { return drop() }

        let key = group ? link.groupCipher : link.cipher
        let decrypted = key != 7 && (status >> 10) & 7 == 0 && (!known || fc & 0x4000 != 0)
        if !decrypted && fc & 0x4000 != 0 { return drop() }

        let length: Int
        switch format {
        case 0, 1:
            guard let h = IEEE80211Header(f), h.type == 2, h.subtype & 4 == 0, h.fromDS, !h.toDS else { return drop() }
            // Native framing always carries a 24-byte header.
            var body = Bytes.rest(f, from: format == 1 ? 24 : h.length)
            if format == 0 {
                guard body.count >= 4, !(h.isQoS && f[24] & 0x80 != 0) else { return drop() }
                body = Bytes.part(body, 0, body.count - 4)
                let mic = QCAWirelessConnection.mic(key)
                if decrypted {
                    guard body.count >= 8 + mic else { return drop() }
                    body = Bytes.part(body, 8, body.count - 8 - mic)
                }
            }
            guard let m = Self.unwrap(Bytes.part(f, 4, 6), Bytes.part(f, 16, 6), body, out) else { return drop() }
            length = m
        case 2:
            guard Bytes.move(f, into: out) else { return drop() }
            length = n
        default:
            guard let m = Self.unwrap(Bytes.part(f, 0, 6), Bytes.part(f, 6, 6), Bytes.rest(f, from: 14), out) else { return drop() }
            length = m
        }

        if decrypted {
            let pn = Bytes.r64(b, 164) & 0xffff_ffff_ffff
            var k = Int(extra & 3)
            if group && !link.groupKeys.contains(k) { k = link.groupKey }
            let slot = (group ? 17 * (k + 1) : 0) + (fc & 0x80 != 0 ? Int((start >> 15) & 0xf) : 16)
            // Subframes of one aggregate share a counter.
            guard pn > counters[slot] || (!first && pn == counters[slot] && pn != 0) else { diag.replayed &+= 1; return .none }
            counters[slot] = pn
        }
        diag.received &+= 1
        return .data(length: length, decrypted: decrypted)
    }

    /// Builds an Ethernet frame around an LLC payload.
    static func unwrap(_ to: UnsafeRawBufferPointer, _ from: UnsafeRawBufferPointer, _ body: UnsafeRawBufferPointer,
                       _ out: UnsafeMutableRawBufferPointer) -> Int? {
        var w = ByteWriter(out)
        w.raw(to); w.raw(from)
        let oui = Bytes.r32be(body, 2) & 0xff_ffff, type = Bytes.r16be(body, 6)
        if body.count >= 8 && Bytes.r16be(body, 0) == 0xaaaa && body[2] == 3
            && ((oui == 0 && type != 0x80f3 && type != 0x8137) || oui == 0xf8) {
            w.raw(Bytes.rest(body, from: 6))
        } else {
            w.u16(UInt16(truncatingIfNeeded: body.count).byteSwapped); w.raw(body)
        }
        return w.result
    }
}
