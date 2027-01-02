import SwiftOSDriverCore

/// A compiled program resident in GPU memory.
public struct AdrenoProgram {
    public var address: UInt64 = 0
    /// Length in 128-byte units.
    public var units: UInt32 = 0
    /// Vector registers per lane.
    public var footprint: UInt32 = 1
    public var branchStack: UInt32 = 0
    public var textures = false
    public init() {}
    public init(address: UInt64, _ a: IR3Assembler, textures: Bool = false) {
        self.address = address
        units = UInt32(a.units)
        footprint = UInt32(a.footprint)
        branchStack = UInt32(a.branchStack)
        self.textures = textures
    }
    var control: UInt32 { (footprint & 0x3f) << 7 | (branchStack & 0x7f) << 13 }
    /// Wide waves only while several of them fit the register file.
    var wide: Bool { footprint <= 16 }
    var config: UInt32 { 0x100 | (textures ? 3 : 0) }
}

/// Per-draw and per-dispatch resources every program sees.
public struct AdrenoBindings {
    /// Uniform block 0.
    public var uniforms: UInt64 = 0
    public var uniformVectors: UInt32 = 0
    /// Bindless descriptor table 0.
    public var descriptors: UInt64 = 0
    public init(uniforms: UInt64, vectors: UInt32, descriptors: UInt64 = 0) {
        self.uniforms = uniforms; uniformVectors = vectors; self.descriptors = descriptors
    }
}

enum Op {
    static let skipIndirect: UInt8 = 0x1d
    static let loadGeometry: UInt8 = 0x32
    static let dispatch: UInt8 = 0x33
    static let loadFragment: UInt8 = 0x34
    static let draw: UInt8 = 0x38
    static let drawState: UInt8 = 0x43
    static let mode: UInt8 = 0x63
    static let visibilityOverride: UInt8 = 0x64

    static let cleanDepth: UInt8 = 0x20, cleanColor: UInt8 = 0x21, invalidateReject: UInt8 = 0x28, label: UInt8 = 0x3f
    static let both: UInt32 = 3
    /// Render thread only, with concurrent binning off.
    static let render: UInt32 = 1 << 27 | 1
}

/// Builds an Adreno 8xx command stream for compute and direct rendering.
/// All work runs on the render thread. Failure is sticky in `ok`.
public struct AdrenoStream {
    let storage: UnsafeMutableBufferPointer<UInt32>
    public private(set) var count = 0
    public private(set) var ok = true
    var dirty = false
    var ceiling: Int

    public init(_ storage: UnsafeMutableBufferPointer<UInt32>) { self.storage = storage; ceiling = storage.count }

    public init(_ memory: UnsafeMutableRawBufferPointer) {
        let n = memory.count / 4
        storage = UnsafeMutableBufferPointer(start: memory.baseAddress?.bindMemory(to: UInt32.self, capacity: n), count: n)
        ceiling = n
    }

    public var words: UnsafeBufferPointer<UInt32> { UnsafeBufferPointer(start: storage.baseAddress, count: count) }
    public var byteCount: UInt32 { UInt32(count * 4) }
    public mutating func fail() { ok = false }

    mutating func put(_ v: UInt32) {
        guard ok, count < ceiling else { ok = false; return }
        storage[count] = v
        count += 1
    }
    mutating func put(address a: UInt64) { put(UInt32(truncatingIfNeeded: a)); put(UInt32(truncatingIfNeeded: a >> 32)) }

    mutating func packet(_ op: UInt8, _ n: Int) {
        guard n < ceiling - count, let h = PM4.commandHeader(op, count: UInt32(n)) else { ok = false; return }
        put(h)
    }
    mutating func command(_ op: UInt8) { packet(op, 0) }
    mutating func command(_ op: UInt8, _ a: UInt32) { packet(op, 1); put(a) }
    mutating func event(_ e: UInt8) { command(PM4.eventWrite, PM4.event7(e)) }
    mutating func idle() { command(PM4.waitForIdle) }

    mutating func registers(_ r: UInt32, _ n: Int) {
        guard n < ceiling - count, let h = PM4.registerHeader(r, count: UInt32(n)) else { ok = false; return }
        put(h)
    }
    mutating func set(_ r: UInt32, _ v: UInt32) { registers(r, 1); put(v) }
    mutating func set(_ r: UInt32, _ a: UInt32, _ b: UInt32) { registers(r, 2); put(a); put(b) }
    mutating func set(_ r: UInt32, address a: UInt64) { registers(r, 2); put(address: a) }
    mutating func zero(_ r: UInt32, _ n: Int = 1) {
        registers(r, n)
        var i = 0
        while i < n { put(0); i += 1 }
    }

    // MARK: Frame

    /// Resets shared state. `tileBytes` is the on-chip memory size and
    /// `border` a zeroed page for border colors.
    public mutating func begin(tileBytes: UInt32, border: UInt64) {
        command(PM4.threadControl, Op.both)
        event(PM4.eventInvalidateColor)
        event(PM4.eventInvalidateDepth)
        event(Op.invalidateReject)
        event(PM4.eventInvalidate)
        idle()
        set(0xab1f, 0x3f)
        idle()

        zero(0x8228, 6)
        zero(0x8818, 7)
        zero(0x8899); set(0x88f1, 1)
        zero(0xab01, 2); zero(0xab23)
        zero(0xb182, 2)
        set(0x980b, 0x80_0280); set(0x9b00, 0x3f00)
        set(0xae0f, 0x3f)
        zero(0xab09); zero(0xa9a8)
        set(0xab00, 5)
        set(0xa009, 3)
        set(0x8811, 0x10)
        set(0x8213, 2)
        zero(0x9310); zero(0x9312, 2)
        set(0x9305, 1)
        zero(0x8234)
        set(0xb309, 0x10a2)
        set(0xa9cb, 0xfc)
        zero(0xa007); zero(0x8864); zero(0xaa0c)
        set(0xb302, address: border)
        set(0xb180, address: border)
        set(0x9814, 0x40000, 0x4040)
        zero(0xa980)
        set(0xa827, 0x102)
        zero(0x8c34)
        carve(tileBytes)

        packet(Op.drawState, 3); put(0x40000); put(0); put(0)
        command(PM4.threadControl, Op.render)
    }

    /// Splits the top of on-chip memory between the geometry buffers and
    /// the color and depth caches. Each slice brings two cache units.
    mutating func carve(_ total: UInt32) {
        let units = max(2, total / (21 << 18) * 2)
        let side: UInt32 = 32 << 10, attributes: UInt32 = 128 << 10, positions: UInt32 = 64 << 10
        let color: UInt32 = 128 << 10, depth: UInt32 = 192 << 10
        guard total >= units * (side + attributes + positions + color + depth) else { fail(); return }
        let sideAt = total - units * side
        let attributesAt = sideAt - units * attributes
        let positionsAt = attributesAt - units * positions
        let colorAt = positionsAt - units * color
        let depthAt = colorAt - units * depth
        set(0x88e5, colorAt >> 12 | (depthAt >> 12) << 16 | 3 << 30)
        registers(0x9314, 6)
        put(attributes); put(attributesAt); put(positions); put(positionsAt); put(side); put(sideAt)
        registers(0x9b16, 3)
        put(attributes); put(positions); put(side)
    }

    /// Makes every earlier write visible to later work and to the CPU.
    public mutating func barrier() {
        event(Op.cleanColor)
        event(Op.cleanDepth)
        event(PM4.eventInvalidateColor)
        event(PM4.eventInvalidateDepth)
        event(PM4.eventClean)
        event(PM4.eventInvalidate)
        command(PM4.waitMemoryWrites)
        idle()
        command(PM4.waitForEngine)
        dirty = false
    }

    public mutating func write(_ address: UInt64, _ value: UInt32) {
        packet(PM4.memoryWrite, 3); put(address: address); put(value)
        dirty = true
    }

    /// Appends work built by the command processor helpers.
    mutating func append(_ body: (inout AdrenoCommands) -> Void) {
        guard ok, count < ceiling else { fail(); return }
        var e = AdrenoCommands(UnsafeMutableBufferPointer(rebasing: storage[count..<ceiling]))
        body(&e)
        e.barrier()
        guard e.ok else { fail(); return }
        count += e.count
        dirty = true
    }

    /// Closes the stream and returns its length in bytes.
    public mutating func finish() -> UInt32? {
        barrier()
        command(PM4.threadControl, Op.both)
        return ok ? byteCount : nil
    }

    // MARK: Programs

    mutating func uniformBlock(_ op: UInt8, stage: UInt32, _ b: AdrenoBindings) {
        guard b.uniformVectors > 0 else { return }
        guard b.uniforms & 0xf == 0, b.uniformVectors < 0x8000 else { fail(); return }
        packet(op, 5)
        put(2 << 14 | stage << 18 | 1 << 22)
        put(0); put(0)
        put(address: b.uniforms | UInt64(b.uniformVectors) << 49)
    }

    // MARK: Compute

    /// Runs a compute program. Lane coordinates arrive in r0.xyz and the
    /// workgroup in r48.xyz.
    public mutating func dispatch(_ p: AdrenoProgram, _ b: AdrenoBindings,
                                  local: (UInt32, UInt32, UInt32), groups: (UInt32, UInt32, UInt32)) {
        guard groups.0 > 0 && groups.1 > 0 && groups.2 > 0 else { return }
        guard local.0 > 0 && local.1 > 0 && local.2 > 0, local.0 * local.1 * local.2 <= 1024,
              p.address & 0x7f == 0, p.units > 0 else { fail(); return }
        if dirty { barrier() }
        set(0xab1f, 0x20)
        set(0xab00, 5)
        set(0xa9cd, 0x102)
        set(0xa9bb, p.config)
        // This generation dispatches compute in wave pairs and wants the
        // wide setting in all three places.
        set(0xa9b0, 0x8010_0000 | p.control)
        set(0xa9bc, p.units)
        registers(0xa9b3, 7)
        put(0); put(address: p.address); put(0); put(0); put(0); put(0)
        zero(0xa9bd, 2)
        zero(0xa9c5, 2)
        set(0xa9b1, 1)
        set(0xa9c2, 0x00fc_fcc0, 0x1fc)

        if p.textures { set(0xa9e8, address: b.descriptors | 3) }
        uniformBlock(Op.loadFragment, stage: 0xd, b)

        command(PM4.setMarker, 8)
        let tile = UInt32(16) >> UInt32(min(local.1.trailingZeroBitCount, 4))
        set(0xa9db, 0x2fc | 4 << 20 | tile << 26)
        let shape = (local.0 - 1) << 2 | (local.1 - 1) << 12 | (local.2 - 1) << 22
        registers(0xa9d4, 7)
        put(3 | shape)
        put(local.0 * groups.0); put(0)
        put(local.1 * groups.1); put(0)
        put(local.2 * groups.2); put(0)
        set(0xa9df, shape)
        packet(Op.dispatch, 4)
        put(0); put(groups.0); put(groups.1); put(groups.2)
        dirty = true
    }
}
