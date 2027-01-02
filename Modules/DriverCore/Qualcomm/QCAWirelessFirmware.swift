// Firmware selection and the WCN7850's share of the QMI conversation.

/// Where the main image came from.
public enum QCAWirelessImageSource: UInt8 { case none, container, split, captured }
/// How the board data was matched.
public enum QCAWirelessBoardMatch: UInt8 { case none, variant, exact, generic, file }

public extension QCAWirelessFiles {
    static var directory: StaticString { "ath12k/WCN7850/hw2.0/" }
    static var boardLimit: Int { 256 << 10 }

    static func file<F: FirmwareStore>(_ store: F, _ name: StaticString) -> UnsafeRawBufferPointer? {
        withUnsafeTemporaryAllocation(byteCount: 64, alignment: 1) { b in
            var w = TextWriter(storage: b)
            w.text(directory); w.text(name)
            guard let f = store.image(w.written), f.count > 0 else { return nil }
            return f
        }
    }

    /// True for a combined WCN7850 image: an ARM ELF32 whose hash table and
    /// first-stage segments all lie inside the 512 KiB the boot ROM reads.
    static func isCombinedImage(_ b: UnsafeRawBufferPointer) -> Bool {
        guard b.count >= 52, b.count <= 32 << 20, Bytes.r32(b, 0) == 0x464c_457f, b[4] == 1, b[5] == 1,
              Bytes.r16(b, 18) == 40, Bytes.r16(b, 42) == 32 else { return false }
        let table = Int(Bytes.r32(b, 28)), n = Int(Bytes.r16(b, 44))
        guard n > 0, n <= 128, Bytes.fits(b.count, at: table, length: n * 32) else { return false }
        var hash = false, first = false, rest = false, i = 0
        while i < n {
            let h = table + i * 32
            let off = Int(Bytes.r32(b, h + 4)), size = Int(Bytes.r32(b, h + 16))
            let kind = (Bytes.r32(b, h + 24) >> 24) & 7
            i += 1
            if size == 0 { continue }
            guard Bytes.fits(b.count, at: off, length: size) else { return false }
            switch kind {
            case 2: guard off + size <= 512 << 10 else { return false }; hash = true
            case 3: guard off + size <= 512 << 10 else { return false }; first = true
            case 7: break
            default: rest = true
            }
        }
        return hash && first && rest
    }

    /// Finds the main and companion images. The image captured from UEFI
    /// has the same layout as `amss.bin` and serves when that is absent.
    static func images<F: FirmwareStore>(_ store: F)
        -> (main: UnsafeRawBufferPointer, companion: UnsafeRawBufferPointer, source: QCAWirelessImageSource)? {
        if let c = file(store, "firmware-2.bin"), let a = firmware(c, 2), let m = firmware(c, 3),
           isCombinedImage(a), m.count > 0 { return (a, m, .container) }
        guard let m = file(store, "m3.bin"), m.count <= 4 << 20 else { return nil }
        if let a = file(store, "amss.bin"), isCombinedImage(a) { return (a, m, .split) }
        if let a = file(store, "amssall_hmt.bin") ?? store.image("amssall_hmt.bin"), isCombinedImage(a) {
            return (a, m, .captured)
        }
        return nil
    }

    /// Board data, or regulatory data when `regulatory` is set.
    static func select<F: FirmwareStore>(_ store: F, subVendor: UInt16, subDevice: UInt16, info: QCAWirelessInfo,
                                         variant: HardwareName = HardwareName(), regulatory: Bool = false)
        -> (data: UnsafeRawBufferPointer, match: QCAWirelessBoardMatch)? {
        func capped(_ b: UnsafeRawBufferPointer) -> UnsafeRawBufferPointer { Bytes.part(b, 0, min(b.count, boardLimit)) }
        if let all = file(store, "board-2.bin") {
            let hit: (UnsafeRawBufferPointer, QCAWirelessBoardMatch)? =
                withUnsafeTemporaryAllocation(byteCount: 256, alignment: 1) { b in
                    func exact(_ withVariant: Bool) -> UnsafeRawBufferPointer? {
                        var w = TextWriter(storage: b)
                        boardName(vendor: 0x17cb, device: 0x1107, subVendor: subVendor, subDevice: subDevice,
                                  chip: info.chip, board: info.board, &w)
                        if withVariant { w.text(",variant="); w.name(variant) }
                        return board(all, name: w.written, regulatory: regulatory)
                    }
                    if !variant.isEmpty, let d = exact(true) { return (d, .variant) }
                    if let d = exact(false) { return (d, .exact) }
                    var w = TextWriter(storage: b)
                    if regulatory { w.text("bus=pci") } else { fallbackName(chip: info.chip, board: 0xff, &w) }
                    return board(all, name: w.written, regulatory: regulatory).map { ($0, .generic) }
                }
            if let hit, hit.0.count > 0 { return (capped(hit.0), hit.1) }
        }
        return file(store, regulatory ? "regdb.bin" : "board.bin").map { (capped($0), .file) }
    }
}

public extension QCAWirelessLoader {
    /// Optional capability query that older firmware rejects.
    mutating func probe() {
        let saved = client.timeout
        client.timeout = min(saved, 2_000_000)
        _ = client.call(0x57)
        client.timeout = saved
    }

    static func grants(_ kind: UInt32) -> Bool {
        kind == 1 || kind == 3 || kind == 4 || kind == 8 || kind == 9 || kind == 0xb
    }

    /// Grants memory the way WCN7850 firmware expects. Kinds the host does
    /// not serve get an empty grant. When a chunk above 512 KiB cannot be
    /// had, an empty reply makes firmware ask again in smaller pieces.
    mutating func provideChunks(_ allocate: (Int, UInt32, UInt32) -> UInt64?) -> DriverStatus {
        var round = 0
        while round < 3 {
            round += 1
            guard let m = client.waitFor(0x35) else { return .timedOut }
            guard let f = m.field(1), f.count >= 1 else { return .fault }
            let s = withUnsafeTemporaryAllocation(of: UInt64.self, capacity: 104) { g -> DriverStatus in
                var r = ByteReader(f)
                let n = Int(r.u8())
                guard n <= 52 else { return .fault }
                var total: UInt64 = 0, i = 0
                while i < n {
                    var size = r.u32()
                    let kind = r.u32()
                    r.skip(Int(r.u8()) * 13)
                    guard r.ok else { return .fault }
                    if !Self.grants(kind) { size = 0 }
                    total += UInt64(size)
                    guard total <= memoryBudget else { return .exhausted }
                    g[i * 2] = 0; g[i * 2 + 1] = UInt64(size) | UInt64(kind) << 32
                    i += 1
                }
                i = 0
                while i < n {
                    let size = UInt32(truncatingIfNeeded: g[i * 2 + 1])
                    if size > 0 {
                        guard let a = allocate(i, size, UInt32(g[i * 2 + 1] >> 32)) else {
                            return size > 512 << 10 ? .busy : .exhausted
                        }
                        g[i * 2] = a
                    }
                    i += 1
                }
                return ask(0x36) { q in
                    q.begin(1); q.put(UInt64(n), 1)
                    var k = 0
                    while k < n { q.put(g[k * 2], 8); q.put(g[k * 2 + 1], 8); q.put(0, 1); k += 1 }
                    q.end()
                }
            }
            if s == .busy {
                let t = ask(0x36) { q in q.field(1, 0, 1) }
                // A refusal without an error code acknowledges the retry.
                if t == .success || (t == .fault && client.rawError == 0 && client.lastError == 1) { continue }
                return t
            }
            guard s == .success else { return s }
            return client.waitFor(0x37) != nil ? .success : .timedOut
        }
        return .exhausted
    }

    /// Enables firmware logging, describes the copy engines, and enters
    /// mission mode.
    mutating func start(shadows: UnsafeBufferPointer<UInt32>) -> DriverStatus {
        let s = ask(0x2f) { q in q.field(0x10, 1, 1) }
        guard s == .success else { return s }
        let c = withUnsafeTemporaryAllocation(of: QCACopyEngine.self, capacity: 9) { e -> DriverStatus in
            withUnsafeTemporaryAllocation(of: QCAServiceRoute.self, capacity: 14) { r -> DriverStatus in
                var i = 0
                while i < 9 {
                    let dir: UInt32 = i == 0 || i == 3 || i == 4 ? 2 : i == 7 ? 4 : i >= 6 ? 3 : 1
                    let n: UInt32 = i == 4 ? 256 : i == 7 ? 0 : 32
                    let b: UInt32 = i == 4 ? 256 : i == 7 ? 0 : i >= 6 ? 16384 : 2048
                    e[i] = QCACopyEngine(UInt32(i), dir, n, b, i == 4 || i == 7 ? 8 : 0)
                    i += 1
                }
                let services: [7 of UInt32] = [0x104, 0x102, 0x101, 0x103, 0x100, 1, 0x300]
                i = 0
                while i < 7 {
                    r[i * 2] = QCAServiceRoute(services[i], 2, i == 5 ? 0 : i == 6 ? 4 : 3)
                    r[i * 2 + 1] = QCAServiceRoute(services[i], 1, i == 6 ? 1 : 2)
                    i += 1
                }
                return configure(UnsafeBufferPointer(e), UnsafeBufferPointer(r), shadows: shadows)
            }
        }
        return c == .success ? setRunning(true) : c
    }
}
