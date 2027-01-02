import SwiftOSDriverCore

// Minimal UEFI 2.x bindings. Tables are read by byte offset from the
// specification layouts.

typealias EFIStatus = UInt64
typealias EFIHandle = UInt64

enum EFI {
    static var success: EFIStatus { 0 }
    static var loaderData: UInt64 { 2 }

    static func u8(_ a: UInt64) -> UInt8 { UnsafeRawPointer(bitPattern: UInt(a))!.load(as: UInt8.self) }
    static func u16(_ a: UInt64) -> UInt16 { UnsafeRawPointer(bitPattern: UInt(a))!.loadUnaligned(as: UInt16.self) }
    static func u32(_ a: UInt64) -> UInt32 { UnsafeRawPointer(bitPattern: UInt(a))!.loadUnaligned(as: UInt32.self) }
    static func u64(_ a: UInt64) -> UInt64 { UnsafeRawPointer(bitPattern: UInt(a))!.loadUnaligned(as: UInt64.self) }

    static func view(_ a: UInt64, _ count: Int) -> UnsafeRawBufferPointer {
        UnsafeRawBufferPointer(start: UnsafeRawPointer(bitPattern: UInt(a)), count: count)
    }

    static func address(_ p: UnsafeRawPointer?) -> UInt64 { UInt64(UInt(bitPattern: p)) }

    static func function<F>(_ table: UInt64, _ offset: UInt64, _: F.Type) -> F {
        unsafeBitCast(UInt(u64(table + offset)), to: F.self)
    }
}

typealias Fn0 = @convention(c) (UInt64) -> UInt64
typealias Fn1 = @convention(c) (UInt64, UInt64) -> UInt64
typealias Fn2 = @convention(c) (UInt64, UInt64, UInt64) -> UInt64
typealias Fn3 = @convention(c) (UInt64, UInt64, UInt64, UInt64) -> UInt64
typealias Fn4 = @convention(c) (UInt64, UInt64, UInt64, UInt64, UInt64) -> UInt64
typealias Fn6 = @convention(c) (UInt64, UInt64, UInt64, UInt64, UInt64, UInt64, UInt64) -> UInt64

/// Calls `body` with the address of a temporary value.
func withOut<T, R>(_ value: inout T, _ body: (UInt64) -> R) -> R {
    withUnsafeMutableBytes(of: &value) { body(EFI.address($0.baseAddress)) }
}

struct GUID {
    var low: UInt64
    var high: UInt64

    /// `tail` holds the last eight bytes in memory order, written as they
    /// appear in the textual GUID.
    init(_ a: UInt32, _ b: UInt16, _ c: UInt16, _ tail: UInt64) {
        low = UInt64(a) | UInt64(b) << 32 | UInt64(c) << 48
        high = tail.byteSwapped
    }

    func matches(_ address: UInt64) -> Bool {
        EFI.u64(address) == low && EFI.u64(address + 8) == high
    }

    static var acpi20: GUID { GUID(0x8868e871, 0xe4f1, 0x11d3, 0xbc22_0080_c73c_8881) }
    static var acpi10: GUID { GUID(0xeb9d2d30, 0x2d88, 0x11d3, 0x9a16_0090_273f_c14d) }
    static var smbios3: GUID { GUID(0xf2fd1544, 0x9794, 0x4a2c, 0x992e_e5bb_cf20_e394) }
    static var smbios: GUID { GUID(0xeb9d2d31, 0x2d88, 0x11d3, 0x9a16_0090_273f_c14d) }
    static var deviceTree: GUID { GUID(0xb1b621d5, 0xf19c, 0x41a5, 0x830b_d915_2c69_aae0) }
    static var global: GUID { GUID(0x8be4df61, 0x93ca, 0x11d2, 0xaa0d_00e0_9803_2b8c) }
    static var loadedImage: GUID { GUID(0x5b1b31a1, 0x9562, 0x11d2, 0x8e3f_00a0_c969_723b) }
    static var fileSystem: GUID { GUID(0x964e5b22, 0x6459, 0x11d2, 0x8e39_00a0_c969_723b) }
    static var graphics: GUID { GUID(0x9042a9de, 0x23dc, 0x4a38, 0x96fb_7ade_d080_516a) }
    static var rng: GUID { GUID(0x3152bca5, 0xeade, 0x433d, 0x862e_c01c_dc29_1f44) }
    static var tcg2: GUID { GUID(0x607f766c, 0x7455, 0x42be, 0x930b_e4d7_6db2_720f) }
    static var pciIO: GUID { GUID(0x4cf5b200, 0x68b8, 0x4ca5, 0x9eec_b23e_3f50_029a) }
    static var blockIO: GUID { GUID(0x964e5b21, 0x6459, 0x11d2, 0x8e39_00a0_c969_723b) }
    static var devicePath: GUID { GUID(0x09576e91, 0x6d3f, 0x11d2, 0x8e39_00a0_c969_723b) }
    static var fileInfo: GUID { GUID(0x09576e92, 0x6d3f, 0x11d2, 0x8e39_00a0_c969_723b) }
    static var edidDiscovered: GUID { GUID(0x1c0c34f6, 0xd380, 0x41fa, 0xa049_8ad0_6c1a_66aa) }
    static var edidActive: GUID { GUID(0xbd8c1056, 0x9f36, 0x44ec, 0x92a8_a633_7f81_7986) }
    static var usbIO: GUID { GUID(0x2b2f68d6, 0x0cd2, 0x44cf, 0x8e8b_bba2_0b1b_5b75) }
    static var esrt: GUID { GUID(0xb122a263, 0x3661, 0x4f68, 0x9929_78f8_b5d6_2180) }
}

struct EFISystem {
    let image: EFIHandle
    let table: UInt64
    let boot: UInt64
    let runtime: UInt64

    init?(image: EFIHandle, table: UInt64) {
        guard table != 0, EFI.u64(table) == 0x5453_5953_2049_4249 else { return nil }
        self.image = image
        self.table = table
        runtime = EFI.u64(table + 88)
        boot = EFI.u64(table + 96)
        guard boot != 0, runtime != 0 else { return nil }
    }

    func service<F>(_ index: UInt64, _ type: F.Type) -> F {
        EFI.function(boot, 24 + index * 8, type)
    }

    var revision: UInt32 { EFI.u32(table + 8) }

    func allocate(_ count: Int) -> UnsafeMutableRawBufferPointer? {
        var pointer: UInt64 = 0
        let status = withOut(&pointer) { service(5, Fn2.self)(EFI.loaderData, UInt64(count), $0) }
        guard status == EFI.success, pointer != 0 else { return nil }
        let buffer = UnsafeMutableRawBufferPointer(start: UnsafeMutableRawPointer(bitPattern: UInt(pointer)), count: count)
        buffer.initializeMemory(as: UInt8.self, repeating: 0)
        return buffer
    }

    func allocate<T>(_ type: T.Type, count: Int) -> UnsafeMutableBufferPointer<T>? {
        allocate(MemoryLayout<T>.stride * count)?.bindMemory(to: T.self)
    }

    func free(_ pointer: UInt64) {
        if pointer != 0 { _ = service(6, Fn0.self)(pointer) }
    }

    func stall(microseconds: UInt64) { _ = service(28, Fn0.self)(microseconds) }

    func disableWatchdog() { _ = service(29, Fn3.self)(0, 0, 0, 0) }

    func handleProtocol(_ handle: EFIHandle, _ guid: GUID) -> UInt64? {
        var guid = guid
        var interface: UInt64 = 0
        let status = withOut(&guid) { g in withOut(&interface) { service(16, Fn2.self)(handle, g, $0) } }
        return status == EFI.success && interface != 0 ? interface : nil
    }

    func locateProtocol(_ guid: GUID) -> UInt64? {
        var guid = guid
        var interface: UInt64 = 0
        let status = withOut(&guid) { g in withOut(&interface) { service(37, Fn2.self)(g, 0, $0) } }
        return status == EFI.success && interface != 0 ? interface : nil
    }

    func forEachHandle(_ guid: GUID, _ body: (EFIHandle) -> Void) {
        var guid = guid
        withOut(&guid) { locateHandles(2, $0, 1024, body) }
    }

    func forEachHandle(_ body: (EFIHandle) -> Void) { locateHandles(0, 0, 8192, body) }

    private func locateHandles(_ type: UInt64, _ guid: UInt64, _ limit: UInt64, _ body: (EFIHandle) -> Void) {
        var count: UInt64 = 0
        var handles: UInt64 = 0
        let status = withOut(&count) { c in withOut(&handles) { service(36, Fn4.self)(type, guid, 0, c, $0) } }
        guard status == EFI.success, handles != 0 else { return }
        var index: UInt64 = 0
        while index < min(count, limit) {
            body(EFI.u64(handles + index * 8))
            index += 1
        }
        free(handles)
    }

    func configurationTable(_ guid: GUID) -> UInt64? {
        let count = min(EFI.u64(table + 104), 256)
        let entries = EFI.u64(table + 112)
        var index: UInt64 = 0
        while index < count {
            let entry = entries + index * 24
            if guid.matches(entry) { return EFI.u64(entry + 16) }
            index += 1
        }
        return nil
    }

    /// Copies the memory map into `buffer`.
    func memoryMap(into buffer: UnsafeMutableRawBufferPointer) -> (size: Int, stride: Int)? {
        var size = UInt64(buffer.count)
        var key: UInt64 = 0
        var stride: UInt64 = 0
        var version: UInt64 = 0
        let base = EFI.address(buffer.baseAddress)
        let status = withOut(&size) { s in withOut(&key) { k in withOut(&stride) { d in
            withOut(&version) { v in service(4, Fn4.self)(s, base, k, d, v) }
        } } }
        guard status == EFI.success else { return nil }
        return (Int(size), Int(stride))
    }

    /// Reads a small integer UEFI global variable.
    func variable(_ name: StaticString, bytes: UInt64 = 1) -> UInt64? {
        var guid = GUID.global
        var size = bytes
        var value: UInt64 = 0
        let status = withUTF16(name) { n in withOut(&guid) { g in withOut(&size) { s in
            withOut(&value) { v in EFI.function(runtime, 24 + 6 * 8, Fn4.self)(n, g, 0, s, v) }
        } } }
        return status == EFI.success && size == bytes ? value : nil
    }

    var bootDevice: EFIHandle {
        guard let loaded = handleProtocol(image, .loadedImage) else { return 0 }
        return EFI.u64(loaded + 24)
    }

    func reset(shutdown: Bool) {
        _ = EFI.function(runtime, 24 + 10 * 8, Fn3.self)(shutdown ? 2 : 0, 0, 0, 0)
    }

    // MARK: Console

    func print(_ bytes: UnsafeRawBufferPointer, scratch: UnsafeMutableBufferPointer<UInt16>) {
        let out = EFI.u64(table + 64)
        guard out != 0 else { return }
        let write = EFI.function(out, 8, Fn1.self)
        var used = 0
        func flush() {
            scratch[used] = 0
            _ = write(out, EFI.address(scratch.baseAddress))
            used = 0
        }
        var index = 0
        while index < bytes.count {
            if used + 3 >= scratch.count { flush() }
            if bytes[index] == 10 {
                scratch[used] = 13
                used += 1
            }
            scratch[used] = UInt16(bytes[index])
            used += 1
            index += 1
        }
        if used > 0 { flush() }
    }

    func clearScreen() {
        let out = EFI.u64(table + 64)
        if out != 0 { _ = EFI.function(out, 48, Fn0.self)(out) }
    }

    /// Returns the Unicode value of a pending key, 0 for a non-character
    /// key, or nil when nothing is pending.
    func readKey() -> UInt16? {
        let input = EFI.u64(table + 48)
        guard input != 0 else { return nil }
        var key: UInt32 = 0
        let status = withOut(&key) { EFI.function(input, 8, Fn1.self)(input, $0) }
        return status == EFI.success ? UInt16(truncatingIfNeeded: key >> 16) : nil
    }
}

/// Passes a short ASCII string as NUL-terminated UCS-2.
func withUTF16<R>(_ text: StaticString, _ body: (UInt64) -> R) -> R {
    withUTF16(Bytes.view(text), body)
}

func withUTF16<R>(_ text: UnsafeRawBufferPointer, _ body: (UInt64) -> R) -> R {
    var storage = UTF16Scratch()
    return withUnsafeMutableBytes(of: &storage) { raw in
        let chars = raw.bindMemory(to: UInt16.self)
        let count = min(text.count, chars.count - 1)
        var index = 0
        while index < count {
            chars[index] = UInt16(text[index])
            index += 1
        }
        chars[count] = 0
        return body(EFI.address(raw.baseAddress))
    }
}

struct UTF16Scratch {
    typealias W = (UInt64, UInt64, UInt64, UInt64)
    var a: (W, W, W, W) = ((0, 0, 0, 0), (0, 0, 0, 0), (0, 0, 0, 0), (0, 0, 0, 0))
}

/// Opens the root directory of the filesystem on `device`.
func openVolumeRoot(_ system: EFISystem, _ device: EFIHandle) -> UInt64? {
    guard device != 0, let fs = system.handleProtocol(device, .fileSystem) else { return nil }
    var root: UInt64 = 0
    let status = withOut(&root) { EFI.function(fs, 8, Fn1.self)(fs, $0) }
    return status == EFI.success && root != 0 ? root : nil
}

/// The filesystem the probe was loaded from. It is the only writable volume.
struct EFIVolume {
    let root: UInt64

    init(root: UInt64) { self.root = root }

    init?(system: EFISystem) {
        guard let root = openVolumeRoot(system, system.bootDevice) else { return nil }
        self.root = root
    }

    static var read: UInt64 { 1 }
    static var write: UInt64 { 3 }
    static var create: UInt64 { 0x8000_0000_0000_0003 }

    func open(_ path: UnsafeRawBufferPointer, mode: UInt64, attributes: UInt64 = 0) -> UInt64? {
        var file: UInt64 = 0
        let status = withUTF16(path) { p in
            withOut(&file) { EFI.function(root, 8, Fn4.self)(root, $0, p, mode, attributes) }
        }
        return status == EFI.success && file != 0 ? file : nil
    }

    static func close(_ file: UInt64) { _ = EFI.function(file, 16, Fn0.self)(file) }

    func exists(_ path: StaticString) -> Bool { exists(Bytes.view(path)) }

    func exists(_ path: UnsafeRawBufferPointer) -> Bool {
        guard let file = open(path, mode: Self.read) else { return false }
        Self.close(file)
        return true
    }

    func makeDirectory(_ path: UnsafeRawBufferPointer) -> Bool {
        guard let file = open(path, mode: Self.create, attributes: 0x10) else { return false }
        Self.close(file)
        return true
    }

    func write(_ path: UnsafeRawBufferPointer, _ data: UnsafeRawBufferPointer) -> Bool {
        if let old = open(path, mode: Self.write) {
            _ = EFI.function(old, 24, Fn0.self)(old) // Delete also closes.
        }
        guard let file = open(path, mode: Self.create) else { return false }
        defer { Self.close(file) }
        var size = UInt64(data.count)
        let status = withOut(&size) {
            EFI.function(file, 40, Fn2.self)(file, $0, EFI.address(data.baseAddress))
        }
        let flushed = EFI.function(file, 80, Fn0.self)(file)
        return status == EFI.success && flushed == EFI.success && size == UInt64(data.count)
    }

    /// Reads a whole file; fails if it does not fit in `buffer`.
    func read(_ path: StaticString, into buffer: UnsafeMutableRawBufferPointer) -> Int? {
        read(Bytes.view(path), into: buffer)
    }

    func read(_ path: UnsafeRawBufferPointer, into buffer: UnsafeMutableRawBufferPointer) -> Int? {
        guard let file = open(path, mode: Self.read) else { return nil }
        defer { Self.close(file) }
        let readFn = EFI.function(file, 32, Fn2.self)
        var size = UInt64(buffer.count)
        let status = withOut(&size) { readFn(file, $0, EFI.address(buffer.baseAddress)) }
        guard status == EFI.success else { return nil }
        if Int(size) == buffer.count {
            var extra: UInt64 = 1
            var byte: UInt8 = 0
            let more = withOut(&extra) { e in withOut(&byte) { readFn(file, e, $0) } }
            if more != EFI.success || extra != 0 { return nil }
        }
        return Int(size)
    }
}
