// GPIO pins on Qualcomm SPMI PMICs. Each pin is its own peripheral.

public enum PMICPinMode: UInt8, Equatable { case input = 0, output, both, analog }
public enum PMICPinDrive: UInt8, Equatable { case pushPull = 0, openDrain, openSource }

/// Complete state of one pin.
public struct PMICPinState: Equatable {
    public var mode = PMICPinMode.input
    /// Index into normal, paired, func1...func4, dtest1...dtest4.
    public var function: UInt8 = 0
    public var high = false
    public var enabled = true
    public var source: UInt8 = 0
    /// 0...3 pull up (30, 1.5, 31.5, boosted 1.5 uA), 4 pulls down, 5 none.
    public var pull: UInt8 = 5
    public var drive = PMICPinDrive.pushPull
    /// 0 off, 1 low, 2 medium, 3 high.
    public var strength: UInt8 = 1
    public var subtype: UInt8 = 0

    public init() {}
    var modern: Bool { subtype >= 0x10 }
    public var sources: UInt8 { PMICPinState.sources(subtype) }

    static func sources(_ subtype: UInt8) -> UInt8 {
        switch subtype {
        case 0x01, 0x05: return 4
        case 0x09, 0x0d: return 8
        case 0x10: return 1
        case 0x11, 0x12, 0x14: return 2
        case 0x13, 0x15: return 3
        default: return 0
        }
    }
}

/// Changes requested by a pin state node. Nil fields stay as they are.
public struct PMICPinConfig: Equatable {
    public var function: UInt8?
    public var input: Bool?
    public var output: Bool?
    public var high: Bool?
    public var source: UInt8?
    public var pull: UInt8?
    public var drive: PMICPinDrive?
    public var strength: UInt8?
    public var highImpedance = false
    public var analog = false

    public init() {}

    public static func function(named n: UnsafeRawBufferPointer) -> UInt8? {
        if Bytes.equal(n, "normal") { return 0 }
        if Bytes.equal(n, "paired") { return 1 }
        let d = n.count > 0 ? n[n.count - 1] : 0
        guard d >= 0x31, d <= 0x34 else { return nil }
        let stem = Bytes.part(n, 0, n.count - 1)
        if Bytes.equal(stem, "func") { return d - 0x31 + 2 }
        if Bytes.equal(stem, "dtest") { return d - 0x31 + 6 }
        return nil
    }

    /// Pin count for a compatible such as "qcom,pmh0101-gpio".
    public static func lineCount(compatible c: UnsafeRawBufferPointer) -> UInt32? { PMICPinTable.count(c) }

    /// Line number of a name such as "gpio14".
    public static func line(named n: UnsafeRawBufferPointer) -> UInt32? {
        guard n.count >= 5, n.count <= 6, Bytes.hasPrefix(n, "gpio") else { return nil }
        var v: UInt32 = 0, i = 4
        while i < n.count {
            guard n[i] >= 0x30, n[i] <= 0x39 else { return nil }
            v = v * 10 + UInt32(n[i] - 0x30)
            i += 1
        }
        return v > 0 ? v : nil
    }

    /// Takes one device tree property. Returns false for a malformed value.
    public mutating func take(_ key: UnsafeRawBufferPointer, _ value: UnsafeRawBufferPointer) -> Bool {
        func `is`(_ s: StaticString) -> Bool { Bytes.equal(key, s) }
        let cell = value.count == 4 ? Bytes.be32(value, 0) : nil
        if `is`("function") {
            guard let f = Self.function(named: Bytes.text(value, 0, value.count)) else { return false }
            function = f
        }
        else if `is`("bias-disable") { pull = 5 }
        else if `is`("bias-pull-up") { pull = 0 }
        else if `is`("bias-pull-down") { pull = 4 }
        else if `is`("bias-high-impedance") { highImpedance = true }
        else if `is`("input-enable") { input = true }
        else if `is`("input-disable") { input = false }
        else if `is`("output-enable") { output = true }
        else if `is`("output-disable") { output = false }
        else if `is`("output-high") { output = true; high = true }
        else if `is`("output-low") { output = true; high = false }
        else if `is`("drive-push-pull") { drive = .pushPull }
        else if `is`("drive-open-drain") { drive = .openDrain }
        else if `is`("drive-open-source") { drive = .openSource }
        else if `is`("qcom,analog-pass") { analog = true }
        else if `is`("power-source") {
            guard let c = cell, c < 8 else { return false }
            source = UInt8(c)
        }
        else if `is`("qcom,pull-up-strength") {
            guard let c = cell, c <= 3 else { return false }
            pull = UInt8(c)
        }
        else if `is`("qcom,drive-strength") {
            // The binding numbers high as 1 and low as 3.
            guard let c = cell, c <= 3 else { return false }
            strength = c == 0 ? 0 : UInt8(4 - c)
        }
        return true
    }
}

/// GPIO controller of one PMIC. Lines are numbered from 1, as in the
/// device tree, so valid lines are 1...`lineCount`.
public struct PMICPins<S: SPMIHost>: GPIOController {
    public private(set) var block: PMICBlock<S>
    public let lineCount: UInt32
    private var present = BitSet64()

    public static func lineCount(compatible c: UnsafeRawBufferPointer) -> UInt32? { PMICPinConfig.lineCount(compatible: c) }

    public init(_ bus: S, slave: UInt8, base: UInt16, lines: UInt32) {
        block = PMICBlock(bus, slave, base)
        lineCount = min(lines, 64)
    }

    public mutating func start() -> DriverStatus {
        guard block.begin() else { return block.status }
        guard lineCount > 0, Int(block.base >> 8) + Int(lineCount) <= 256 else {
            return block.note(.invalidArgument, at: 0, lineCount)
        }
        present = BitSet64()
        var i = 0
        while i < Int(lineCount) {
            let o = UInt16(i << 8)
            guard let id = block.get(o + 4, 2) else {
                // A few older parts leave gaps in the numbering.
                if block.status == .unsupported { i += 1; continue }
                return block.status
            }
            guard id & 0xff == 0x10, PMICPinState.sources(UInt8(id >> 8)) != 0 else {
                return block.note(.unsupported, at: o + 4, UInt32(id))
            }
            present.insert(i)
            i += 1
        }
        return present.isEmpty ? block.note(.unsupported, at: 4) : block.finish()
    }

    private mutating func offset(_ line: UInt32) -> UInt16? {
        guard block.ready else { block.note(.notReady); return nil }
        guard line >= 1, line <= lineCount, present.contains(Int(line) - 1) else {
            block.note(.invalidArgument, at: 0, line); return nil
        }
        return UInt16((line - 1) << 8)
    }

    private struct Raw { var state: PMICPinState; var regs: UInt64 }

    private mutating func load(_ o: UInt16) -> Raw? {
        guard let sub = block.byte(o + 5), let r = block.get(o + 0x40, 7) else { return nil }
        func b(_ i: UInt64) -> UInt8 { UInt8(truncatingIfNeeded: r >> (i * 8)) }
        var s = PMICPinState()
        s.subtype = sub
        let mode: UInt8
        if s.modern {
            mode = b(0) & 3
            s.function = b(4) & 0xf
            s.high = b(4) & 0x80 != 0
        } else {
            mode = (b(0) >> 4) & 7
            let f = (b(0) >> 1) & 7
            s.function = f >= 4 ? f + 2 : f
            s.high = b(0) & 1 != 0
        }
        guard let m = PMICPinMode(rawValue: mode), s.modern || m != .analog else {
            block.note(.fault, at: o + 0x40, UInt32(b(0))); return nil
        }
        s.mode = m
        s.source = b(1) & 7
        s.pull = b(2) & 7
        s.strength = b(5) & 3
        s.drive = PMICPinDrive(rawValue: (b(5) >> 4) & 3) ?? .pushPull
        s.enabled = b(6) & 0x80 != 0
        return Raw(state: s, regs: r)
    }

    /// Writes only what changed, setting the level before the direction.
    private mutating func store(_ o: UInt16, _ old: Raw, _ s: PMICPinState) -> DriverStatus {
        guard s.source < s.sources || s.source == old.state.source, s.pull <= 5 || s.pull == old.state.pull,
              s.strength <= 3, s.function <= 9 || s.function == old.state.function else {
            return block.note(.invalidArgument, at: o + 0x40)
        }
        if !s.modern {
            if s.function == 4 || s.function == 5 || s.mode == .analog { return block.note(.unsupported, at: o + 0x40) }
            if (s.subtype == 0x05 || s.subtype == 0x0d) && s.drive != .pushPull && s.drive != old.state.drive {
                return block.note(.unsupported, at: o + 0x45)
            }
        }
        var result = DriverStatus.success
        func set(_ i: UInt16, _ mask: UInt8, _ v: UInt8) {
            guard result == .success else { return }
            let was = UInt8(truncatingIfNeeded: old.regs >> UInt64(i * 8))
            let now = (was & ~mask) | (v & mask)
            if now != was { result = block.put(o + 0x40 + i, UInt64(now)) }
        }
        if !s.enabled { set(6, 0x80, 0) }
        set(1, 7, s.source)
        set(2, 7, s.pull)
        set(5, 0x33, s.strength | s.drive.rawValue << 4)
        if s.modern {
            set(4, 0x8f, s.function | (s.high ? 0x80 : 0))
            set(0, 3, s.mode.rawValue)
        } else {
            let f = s.function >= 6 ? s.function - 2 : s.function
            set(0, 0x7f, s.mode.rawValue << 4 | f << 1 | (s.high ? 1 : 0))
        }
        if s.enabled { set(6, 0x80, 0x80) }
        return result
    }

    private mutating func change(_ line: UInt32, _ edit: (inout PMICPinState) -> Void) -> DriverStatus {
        guard let o = offset(line), let old = load(o) else { return block.status }
        var s = old.state
        edit(&s)
        return store(o, old, s)
    }

    public mutating func state(line: UInt32) -> PMICPinState? {
        guard let o = offset(line) else { return nil }
        return load(o)?.state
    }

    public mutating func apply(_ c: PMICPinConfig, line: UInt32) -> DriverStatus {
        change(line) { s in
            var input = s.mode == .input || s.mode == .both
            var output = s.mode == .output || s.mode == .both
            if let v = c.input { input = v }
            if let v = c.output { output = v }
            if c.analog { s.mode = .analog }
            else if s.mode != .analog || c.input != nil || c.output != nil {
                s.mode = output ? (input ? .both : .output) : .input
            }
            if let v = c.function { s.function = v }
            if let v = c.high { s.high = v }
            if let v = c.source { s.source = v }
            if let v = c.pull { s.pull = v }
            if let v = c.drive { s.drive = v }
            if let v = c.strength { s.strength = v }
            s.enabled = !c.highImpedance
        }
    }

    /// Keeps the selected function and supply.
    public mutating func configure(line: UInt32, direction: PinDirection, pull: PinPull) -> DriverStatus {
        change(line) { s in
            switch pull {
            case .none: s.pull = 5
            case .down: s.pull = 4
            case .up: if s.pull > 3 { s.pull = 0 }
            }
            // One-sided drivers keep the receiver on to see the wire.
            s.mode = direction == .input ? .input : s.drive == .pushPull ? .output : .both
            s.enabled = true
        }
    }

    public mutating func read(line: UInt32) -> Bool? {
        guard let o = offset(line), let r = load(o) else { return nil }
        guard r.state.enabled, r.state.mode != .analog else { block.note(.notReady, at: o + 0x46); return nil }
        if r.state.mode == .output { return r.state.high }
        return block.byte(o + 0x10).map { $0 & 1 != 0 }
    }

    /// Sets the output latch. On an input pin the level takes effect when
    /// the pin becomes an output.
    public mutating func write(line: UInt32, high: Bool) -> DriverStatus {
        change(line) { $0.high = high }
    }

    public func interrupt(line: UInt32) -> SPMIInterrupt? {
        guard line >= 1, line <= lineCount else { return nil }
        return SPMIInterrupt(slave: UInt32(block.slave), peripheral: UInt32(block.base >> 8) + line - 1, source: 0)
    }

    public mutating func configureInterrupt(line: UInt32, trigger: InterruptTrigger, enabled: Bool) -> DriverStatus {
        guard let o = offset(line) else { return block.status }
        guard let irq = interrupt(line: line) else { return block.note(.invalidArgument) }
        if !enabled { return block.note(block.bus.setMasked(line: irq.line, true), at: o + 0x16) }
        var s = block.bus.configure(line: irq.line, trigger: trigger)
        if s == .success { s = block.bus.setMasked(line: irq.line, false) }
        return block.note(s, at: o + 0x15)
    }

    public mutating func selectFunction(line: UInt32, function: UInt8) -> DriverStatus {
        guard function <= 9 else { return block.note(.invalidArgument, at: 0, UInt32(function)) }
        return change(line) { $0.function = function }
    }
}

enum PMICPinTable {
    // Model after "qcom,pm" and its pin count.
    static var table: StaticString {
        """
        2250:10 660:13 660l:12 6125:9 6150:10 6150l:12 6350:9 6450:9 7250b:12 7325:10
        7550:12 7550ba:8 8005:4 8010:2 8019:6 8150:10 c8180:10 8150b:12 8150l:12 c8180c:12
        8226:8 8350:10 8350b:8 8350c:9 8450:4 8550:12 8550b:12 8550ve:8 8550vs:6 8916:4
        8937:8 8941:36 8950:8 8953:8 8994:22 8998:26 a8084:22 au0102:12 c8380:10 cx0102:14
        d8028:4 g1110:4 h0101:18 h0104:8 h0110:14 i632:8 i8950:2 i8994:10 i8998:14
        ih0108:18 iv0104:10 k8350:4 k8550:6 k8850:8 m8155au:10 m8654au:12 p8074:12 r735a:4
        r735b:4 r735d:2 s405:12 x55:11 x65:16 x75:16 xr2230:12
        """
    }

    static func count(_ c: UnsafeRawBufferPointer) -> UInt32? {
        guard Bytes.hasPrefix(c, "qcom,pm"), Bytes.hasSuffix(c, "-gpio"), c.count > 12 else { return nil }
        let model = Bytes.part(c, 7, c.count - 12)
        let t = Bytes.view(table)
        var i = 0
        while i < t.count {
            while i < t.count && (t[i] == 32 || t[i] == 10) { i += 1 }
            let start = i
            while i < t.count && t[i] != 0x3a { i += 1 }
            let hit = Bytes.equal(Bytes.part(t, start, i - start), model)
            i += 1
            var n: UInt32 = 0
            while i < t.count && t[i] >= 0x30 && t[i] <= 0x39 { n = n * 10 + UInt32(t[i] - 0x30); i += 1 }
            if hit { return n }
        }
        return nil
    }
}
