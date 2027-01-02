// Taycan PLLs, and the integer-only Rivian PLL in the camera block.
extension ClockBlock {
    func userControl(_ c: ClockNode) -> UInt32 { c.reg + (c.has(ClockFlag.integer) ? 0x14 : 0x18) }

    mutating func pllDirect(_ c: ClockNode) -> Bool { rd(c.reg + 4) & 1 != 0 && rd(c.reg) & 1 != 0 }

    mutating func pllVoted(_ c: ClockNode) -> Bool {
        c.has(ClockFlag.pllVoted) && rd(userControl(c)) & (1 << (c.has(ClockFlag.integer) ? 21 : 25)) != 0
    }

    mutating func pllRunning(_ c: ClockNode) -> Bool {
        // Voted PLLs do not show their state in the mode registers.
        if c.has(ClockFlag.pllVoted) && rd(c.aux) & ClockBlock.bit(c.shift) != 0 { return true }
        return pllDirect(c)
    }

    static func pllOutput(_ ref: UInt64, _ l: UInt32, _ alpha: UInt32) -> UInt64 {
        ref * UInt64(l & 0xffff) + ((ref * UInt64(alpha & 0xffff)) >> 16)
    }

    mutating func pllRate(_ i: Int) -> UInt64 {
        let c = model.nodes[i], ref = hertz(c.parent)
        if c.tableCount > 0 && !c.marked(ClockState.configured) && !pllRunning(c) {
            let s = model.setups[Int(c.table)]
            return ClockBlock.pllOutput(ref, s.l, s.alpha)
        }
        let l = rd(c.reg + 0x10)
        return ClockBlock.pllOutput(ref, l, c.has(ClockFlag.integer) ? 0 : rd(c.reg + 0x14))
    }

    mutating func put(_ v: UInt32, _ o: UInt32) { if v != 0 { wr(v, o) } }

    /// Loads the initial settings of a PLL that is off.
    mutating func preparePLL(_ i: Int) {
        let c = model.nodes[i]
        guard !c.marked(ClockState.configured) else { return }
        model.nodes[i].state |= ClockState.configured
        guard c.tableCount > 0, !pllRunning(c) else { return }
        let s = model.setups[Int(c.table)], o = c.reg
        if c.has(ClockFlag.integer) {
            put(s.c0, o + 0x1c); put(s.c1, o + 0x20); put(s.c2, o + 0x24); wr(s.c3, o + 0x28)
            put(s.l, o + 0x10)
            put(s.u0, o + 0x14); wr(s.u1, o + 0x18)
            wr(0, o + 4)
            mod(o, 7, 6)
        } else {
            wr(s.l | 0x44 << 16, o + 0x10)
            wr(s.alpha, o + 0x14)
            put(s.c0, o + 0x20); put(s.c1, o + 0x24); put(s.c2, o + 0x28)
            put(s.u0, o + 0x18); put(s.u1, o + 0x1c)
            mod(o, 1, 0)
            wr(0, o + 4)
            mod(o, 0, 4)
            // A PLL that has never calibrated must lock once before use.
            if rd(o) & (1 << 8) != 0 && startPLL(i) == .success { stopPLL(i) }
        }
    }

    mutating func startPLL(_ i: Int) -> DriverStatus {
        let c = model.nodes[i], o = c.reg
        if pllVoted(c) {
            let b = ClockBlock.bit(c.shift), was = rd(c.aux) & b != 0
            if !was { mod(c.aux, 0, b) }
            if wait(o, 1 << 31, 1 << 31, 2000) || was { return .success }
            let s = failAt(.pllLock, i, o)
            mod(c.aux, b, 0)
            return s
        }
        if pllDirect(c) { return .success }
        // Shared PLLs belong to firmware. Only their vote is ours.
        if c.has(ClockFlag.pllVoted) {
            let b = ClockBlock.bit(c.shift)
            if rd(c.aux) & b != 0 || rd(o) & (1 << 31) != 0 { return .success }
            mod(c.aux, 0, b)
            if wait(o, 1 << 31, 1 << 31, 2000) { return .success }
            let s = failAt(.pllLock, i, o)
            mod(c.aux, b, 0)
            return s
        }
        mod(o, 0, 4)
        wr(1, o + 4)
        guard wait(o, 1 << 31, 1 << 31, 2000) else {
            let s = failAt(.pllLock, i, o)
            wr(0, o + 4)
            return s
        }
        mod(userControl(c), 0, 7)
        mod(o, 0, 1)
        regs.barrier()
        return .success
    }

    mutating func stopPLL(_ i: Int) {
        let c = model.nodes[i]
        if c.has(ClockFlag.pllVoted) { mod(c.aux, ClockBlock.bit(c.shift), 0); return }
        mod(c.reg, 1, 0)
        mod(userControl(c), 7, 0)
        wr(0, c.reg + 4)
    }

    mutating func tunePLL(_ i: Int, _ want: UInt64) -> UInt64? {
        let c = model.nodes[i]
        guard c.has(ClockFlag.tunable), !c.has(ClockFlag.integer) else { return fixed(i, want) }
        let ref = hertz(c.parent)
        guard ref > 0, want >= 249_000_000, want <= 2_500_100_000 else { fail(.rate, .invalidArgument, i, c.reg); return nil }
        observe(i)
        preparePLL(i)
        let cur = pllRate(i)
        if ClockBlock.near(cur, want) { return cur }
        if policy.holdInheritedRates && c.marked(ClockState.inherited) && want < cur { return cur }
        var l = want / ref
        var a = (((want % ref) << 16) + ref - 1) / ref
        if a > 0xffff { l += 1; a = 0 }
        mod(c.reg + 0x10, 0xffff, UInt32(l))
        wr(UInt32(a), c.reg + 0x14)
        mod(c.reg, 0, 1 << 14)
        pause(1)
        let acked = wait(c.reg, 1 << 13, 1 << 13, 200)
        let s = acked ? DriverStatus.success : failAt(.pllLatch, i, c.reg)
        mod(c.reg, 1 << 14, 0)
        guard s == .success else { return nil }
        if pllDirect(c) && !wait(c.reg, 1 << 31, 1 << 31, 2000) { _ = failAt(.pllLock, i, c.reg); return nil }
        pause(100)
        return pllRate(i)
    }
}

// MARK: Power switches

extension ClockBlock {
    func domain(_ id: UInt32) -> Int? {
        Int(id) < model.domains.count && model.domains[Int(id)].present ? Int(id) : nil
    }

    public func domainName(_ id: UInt32) -> UnsafeRawBufferPointer {
        guard let i = domain(id) else { return Bytes.empty }
        return model.name(model.domains[i].nameAt, model.domains[i].nameLength)
    }

    mutating func domainOn(_ d: ClockDomain) -> Bool {
        d.has(ClockDomainFlag.config) ? rd(d.reg + 4) & (1 << 16) != 0 : rd(d.status) & (1 << 31) != 0
    }

    mutating func awaitDomain(_ d: ClockDomain, _ on: Bool) -> Bool {
        if d.has(ClockDomainFlag.config) {
            let b: UInt32 = on ? 1 << 16 : 1 << 15
            return wait(d.reg + 4, b, b, 5000)
        }
        return wait(d.status, 1 << 31, on ? 1 << 31 : 0, 5000)
    }

    mutating func observeDomain(_ i: Int) {
        let d = model.domains[i]
        guard d.state & ClockState.seen == 0 else { return }
        // Hardware control may have gated a domain that firmware holds on.
        let on = domainOn(d) || (rd(d.reg) & 2 != 0 && rd(d.collapse) & ClockBlock.bit(d.bit) == 0)
        model.domains[i].state |= ClockState.seen | (on ? ClockState.inherited : 0)
    }

    func kept(_ d: ClockDomain) -> Bool {
        (policy.keepInherited && d.state & ClockState.inherited != 0) || (policy.keepCritical && d.has(ClockDomainFlag.keep))
    }

    public mutating func isPowered(domain id: UInt32) -> Bool? {
        guard let i = domain(id) else { return nil }
        return domainOn(model.domains[i])
    }

    public mutating func setPowered(domain id: UInt32, _ powered: Bool) -> DriverStatus {
        guard let i = domain(id) else { return fail(powered ? .domainOn : .domainOff, .invalidArgument, Int(id)) }
        return powered ? takeDomain(i) : dropDomain(i)
    }

    mutating func takeDomain(_ i: Int) -> DriverStatus {
        let d = model.domains[i]
        guard d.users < .max else { return fail(.domainOn, .exhausted, i) }
        if d.users == 0 && d.state & ClockState.live == 0 {
            if d.parent != ClockRef.none {
                let s = takeDomain(Int(d.parent))
                guard s == .success else { return s }
            }
            if !d.has(ClockDomainFlag.managed) {
                observeDomain(i)
                let s = powerUp(i)
                guard s == .success else {
                    if d.parent != ClockRef.none { _ = dropDomain(Int(d.parent)) }
                    return s
                }
            }
            model.domains[i].state |= ClockState.live
        }
        model.domains[i].users += 1
        return .success
    }

    mutating func dropDomain(_ i: Int) -> DriverStatus {
        // Consumers ask for a managed domain to go off only when its
        // firmware owner left it running.
        if model.domains[i].has(ClockDomainFlag.managed) && model.domains[i].users <= 1 {
            model.domains[i].users = 0
            model.domains[i].state &= ~ClockState.live
            return domainOn(model.domains[i]) ? powerDown(i, strict: true) : .success
        }
        guard model.domains[i].users > 0 else { return .success }
        model.domains[i].users -= 1
        let d = model.domains[i]
        guard d.users == 0, !kept(d) else { return .success }
        let s = d.has(ClockDomainFlag.managed) || d.has(ClockDomainFlag.retention) ? .success : powerDown(i, strict: false)
        model.domains[i].state &= ~ClockState.live
        if d.parent != ClockRef.none { _ = dropDomain(Int(d.parent)) }
        return s
    }

    mutating func powerUp(_ i: Int) -> DriverStatus {
        let d = model.domains[i], b = ClockBlock.bit(d.bit)
        let inherited = d.state & ClockState.inherited != 0
        if !inherited { mod(d.reg, 0xff_f006, d.waits) }
        if rd(d.collapse) & b != 0 { mod(d.collapse, b, 0) }
        if inherited && rd(d.reg) & 2 != 0 { return .success }
        pause(1)
        guard awaitDomain(d, true) else {
            let s = failAt(.domainOn, i, d.has(ClockDomainFlag.config) ? d.reg + 4 : d.status)
            if !inherited { mod(d.collapse, 0, b) }
            return s
        }
        pause(1)
        if d.has(ClockDomainFlag.retain) && rd(d.reg) & (1 << 11) == 0 { mod(d.reg, 0, 1 << 11) }
        if d.has(ClockDomainFlag.hwAuto) && !inherited { mod(d.reg, 0, 2); pause(1) }
        return .success
    }

    mutating func powerDown(_ i: Int, strict: Bool) -> DriverStatus {
        let d = model.domains[i]
        if rd(d.reg) & 2 != 0 {
            mod(d.reg, 2, 0)
            pause(1)
            guard awaitDomain(d, true) else { return failAt(.domainOff, i, d.reg) }
        }
        mod(d.collapse, 0, ClockBlock.bit(d.bit))
        if d.has(ClockDomainFlag.votable) && !strict { pause(500); return .success }
        pause(1)
        return awaitDomain(d, false) ? .success : failAt(.domainOff, i, d.reg)
    }

    /// Hands a powered domain to hardware control, or takes it back.
    public mutating func setHardwareControl(domain id: UInt32, _ on: Bool) -> DriverStatus {
        guard let i = domain(id) else { return .invalidArgument }
        let d = model.domains[i]
        guard d.has(ClockDomainFlag.hwTrigger | ClockDomainFlag.hwAuto) else { return .unsupported }
        guard d.state & ClockState.live != 0 else { return .notReady }
        mod(d.reg, 2, on ? 2 : 0)
        pause(1)
        return on || awaitDomain(d, true) ? .success : failAt(.domainOn, i, d.reg)
    }

    /// Collapses a domain that firmware normally runs, to recover a hung
    /// GPU, and waits until it is off.
    public mutating func forceOff(domain id: UInt32) -> DriverStatus {
        guard let i = domain(id) else { return .invalidArgument }
        let d = model.domains[i]
        guard d.has(ClockDomainFlag.managed) || !kept(d) else { return fail(.domainOff, .denied, i, d.reg) }
        model.domains[i].users = 0
        model.domains[i].state &= ~ClockState.live
        if d.parent != ClockRef.none && d.state & ClockState.live != 0 { _ = dropDomain(Int(d.parent)) }
        return powerDown(i, strict: true)
    }
}
