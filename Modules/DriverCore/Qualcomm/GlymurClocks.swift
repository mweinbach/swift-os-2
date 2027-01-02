public enum GlymurClockBlock: UInt8 {
    case gcc, tcsr, gpucc, gxclkctl, dispcc, camcc, lpasscc, lpassAudioCC
}

/// Clock controllers of the Snapdragon X2 Elite.
public enum GlymurClocks {
    /// The board crystal. Clock controllers see it halved.
    public static var crystalHertz: UInt64 { 38_400_000 }
    public static var referenceHertz: UInt64 { 19_200_000 }
    public static var sleepHertz: UInt64 { 32_000 }

    public static func table(_ b: GlymurClockBlock) -> ClockTable {
        switch b {
        case .gcc: return gcc
        case .tcsr: return tcsr
        case .gpucc: return gpucc
        case .gxclkctl: return gxclkctl
        case .dispcc: return dispcc
        case .camcc: return camcc
        case .lpasscc: return lpasscc
        case .lpassAudioCC: return lpassAudioCC
        }
    }

    public static func block(compatible: UnsafeRawBufferPointer) -> GlymurClockBlock? {
        var i: UInt8 = 0
        while let b = GlymurClockBlock(rawValue: i) {
            if Bytes.equal(compatible, table(b).compatible) { return b }
            i += 1
        }
        return nil
    }

    /// The global controller clock that must run before a secondary
    /// controller's registers answer.
    public static func accessClock(_ b: GlymurClockBlock) -> UInt32? {
        switch b {
        case .gpucc, .gxclkctl: return 54
        case .dispcc: return 42
        case .camcc: return 29
        default: return nil
        }
    }

    /// Global controller clocks of serial engine `engine` in wrapper `wrapper`.
    public static func serialClocks(wrapper: Int, engine: Int) -> (master: UInt32, slave: UInt32, engine: UInt32)? {
        guard wrapper >= 0, wrapper < 3, engine >= 0, engine < 8 else { return nil }
        let w = UInt32(wrapper)
        return (265 + w * 2, 266 + w * 2, 201 + w * 24 + UInt32(engine) * 2)
    }
}

/// Every Glymur clock controller at a stable address. Secondary blocks are
/// added once their power rails are up.
public struct GlymurClockSet<R: RegisterAccess, C: DriverClock> {
    public typealias Block = ClockBlock<R, C>
    /// Arena bytes for all blocks together.
    public static var storage: Int { 48 * 1024 }

    let slots: UnsafeMutableBufferPointer<UnsafeMutablePointer<Block>?>
    let arena: SharedArena
    public let timer: C
    public let policy: ClockPolicy

    public init?(clock: C, arena: inout StorageArena, policy: ClockPolicy = .safe) {
        let own = arena.bytes(GlymurClockSet.storage)
        guard own.count > 0 else { return nil }
        var sub = StorageArena(own)
        guard let a = sub.place(sub) else { return nil }
        a.pointee = sub
        self.arena = SharedArena(a)
        slots = self.arena.table(UnsafeMutablePointer<Block>?.self, 8)
        guard slots.count == 8 else { return nil }
        slots.initialize(repeating: nil)
        timer = clock; self.policy = policy
    }

    /// Loads one controller. For a secondary controller this also turns on
    /// its access clock and its critical clocks.
    @discardableResult
    public mutating func add(_ b: GlymurClockBlock, regs: R) -> DriverStatus {
        let i = Int(b.rawValue)
        if slots[i] != nil { return .success }
        let main = slots[0]
        if let access = GlymurClocks.accessClock(b) {
            guard let main else { return .notReady }
            let s = main.pointee.enable(clock: access)
            guard s == .success else { return s }
        }
        guard var block = Block(table: GlymurClocks.table(b), regs: regs, clock: timer, arena: &arena.arena.pointee, policy: policy)
        else { return .exhausted }
        if let main, b != .gcc { block.attach(upstream: main) }
        guard let p = arena.arena.pointee.place(block) else { return .exhausted }
        slots[i] = p
        return b == .tcsr ? .success : p.pointee.startCritical()
    }

    public func block(_ b: GlymurClockBlock) -> UnsafeMutablePointer<Block>? { slots[Int(b.rawValue)] }
    public func handle(_ b: GlymurClockBlock) -> ClockShared<R, C>? { block(b).map { ClockShared($0) } }

    public func describe(into w: inout TextWriter, includeOff: Bool = false) {
        var i = 0
        while i < 8 { slots[i]?.pointee.describe(into: &w, includeOff: includeOff); i += 1 }
    }
}
