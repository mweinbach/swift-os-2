import SwiftOSDriverCore

// MARK: - Helpers

func cat(_ parts: [UInt8]...) -> [UInt8] { parts.flatMap { $0 } }
func zeros(_ n: Int) -> [UInt8] { [UInt8](repeating: 0, count: n) }
func pattern(_ n: Int, _ seed: Int = 0) -> [UInt8] { (0..<n).map { UInt8(truncatingIfNeeded: $0 &* 31 &+ seed &* 7 &+ 1) } }
func bd(_ a: UInt64) -> [UInt8] { le(a, 6) }
func rev(_ a: [UInt8]) -> [UInt8] { a.reversed() }
func words(_ w: Int...) -> [UInt8] { w.flatMap { le16($0) } }
func h(_ s: String) -> UnsafeRawBufferPointer { keep(hexBytes(s)) }
func out16(_ body: (UnsafeMutableRawBufferPointer) -> Bool) -> [UInt8] {
    let b = bytes(16)
    check(body(b))
    return Array(b)
}
func key(_ a: [UInt8]) -> BluetoothKey { BluetoothKey(keep(a)) }
func raw(_ k: BluetoothKey) -> [UInt8] { k.withBytes { Array($0) } }

func event(_ code: UInt8, _ p: [UInt8]) -> [UInt8] { [code, UInt8(p.count)] + p }
func complete(_ op: Int, _ r: [UInt8] = [0]) -> [UInt8] { event(0x0e, [1] + le16(op) + r) }
func status(_ op: Int, _ s: UInt8 = 0) -> [UInt8] { event(0x0f, [s, 1] + le16(op)) }
func sig(_ code: UInt8, _ id: UInt8, _ d: [UInt8]) -> [UInt8] { [code, id] + le16(d.count) + d }

let local: UInt64 = 0x5612_3737_bfce
let remote: UInt64 = 0xa713_702d_cfc1
let privateAddress: UInt64 = 0x70_8194_0d_fbaa

// MARK: - Peer-side cryptography, written straight from the specification

func cmac(_ k: [UInt8], _ m: [UInt8]) -> [UInt8] { out16 { o in withBytes(k) { k in withBytes(m) { RadioCrypto.cmac(key: k, $0, into: o) } } } }
func aes(_ k: [UInt8], _ m: [UInt8]) -> [UInt8] { out16 { o in withBytes(k) { k in withBytes(m) { RadioCrypto.aesEncrypt(key: k, $0, into: o) } } } }
func xor(_ a: [UInt8], _ b: [UInt8]) -> [UInt8] { zip(a, b).map { $0 ^ $1 } }

enum Peer {
    static func f4(_ u: [UInt8], _ v: [UInt8], _ x: [UInt8], _ z: UInt8) -> [UInt8] { cmac(x, u + v + [z]) }
    static func f5(_ w: [UInt8], _ n1: [UInt8], _ n2: [UInt8], _ a1: [UInt8], _ a2: [UInt8]) -> (mac: [UInt8], ltk: [UInt8]) {
        let t = cmac(hexBytes("6c888391aaf5a53860370bdb5a6083be"), w)
        let m = cat(Array("btle".utf8), n1, n2, a1, a2, [1, 0])
        return (cmac(t, [0] + m), cmac(t, [1] + m))
    }
    static func f6(_ w: [UInt8], _ n1: [UInt8], _ n2: [UInt8], _ r: [UInt8], _ io: [UInt8], _ a1: [UInt8], _ a2: [UInt8]) -> [UInt8] {
        cmac(w, cat(n1, n2, r, io, a1, a2))
    }
    static func g2(_ u: [UInt8], _ v: [UInt8], _ x: [UInt8], _ y: [UInt8]) -> UInt32 { UInt32(getBE(cmac(x, u + v + y), 12) % 1_000_000) }
    static func c1(_ k: [UInt8], _ r: [UInt8], _ preq: [UInt8], _ pres: [UInt8], _ a1: [UInt8], _ a2: [UInt8]) -> [UInt8] {
        let p1 = cat(rev(pres), rev(preq), [a2[0], a1[0]])
        let p2 = cat(zeros(4), Array(a1[1...]), Array(a2[1...]))
        return aes(k, xor(aes(k, xor(r, p1)), p2))
    }
    static func s1(_ k: [UInt8], _ r1: [UInt8], _ r2: [UInt8]) -> [UInt8] { aes(k, Array(r1[8...]) + Array(r2[8...])) }
}

let secretB = hexBytes("529aa0670d72cd6497502ed473502b037e8803b5c60829a5a3caa219505530ba")
let publicB = hexBytes("f465e43ff23d3f1b9dc7dfc04da8758184dbc966204796eccf0d6cf5e16500cc0201d048bcbbd899eeefc424164e33c201c2b010ca6b4d43a8a155cad8ecb279")
let debugPublic = hexBytes("20b003d2f297be2c5e2c83a7e9f9a5b9eff49111acf4fddbcc0301480e359de6dc809c49652aeb6d63329abf5a52155c766345c28fed3024741c8ed01589d28b")
func wireKey(_ k: [UInt8]) -> [UInt8] { rev(Array(k[..<32])) + rev(Array(k[32...])) }

// MARK: - Simulated Security Manager responder

final class Responder {
    var io: UInt8 = 3
    var auth: UInt8 = 0x0d
    var size: UInt8 = 16
    var give: UInt8 = 0x06, want: UInt8 = 0x03
    var method = BluetoothPairingMethod.justWorks
    var passkey: UInt32 = 0
    var publicKey = publicB
    var reflect = false
    var tamperConfirm = false, tamperCheck = false
    var refuse: UInt8?
    var a1: [UInt8] = [0] + be(local, 6), a2: [UInt8] = [0] + be(remote, 6)
    var identity = rev(hexBytes("ec0234a357c8ad05341010a60a397d9b"))
    var identityAddress = remote
    var signing = pattern(16, 9), legacyKey = pattern(16, 5)

    var preq: [UInt8] = [], pres: [UInt8] = []
    var pkA: [UInt8] = [], dh: [UInt8] = []
    var na: [UInt8] = [], nb: [UInt8] = [], ca: [UInt8] = []
    var round = 0, counter = 0
    var shown: UInt32 = 0
    var session: [UInt8] = []
    var stored: [UInt8] = []
    var failure: UInt8?
    var received: [[UInt8]] = []
    var rng = MockRandom(99)
    var hold = false, held: [[UInt8]] = []

    var secure: Bool { auth & 8 != 0 }
    var usesPasskey: Bool { method == .displayPasskey || method == .enterPasskey }
    var r: [UInt8] { usesPasskey ? zeros(12) + be32(Int(passkey)) : zeros(16) }
    var z: UInt8 { usesPasskey ? 0x80 | UInt8((passkey >> UInt32(round)) & 1) : 0 }
    var xA: [UInt8] { Array(pkA[..<32]) }
    var xB: [UInt8] { Array(publicKey[..<32]) }

    func nonce() -> [UInt8] { let b = bytes(16); _ = rng.fill(b); return Array(b) }
    func fail(_ c: UInt8) -> [[UInt8]] { failure = c; return [[5, c]] }
    func mine() -> [UInt8] {
        nb = nonce()
        var c = secure ? Peer.f4(xB, xA, nb, z) : Peer.c1(r, nb, preq, pres, a1, a2)
        if tamperConfirm { c[0] ^= 1 }
        return [3] + rev(c)
    }
    func mask(_ k: [UInt8]) -> [UInt8] { Array(k[..<Int(size)]) + zeros(16 - Int(size)) }

    func handle(_ p: [UInt8]) -> [[UInt8]] {
        received.append(p)
        let d = Array(p[1...])
        switch p[0] {
        case 1:
            if let refuse { return [[5, refuse]] }
            preq = p; round = 0; failure = nil; session = []
            pres = [2, io, 0, auth, size, want & p[5], give & p[6]]
            return [pres]
        case 0x0c:
            pkA = wireKey(d)
            if reflect { return [[0x0c] + d] }
            let b = bytes(32)
            check(CurveP256.sharedSecret(privateKey: keep(secretB), peer: keep(pkA), into: b))
            dh = Array(b)
            return usesPasskey ? [[0x0c] + wireKey(publicKey)] : [[0x0c] + wireKey(publicKey), mine()]
        case 3:
            if hold { held.append(p); return [] }
            ca = rev(d)
            return [mine()]
        case 4:
            na = rev(d)
            if !secure {
                guard Peer.c1(r, na, preq, pres, a1, a2) == ca else { return fail(4) }
                session = mask(rev(Peer.s1(r, nb, na)))
                stored = mask(legacyKey)
            } else if usesPasskey {
                guard Peer.f4(xA, xB, na, z) == ca else { return fail(4) }
                if round < 19 { round += 1 }
            } else { shown = Peer.g2(xA, xB, na, nb) }
            return [[4] + rev(nb)]
        case 0x0d:
            let (mac, ltk) = Peer.f5(dh, na, nb, a1, a2)
            guard Peer.f6(mac, na, nb, r, rev(Array(preq[1...3])), a1, a2) == rev(d) else { return fail(0x0b) }
            var e = Peer.f6(mac, nb, na, r, rev(Array(pres[1...3])), a2, a1)
            if tamperCheck { e[15] ^= 0x80 }
            session = mask(rev(ltk)); stored = session
            return [[0x0d] + rev(e)]
        case 5: failure = d[0]; return []
        default: return []
        }
    }

    func keys() -> [[UInt8]] {
        var k: [[UInt8]] = []
        if !secure && pres[6] & 1 != 0 { k += [[6] + legacyKey, [7] + le16(0x1234) + le64(0x0102_0304_0506_0708)] }
        if pres[6] & 2 != 0 { k += [[8] + identity, [9, 0] + bd(identityAddress)] }
        if pres[6] & 4 != 0 { k.append([0x0a] + signing) }
        return k
    }
}

// MARK: - Descriptors and simulated servers

let bootKeyboard = hexBytes("05010906a101050719e029e715002501750195088102950175088101950575010508190129059102950175039101950675081500256505071900296581 00c0")
let bootMouse = hexBytes("05010902a1010901a100050919012903150025019503750181029501750581010501093009311581257f750895028106c0c0")
/// Keyboard numbered 3, with a battery strength feature numbered 4.
let numberedKeyboard = Array(bootKeyboard[..<6]) + [0x85, 3] + Array(bootKeyboard[6..<62])
    + hexBytes("8504 0506 0920 1500 26c800 7508 9501 b102 c0")
func keyReport(_ k: UInt8) -> [UInt8] { [0, 0, k, 0, 0, 0, 0, 0] }

struct Attribute { var type: Int; var value: [UInt8] }

final class GATTServer {
    var db: [Attribute] = []
    var mtu = 23
    var writes: [(Int, [UInt8])] = []
    var denied: UInt8?
    var silent = false
    var input = 0, output = 0, battery = 0, mode = 0, map = 0

    @discardableResult func add(_ t: Int, _ v: [UInt8]) -> Int { db.append(Attribute(type: t, value: v)); return db.count }
    func service(_ u: Int) { add(0x2800, le16(u)) }
    @discardableResult func char(_ u: Int, _ props: UInt8, _ v: [UInt8]) -> Int {
        add(0x2803, cat([props], le16(db.count + 2), le16(u)))
        return add(u, v)
    }
    func report(_ id: UInt8, _ kind: UInt8, _ props: UInt8) -> Int {
        let c = char(0x2a4d, props, [])
        if kind == 1 { add(0x2902, [0, 0]) }
        add(0x2908, [id, kind])
        return c
    }
    subscript(_ h: Int) -> [UInt8] {
        get { db[h - 1].value }
        set { db[h - 1].value = newValue }
    }

    static func keyboard() -> GATTServer {
        let s = GATTServer()
        s.service(0x1800); s.char(0x2a00, 2, Array("Keys".utf8))
        s.service(0x1812)
        s.char(0x2a4a, 2, [0x11, 1, 0, 2])
        s.map = s.char(0x2a4b, 2, numberedKeyboard)
        s.mode = s.char(0x2a4e, 6, [1])
        s.input = s.report(3, 1, 0x12)
        s.output = s.report(3, 2, 0x0e)
        _ = s.report(4, 3, 0x0a)
        s.service(0x180f)
        s.battery = s.char(0x2a19, 0x12, [87])
        s.add(0x2902, [0, 0])
        return s
    }

    static func bootMouse() -> GATTServer {
        let s = GATTServer()
        s.service(0x1812)
        s.mode = s.char(0x2a4e, 6, [1])
        s.input = s.char(0x2a33, 0x12, [])
        s.add(0x2902, [0, 0])
        return s
    }

    func end(_ h: Int) -> Int {
        var e = h
        while e < db.count && db[e].type != 0x2800 { e += 1 }
        return e
    }

    func handle(_ p: [UInt8]) -> [UInt8]? {
        let op = p[0], a = p.count >= 3 ? getLE(p, 1, 2) : 0
        func err(_ c: UInt8) -> [UInt8] { cat([1, op], le16(a), [c]) }
        if silent { return nil }
        func range() -> [Int] {
            let b = min(getLE(p, 3, 2), db.count)
            return a >= 1 && a <= b ? Array(a...b) : []
        }
        func list(_ head: UInt8, _ items: [[UInt8]]) -> [UInt8] {
            guard !items.isEmpty else { return err(0x0a) }
            var o: [UInt8] = [op + 1, head]
            for i in items where o.count + i.count <= mtu { o += i }
            return o
        }
        switch op {
        case 0x02: return [3] + le16(mtu)
        case 0x10:
            return list(6, range().filter { db[$0 - 1].type == 0x2800 }.map { words($0, end($0)) + self[$0] })
        case 0x06:
            let f = range().filter { db[$0 - 1].type == 0x2800 && self[$0] == Array(p[7...]) }
            return f.isEmpty ? err(0x0a) : [7] + f.flatMap { words($0, end($0)) }
        case 0x08:
            let t = getLE(p, 5, 2)
            let f = range().filter { db[$0 - 1].type == t }
            return list(UInt8(2 + (f.first.map { self[$0].count } ?? 0)), f.map { le16($0) + self[$0] })
        case 0x04: return list(1, range().map { words($0, db[$0 - 1].type) })
        case 0x0a, 0x0c:
            guard a >= 1 && a <= db.count else { return err(1) }
            if let denied, a == map { return err(denied) }
            let o = op == 0x0c ? getLE(p, 3, 2) : 0
            guard o <= self[a].count else { return err(7) }
            return [op + 1] + self[a][o..<min(self[a].count, o + mtu - 1)]
        case 0x12, 0x52:
            guard a >= 1 && a <= db.count else { return op == 0x12 ? err(1) : nil }
            self[a] = Array(p[3...]); writes.append((a, self[a]))
            return op == 0x12 ? [0x13] : nil
        default: return err(6)
        }
    }
}

func seq(_ parts: [UInt8]...) -> [UInt8] { let b = parts.flatMap { $0 }; return [0x36] + be16(b.count) + b }
func u8(_ v: UInt8) -> [UInt8] { [0x08, v] }
func u16(_ v: Int) -> [UInt8] { [0x09] + be16(v) }
func uuid(_ v: Int) -> [UInt8] { [0x19] + be16(v) }
func flag(_ v: Bool) -> [UInt8] { [0x28, v ? 1 : 0] }
func text(_ b: [UInt8]) -> [UInt8] { [0x26] + be16(b.count) + b }
func protocols(_ psm: Int) -> [UInt8] { seq(seq(uuid(0x100), u16(psm)), seq(uuid(0x11))) }
func hidRecord(_ d: [UInt8], subclass: UInt8 = 0x40, boot: Bool = true) -> [UInt8] {
    seq(seq(u16(1), seq(uuid(0x1124)), u16(4), protocols(0x11), u16(0xd), seq(protocols(0x13)),
            u16(0x202), u8(subclass), u16(0x204), flag(true), u16(0x205), flag(true),
            u16(0x206), seq(seq(u8(0x22), text(d))), u16(0x20d), flag(false), u16(0x20e), flag(boot)))
}
func sdpAnswer(_ q: [UInt8], _ record: [UInt8], chunk: Int = 60) -> [UInt8] {
    check(q[0] == 6 && getBE(q, 3, 2) == q.count - 5 && Array(q[5..<10]) == [0x35, 3, 0x19, 0x11, 0x24])
    let o = q[19] == 2 ? getBE(q, 20, 2) : 0
    let n = min(chunk, getBE(q, 10, 2), record.count - o)
    let more = o + n < record.count ? [2] + be16(o + n) : [0]
    let body = be16(n) + record[o..<(o + n)] + more
    return cat([7], Array(q[1...2]), be16(body.count), body)
}

// MARK: - Simulated controller and device

final class Sim: HCITransport {
    var inbox: [(HCIPacketType, [UInt8])] = []
    var log: [(op: Int, p: [UInt8])] = []
    var frames: [(cid: Int, d: [UInt8])] = []
    var partial: [UInt8] = []
    var features: UInt64 = 0x20 | 0x80 | 1 << 38 | 1 << 48 | 1 << 51 | 1 << 63
    var address = local
    let handle = 0x41
    var autoCredit = true
    var outstanding = 0
    var connectable = true
    var custom: ((Int, [UInt8]) -> [[UInt8]]?)?
    var raw = false

    // Device
    var le = false
    var peer = remote
    var randomPeer = false
    var smp = Responder()
    var gatt = GATTServer.keyboard()
    var encrypted = false
    var encryptions: [[UInt8]] = []

    // Classic device
    var ssp = true
    var io: UInt8 = 3, auth: UInt8 = 4
    var linkKey: [UInt8]?
    var keyType: UInt8?
    var keySize: UInt8 = 16
    var passkey = 123456
    var record = hidRecord(numberedKeyboard)
    var charge: UInt8 = 150
    var channels: [Int: (psm: Int, host: Int)] = [:]
    var nextCID = 0x80
    var control: [[UInt8]] = [], interrupt: [[UInt8]] = []
    var localAuth: UInt8 = 0
    var onOpen: ((Int) -> Void)?
    var pendingOpen: [Int: Int] = [:]
    var peerStarted = false

    var ops: [Int] { log.map { $0.op } }
    func last(_ op: Int) -> [UInt8]? { log.last { $0.op == op }?.p }
    func count(_ op: Int) -> Int { log.filter { $0.op == op }.count }
    func push(_ e: [UInt8]...) { for x in e { inbox.append((.event, x)) } }

    func send(_ type: HCIPacketType, _ packet: UnsafeRawBufferPointer) -> DriverStatus {
        let d = Array(packet)
        if type == .command {
            let op = getLE(d, 0, 2), p = Array(d[3...])
            check(Int(d[2]) == p.count)
            log.append((op, p))
            for e in custom?(op, p) ?? command(op, p) { inbox.append((.event, e)) }
        } else if type == .acl {
            let h = getLE(d, 0, 2)
            check(h & 0xfff == handle && getLE(d, 2, 2) == d.count - 4 && d.count - 4 <= (le ? 27 : 100))
            if (h >> 12) & 3 == 1 { check(!partial.isEmpty); partial += d[4...] }
            else { check(partial.isEmpty && (h >> 12) & 3 == (le ? 0 : 2)); partial = Array(d[4...]) }
            outstanding += 1
            check(outstanding <= 3, "credits exceeded")
            if autoCredit { credit(1) }
            if partial.count >= 4 && partial.count == getLE(partial, 0, 2) + 4 {
                let f = (cid: getLE(partial, 2, 2), d: Array(partial[4...]))
                partial = []
                frames.append(f)
                if !raw { frame(f.cid, f.d) }
            }
        }
        return .success
    }

    func credit(_ n: Int) { outstanding -= n; push(event(0x13, [1] + words(handle, n))) }

    func receive(into out: UnsafeMutableRawBufferPointer) -> (type: HCIPacketType, length: Int)? {
        guard !inbox.isEmpty else { return nil }
        let (t, d) = inbox.removeFirst()
        out.copyBytes(from: d)
        return (t, d.count)
    }

    /// Delivers a frame in small fragments.
    func deliver(_ cid: Int, _ d: [UInt8]) {
        let f = words(d.count, cid) + d
        var o = 0
        while o < f.count {
            let n = min(20, f.count - o)
            inbox.append((.acl, words(handle | (o == 0 ? 0x2000 : 0x1000), n) + f[o..<(o + n)]))
            o += n
        }
    }

    func linkUp(_ s: UInt8 = 0) -> [UInt8] {
        encrypted = false; channels = [:]; pendingOpen = [:]
        if le { return event(0x3e, cat([1, s], le16(handle), [0, randomPeer ? 1 : 0], bd(peer), words(24, 0, 400), [0])) }
        return event(0x03, cat([s], le16(handle), bd(peer), [1, 0]))
    }
    func advertise() { push(event(0x3e, cat([2, 1, 0, randomPeer ? 1 : 0], bd(peer), [4, 3, 3, 0x12, 0x18, 0xc0]))) }
    func drop(_ why: UInt8 = 0x13) { outstanding = 0; partial = []; push(event(0x05, cat([0], le16(handle), [why]))) }
    func enc(_ s: UInt8 = 0, _ on: UInt8 = 1) -> [UInt8] { encrypted = s == 0 && on != 0; return event(0x08, cat([s], le16(handle), [on])) }
    func authDone(_ s: UInt8 = 0) -> [UInt8] { event(0x06, [s] + le16(handle)) }

    func command(_ op: Int, _ p: [UInt8]) -> [[UInt8]] {
        switch op {
        case 0x1001: return [complete(op, hexBytes("00 0d 3412 0d 1d00 7856"))]
        case 0x1002: return [complete(op, [0] + [UInt8](repeating: 0xff, count: 64))]
        case 0x1003: return [complete(op, [0] + le64(features))]
        case 0x1004: return [complete(op, [0, p[0], 2] + le64(1 << 8))]
        case 0x1009: return [complete(op, [0] + bd(address))]
        case 0x1005: return [complete(op, cat([0], le16(100), [60], le16(3), le16(8)))]
        case 0x2002: return [complete(op, cat([0], le16(27), [3]))]
        case 0x2003: return [complete(op, [0] + le64(0x23))]
        case 0x0401:
            return [status(op), event(0x2f, cat([1], bd(peer), [1, 0], [0x40, 0x25, 0], le16(0x1234), [0xd0, 5, 9], Array("Keys".utf8), zeros(234))), event(1, [0])]
        case 0x0405:
            return connectable ? [status(op), linkUp()] : [status(op)]
        case 0x0408: return [complete(op, [0] + p), linkUp(2)]
        case 0x0409: return [status(op), linkUp()]
        case 0x040a: return [status(op), linkUp(0x0f)]
        case 0x200d:
            peer = UInt64(getLE(p, 6, 6)); randomPeer = p[5] == 1
            smp.a2 = [p[5]] + be(peer, 6)
            return connectable ? [status(op), linkUp()] : [status(op)]
        case 0x200e: return [complete(op), linkUp(2)]
        case 0x0406:
            outstanding = 0; partial = []
            return [status(op), event(0x05, cat([0], le16(handle), [0x16]))]
        case 0x2013: return [status(op), event(0x3e, cat([3, 0], Array(p[0..<4]), Array(p[6..<10])))]
        case 0x2019:
            encryptions.append(p)
            let k = Array(p[12..<28])
            if !smp.session.isEmpty {
                check(Array(p[2..<12]) == zeros(10))
                guard k == smp.session else { return [status(op), enc(5, 0)] }
                smp.session = []
                push(status(op), enc())
                for m in smp.keys() { deliver(6, m) }
                return []
            }
            return [status(op), k == smp.stored ? enc() : enc(6, 0)]
        case 0x041b: return [status(op), event(0x0b, cat([0], le16(handle), le64(ssp ? 1 << 51 | 1 << 63 : 0xff)))]
        case 0x041c: return [status(op), event(0x23, cat([0], le16(handle), [1, 2], le64(ssp ? 1 : 0)))]
        case 0x0411: return [status(op), event(0x17, bd(peer))]
        case 0x040b: return [complete(op, [0] + bd(peer)), authDone(Array(p[6...]) == linkKey ? 0 : 5)]
        case 0x040c:
            if !ssp { return [complete(op, [0] + bd(peer)), event(0x16, bd(peer))] }
            return [complete(op, [0] + bd(peer)), event(0x31, bd(peer))]
        case 0x040d: return [complete(op, [0] + bd(peer))] + newKey(0)
        case 0x040e, 0x042d, 0x042f, 0x0434: return [complete(op, [0] + bd(peer)), authDone(5)]
        case 0x042b:
            localAuth = p[8]
            var e = [complete(op, [0] + bd(peer)), event(0x32, bd(peer) + [io, 0, auth])]
            if io == 2 && p[6] < 2 { e.append(event(0x3b, bd(peer) + le32(passkey))); e += newKey(8) }
            else if io < 2 && p[6] == 2 { e.append(event(0x34, bd(peer))) }
            else { e.append(event(0x33, bd(peer) + le32(654321))) }
            return e
        case 0x042c: return [complete(op, [0] + bd(peer))] + newKey(io == 1 ? 8 : 7)
        case 0x042e: return [complete(op, [0] + bd(peer))] + (getLE(p, 6) == passkey ? newKey(5) : [authDone(5)])
        case 0x0413: return [status(op), enc(0, 2)]
        case 0x1408: return [complete(op, cat([0], le16(handle), [keySize]))]
        default: return [complete(op)]
        }
    }

    func newKey(_ t: UInt8) -> [[UInt8]] {
        let k = pattern(16, 3)
        linkKey = k
        var e: [[UInt8]] = []
        if ssp { e.append(event(0x36, [0] + bd(peer))) }
        e.append(event(0x18, bd(peer) + k + [keyType ?? t]))
        if !peerStarted { e.append(authDone()) }
        return e
    }

    func frame(_ cid: Int, _ d: [UInt8]) {
        switch cid {
        case 6: for m in smp.handle(d) { deliver(6, m) }
        case 4:
            if d[0] & 1 == 1 { return }
            if let r = gatt.handle(d) { deliver(4, r) }
        case 5: break
        case 1: signal(d)
        default:
            guard let c = channels[cid] else { return }
            switch c.psm {
            case 1: deliver(c.host, sdpAnswer(d, record))
            case 0x11:
                control.append(d)
                if d[0] == 0x43 { deliver(c.host, [0xa3, d[1], charge]) } else { deliver(c.host, [0]) }
            default: interrupt.append(d)
            }
        }
    }

    func hostCID(_ psm: Int) -> Int { channels.values.first { $0.psm == psm }!.host }
    func sendOn(_ psm: Int, _ d: [UInt8]) { deliver(hostCID(psm), d) }

    func open(_ psm: Int) {
        nextCID += 1
        pendingOpen[nextCID] = psm
        deliver(1, sig(2, UInt8(nextCID), words(psm, nextCID)))
    }

    func signal(_ d: [UInt8]) {
        let id = d[1], b = Array(d[4...])
        check(getLE(d, 2, 2) == b.count)
        let w0 = getLE(b, 0, 2)
        switch d[0] {
        case 0x0a: deliver(1, sig(0x0b, id, words(2, 0) + le32(0x80)))
        case 0x02:
            let host = getLE(b, 2, 2)
            nextCID += 1
            channels[nextCID] = (w0, host)
            deliver(1, sig(3, id, words(nextCID, host, 0, 0)))
            deliver(1, sig(4, 0x50, words(host, 0) + [1, 2] + le16(300)))
        case 0x03:
            let mine = getLE(b, 2, 2)
            guard getLE(b, 4, 2) == 0, let psm = pendingOpen.removeValue(forKey: mine) else { return }
            channels[mine] = (psm, w0)
            deliver(1, sig(4, 0x51, words(w0, 0)))
        case 0x04:
            let c = channels[w0]!
            deliver(1, sig(5, id, words(c.host, 0, 0)))
            onOpen?(c.psm)
        case 0x06:
            channels[w0] = nil
            deliver(1, sig(7, id, b))
        default: break
        }
    }
}

typealias Stack = BluetoothStack<Sim, MockClock, BluetoothMemoryKeys, MockRandom>

final class Rig {
    let sim = Sim()
    let clock = MockClock()
    var stack: Stack
    var events: [BluetoothEvent] = []
    var handle: UInt16 { UInt16(sim.handle) }

    init(le: Bool, _ policy: BluetoothSecurityPolicy = BluetoothSecurityPolicy(), keys: BluetoothMemoryKeys? = nil, _ setup: (Sim) -> Void = { _ in }) {
        sim.le = le
        setup(sim)
        var a = arena(Stack.memory(connections: 2) + 20000)
        let host = BluetoothHost(transport: sim, clock: clock, arena: &a)!
        stack = Stack(host: host, keys: keys ?? BluetoothMemoryKeys(storage: storage(8)), random: MockRandom(), policy: policy, arena: &a, connections: 2)!
        check(stack.start() == .success)
    }

    var peer: BluetoothPeer {
        var p = BluetoothPeer(address: sim.peer, random: sim.randomPeer, lowEnergy: sim.le, connectable: true, rssi: -50)
        if !sim.le { p.classOfDevice = 0x2540 }
        return p
    }

    func run(_ n: Int = 20) {
        for _ in 0..<n {
            stack.poll()
            while let e = stack.nextEvent() { events.append(e) }
        }
    }
    func wait(_ ms: UInt64) { clock.t += ms * 1000; run() }
    func connect() { check(stack.connect(peer) == .success); run() }
    var prompt: BluetoothPrompt? { stack.prompt?.prompt }
    var ready: Bool { stack.connection(handle)?.phase == .ready }
    var failure: BluetoothFailure? {
        for e in events.reversed() { if case .disconnected(_, _, let f, _) = e { return f } }
        return nil
    }
    var code: UInt8? {
        for e in events.reversed() { if case .disconnected(_, _, _, let c) = e { return c } }
        return nil
    }
    func signals() -> [InputSignal] {
        var s: [InputSignal] = []
        while let x = stack.next() { if x != .sync { s.append(x) } }
        return s
    }
    func notify(_ h: Int, _ v: [UInt8]) { sim.deliver(4, [0x1b] + le16(h) + v); run(3) }
    func accept() { check(stack.confirm(handle, true) == .success); run() }
}

// MARK: - Direct harness for L2CAP and SMP

/// Carries queued frames out through a real host.
final class Wire {
    let sim = Sim()
    var host: BluetoothHost<Sim, MockClock>
    var q = L2CAPTransmitQueue(storage: bytes(16384))
    var link: L2CAPLink
    let le: Bool

    init(le: Bool, listeners: [L2CAPListener] = [], credit: Int = 0) {
        self.le = le
        sim.le = le; sim.raw = true
        var a = arena()
        host = BluetoothHost(transport: sim, clock: MockClock(), arena: &a)!
        check(host.initialize() == .success)
        sim.push(sim.linkUp())
        _ = host.poll(into: bytes(100))
        var l = FixedList(storage(max(listeners.count, 1)) as UnsafeMutableBufferPointer<L2CAPListener>)
        for x in listeners { l.append(x) }
        link = L2CAPLink(arena: &a, channels: 4, mtu: 1000, listeners: l, creditChannels: credit)!
        link.attach(0x41, lowEnergy: le)
    }

    func sent() -> [(cid: Int, d: [UInt8])] {
        while !q.isEmpty { q.flush(&host); _ = host.poll(into: bytes(100)) }
        defer { sim.frames = [] }
        return sim.frames
    }
    func one(line: UInt = #line) -> [UInt8] {
        let s = sent()
        check(s.count == 1, "\(s.count) frames", line: line)
        return s[0].d
    }
    @discardableResult func rx(_ cid: Int, _ d: [UInt8]) -> (Int, [UInt8])? {
        link.receive(UInt16(cid), keep(d), &q).map { (Int($0.channel), Array($0.payload)) }
    }
    func cmd(_ code: UInt8, _ id: UInt8, _ d: [UInt8]) { rx(le ? 5 : 1, sig(code, id, d)) }
    func open(_ psm: UInt16 = 0x11, remote r: Int = 0x90) -> Int {
        let c = Int(link.connect(psm: psm, &q)!)
        let req = one()
        check(req[0] == 2 && Array(req[4...]) == words(Int(psm), c))
        cmd(3, req[1], words(r, c, 0, 0))
        let cfg = one()
        check(cfg[0] == 4 && Array(cfg[4...]) == words(r, 0) + [1, 2] + le16(1000))
        cmd(4, 9, words(c, 0) + [1, 2] + le16(500))
        check(one() == sig(5, 9, words(r, 0, 0)))
        check(link.nextEvent() == nil)
        cmd(5, cfg[1], words(c, 0, 0))
        check(link.nextEvent() == .opened(channel: UInt16(c), psm: psm))
        return c
    }
}

final class Pairing {
    let w = Wire(le: true)
    var m = BluetoothSecurityManager(workspace: bytes(BluetoothSecurityManager.workspaceBytes))!
    var rng = MockRandom(7)
    let peer = Responder()
    var last: [UInt8] = []

    init(_ p: BluetoothSecurityPolicy = BluetoothSecurityPolicy(), require: Bool = false, _ setup: (Responder) -> Void = { _ in }) {
        setup(peer)
        peer.a2 = [1] + be(privateAddress, 6)
        m.start(handle: 0x41, local: local, peer: privateAddress, peerRandom: true, policy: p, requireAuthentication: require, now: 1000, &w.q)
        pump()
    }
    func pump() {
        while true {
            let s = w.sent()
            if s.isEmpty { return }
            for f in s {
                check(f.cid == 6)
                last = f.d
                for r in peer.handle(f.d) { feed(r) }
            }
        }
    }
    func feed(_ p: [UInt8]) { m.receive(keep(p), now: 1000, &rng, &w.q) }
    func answer(_ ok: Bool) { check(m.answer(accept: ok, &rng, &w.q) == .success); pump() }
    func finish() {
        check(m.state == .encrypting && raw(m.sessionKey) == peer.session)
        m.encrypted(now: 1000, &rng, &w.q)
        for k in peer.keys() { feed(k) }
        pump()
        check(m.state == .done)
    }
    func failed(_ why: UInt8, line: UInt = #line) { check(m.state == .failed && m.reason == why, "state \(m.state) reason \(m.reason)", line: line) }
}

// MARK: - Simulated Qualcomm controller on a UART

final class UART: SerialPortDriver {
    var rx: [UInt8] = []
    var at = 0
    var tx: [UInt8] = []
    var baud: UInt32 = 0
    var onWrite: ((UInt8) -> Void)?
    var onConfigure: ((UInt32) -> Void)?
    func configure(baud b: UInt32) -> DriverStatus { baud = b; onConfigure?(b); return .success }
    func write(_ b: UInt8) -> Bool { tx.append(b); onWrite?(b); return true }
    func read() -> UInt8? {
        guard at < rx.count else { rx = []; at = 0; return nil }
        at += 1
        return rx[at - 1]
    }
    func emit(_ t: HCIPacketType, _ d: [UInt8]) { rx += [t.rawValue] + d }
}

func tlv(_ t: Int, _ b: [UInt8]) -> [UInt8] { le32(t | b.count << 8) + b }
func tag(_ t: Int, _ b: [UInt8]) -> [UInt8] { words(t, b.count) + zeros(8) + b }
func patchImage(rom: Int = 0x200) -> [UInt8] {
    var b = pattern(700)
    b[10] = 3
    putLE(&b, 12, 0x19, 2); putLE(&b, 14, rom, 2)
    return tlv(1, b)
}
func nvmImage(_ mark: UInt8) -> [UInt8] {
    tlv(2, cat(tag(2, bd(0x5aad)), tag(17, hexBytes("151122002e00")), tag(27, [0]), tag(99, [mark] + zeros(300))))
}

final class QCAChip {
    let uart = UART()
    let sim = Sim()
    var speed: UInt32 = 115_200
    var board = 0x10f
    var buf: [UInt8] = []
    var image: [UInt8] = []
    var images: [[UInt8]] = []
    var confirms = true, pendingConfirm = false
    var mute = 0
    var ibs = false, awake = false, deaf = false
    var acks = 0, wakes = 0, sleeps = 0
    var beforeAck: [UInt8] = []

    init() {
        sim.address = 0x5aad
        uart.onWrite = { [unowned self] in take($0) }
        uart.onConfigure = { [unowned self] b in
            if pendingConfirm && b == speed {
                pendingConfirm = false
                if confirms { uart.emit(.event, complete(0xfc48)) } else { uart.rx += [0x04, 0x77] }
            }
        }
    }

    func take(_ b: UInt8) {
        guard uart.baud == speed else { return }
        if buf.isEmpty && b >= 0xfc {
            check(ibs, "sleep signal during download")
            if b == 0xfd { wakes += 1; if !deaf { uart.rx += beforeAck + [0xfc]; beforeAck = []; awake = true } }
            if b == 0xfc { acks += 1 }
            if b == 0xfe { sleeps += 1; awake = false }
            return
        }
        check(!ibs || awake, "traffic while asleep")
        buf.append(b)
        guard buf.count >= 4, buf.count == 4 + Int(buf[3]) else { return }
        let op = getLE(buf, 1, 2), p = Array(buf[4...])
        buf = []
        for e in command(op, p) { uart.emit(.event, e) }
    }

    func command(_ op: Int, _ p: [UInt8]) -> [[UInt8]] {
        sim.log.append((op, p))
        switch op {
        case 0xfc00:
            switch p[0] {
            case 0x19:
                if mute > 0 { mute -= 1; return [] }
                return [complete(op, cat([0, 0x19, 12], le32(0x19), le16(0x100), le16(0x200), le32(0x4017_0200)))]
            case 0x23:
                check(images.count == 1)
                return [complete(op, [0, 0x23, 2] + be16(board))]
            case 0x20: return [complete(op, [0, 0x20, 5] + Array("BTFW1".utf8))]
            default:
                image += p[2...]
                let total = 4 + getLE(image, 1, 3)
                let done = image.count == total, fast = image[0] == 1
                if done { images.append(image); image = [] }
                return fast && !done ? [] : [complete(op, [0, 0x1e])]
            }
        case 0xfc48:
            check(p == [17]); speed = 3_200_000; pendingConfirm = true
            return []
        case 0xfc14: sim.address = UInt64(getBE(p, 0, 6)); return [complete(op)]
        case 0xfc17: check(images.count == 2); return [complete(op)]
        default: return sim.command(op, p)
        }
    }
}

typealias QCA = QCABluetoothController<UART, MockClock, MockResources, MockFirmware>

func policy(_ c: BluetoothIOCapability = .displayYesNo, _ f: (inout BluetoothSecurityPolicy) -> Void = { _ in }) -> BluetoothSecurityPolicy {
    var p = BluetoothSecurityPolicy()
    p.capability = c
    f(&p)
    return p
}

@main struct BluetoothTests {
    static func main() {
        vectors()
        keyStore()
        transport()
        l2cap()
        creditChannels()
        securityManager()
        sdp()
        gatt()
        leStack()
        classicStack()
        qualcomm()
        print("bluetooth tests: \(checksRun) checks passed")
    }

    // Core specification, Vol 3 Part H, Appendix D.
    static func vectors() {
        typealias F = BluetoothSMPCrypto
        let u = h("20b003d2f297be2c5e2c83a7e9f9a5b9eff49111acf4fddbcc0301480e359de6")
        let v = h("55188b3d32f6bb9a900afcfbeed4e72a59cb9ac2f19d7cfb6b4fdd49f47fc5fd")
        let x = h("d5cb8454d177733effffb2ec712baeab"), y = h("a6e8e7cc25a75f6e216583f7ff3dc4cf")
        let w = h("ec0234a357c8ad05341010a60a397d9b99796b13b4f866f1868d34f373bfa698")
        let a1 = h("0056123737bfce"), a2 = h("00a713702dcfc1")
        check(out16 { F.f4(u: u, v: v, x: x, z: 0, into: $0) } == hexBytes("f2c916f107a9bd1cf1eda1bea974872d"))
        let mac = bytes(16), ltk = bytes(16)
        check(F.f5(w: w, n1: x, n2: y, a1: a1, a2: a2, macKey: mac, ltk: ltk))
        check(Array(mac) == hexBytes("2965f176a1084a02fd3f6a20ce636e20") && Array(ltk) == hexBytes("6986791169d7cd23980522b594750a38"))
        let r = h("12a3343bb453bb5408da42d20c2d0fc8")
        check(out16 { F.f6(w: Bytes.frozen(mac), n1: x, n2: y, r: r, ioCap: h("010102"), a1: a1, a2: a2, into: $0) }
              == hexBytes("e3c473989cd0e8c5d26c0b09da958f61"))
        check(F.g2(u: u, v: v, x: x, y: y) == 0x2f9ed5ba)
        let irk = hexBytes("ec0234a357c8ad05341010a60a397d9b")
        check(F.ah(k: keep(irk), r: 0x708194) == 0x0dfbaa)
        check(F.resolves(privateAddress, key(rev(irk))) && !F.resolves(privateAddress ^ 1, key(rev(irk))))
        check(!F.resolves(privateAddress | 0x8000_0000_0000, key(rev(irk))))
        let zero = keep(zeros(16))
        check(out16 { F.c1(k: zero, r: h("5783d52156ad6f0e6388274ec6702ee0"), preq: h("07071000000101"), pres: h("05000800000302"),
                           iat: 1, ia: h("a1a2a3a4a5a6"), rat: 0, ra: h("b1b2b3b4b5b6"), into: $0) } == hexBytes("1e1e3fef878988ead2a74dc5bef13b86"))
        check(out16 { F.s1(k: zero, r1: h("000f0e0d0c0b0a091122334455667788"), r2: h("010203040506070899aabbccddeeff00"), into: $0) }
              == hexBytes("9a1fe1f0e8b0f49b5b4216ae796da062"))
        let dh = bytes(32)
        check(CurveP256.sharedSecret(privateKey: h("3f49f6d4a3c55f3874c9b3e3d2103f504aff607beb40b7995899b8a6cd3c1abd"),
                                     peer: h("1ea1f0f01faf1d9609592284f19e4c0047b58afd8615a69f559077b22faaa1904c55f33e429dad377356703a9ab85160472d1130e28e36765f89aff915b1214a"), into: dh))
        check(Array(dh) == Array(w))
        // The peer's independent versions agree.
        check(Peer.f5(Array(w), Array(x), Array(y), Array(a1), Array(a2)).ltk == Array(ltk))
        check(Peer.c1(zeros(16), hexBytes("5783d52156ad6f0e6388274ec6702ee0"), hexBytes("01010000100707"), hexBytes("02030000080005"),
                      hexBytes("01a1a2a3a4a5a6"), hexBytes("00b1b2b3b4b5b6")) == hexBytes("1e1e3fef878988ead2a74dc5bef13b86"))
        check(!F.f4(u: x, v: v, x: x, z: 0, into: mac) && F.g2(u: u, v: v, x: u, y: y) == nil && F.ah(k: u, r: 0) == nil)
    }

    static func keyStore() {
        var b = BluetoothBond(address: remote, random: true, lowEnergy: true)
        b.key = key(pattern(16)); b.identityKey = key(rev(hexBytes("ec0234a357c8ad05341010a60a397d9b"))); b.signingKey = key(pattern(16, 2))
        b.keyType = 8; b.keyBytes = 12; b.authenticated = true; b.secureConnections = true
        b.diversifier = 0xbeef; b.randomizer = 0x1122_3344_5566_7788; b.classOfDevice = 0x2540; b.appearance = 0x3c1
        let e = bytes(BluetoothBond.encodedBytes)
        check(b.encode(into: e) && BluetoothBond(encoded: Bytes.frozen(e)) == b)
        check(BluetoothBond(encoded: Bytes.frozen(e, 79)) == nil && !b.encode(into: bytes(10)))
        e[0] = 9; check(BluetoothBond(encoded: Bytes.frozen(e)) == nil)
        var s = BluetoothMemoryKeys(storage: storage(2))
        check(s.save(b) == .success && s.save(b) == .success && s.count == 1)
        check(s.find(privateAddress, random: true, lowEnergy: true) == b && s.find(privateAddress, random: false, lowEnergy: true) == nil)
        check(s.find(remote, random: true) == nil)
        check(s.save(BluetoothBond(address: 5)) == .success && s.save(BluetoothBond(address: 6)) == .exhausted)
        check(s.remove(remote, random: true, lowEnergy: true) == .success && s.count == 1 && s.bond(at: 0)?.address == 5)
        check(s.remove(remote, random: true, lowEnergy: true) == .invalidArgument)
    }

    static func transport() {
        let u = UART()
        var t = H4Transport(port: u, buffer: bytes(300))!
        let o = bytes(400)
        // The body of an oversized packet looks like valid events.
        let decoy = (0..<100).flatMap { _ -> [UInt8] in [4, 0x10, 1, 0x55] }
        u.emit(.acl, words(1, decoy.count) + decoy)
        u.emit(.event, [0x10, 1, 7])
        var got = t.receive(into: o)
        check(got?.type == .event && got?.length == 3 && o[2] == 7 && t.discarded == 1)
        // Skipping survives a pause in the stream.
        u.rx += [2, 1, 0] + le16(600) + zeros(100)
        check(t.receive(into: o) == nil)
        u.rx += [UInt8](repeating: 4, count: 500) + [4, 0x10, 1, 8]
        got = t.receive(into: o)
        check(got?.length == 3 && o[2] == 8 && t.discarded == 2)
        // An implausible length is noise.
        u.rx += [2, 1, 0, 0xff, 0xff, 4, 0x10, 1, 9]
        check(t.receive(into: o)?.length == 3 && o[2] == 9)
        u.rx += [2, 1]
        check(t.receive(into: o) == nil)
        t.resynchronize()
        u.rx += [4, 0x10, 1, 10]
        check(t.receive(into: o)?.length == 3 && o[2] == 10)
    }

    static func l2cap() {
        let w = Wire(le: false, listeners: [L2CAPListener(psm: 0x13), L2CAPListener(psm: 0x17, deferred: true)])
        check(w.link.connect(psm: 0x12, &w.q) == nil)
        let c = w.open()
        check(w.link.channel(UInt16(c))?.remoteMTU == 500 && w.link.channel(psm: 0x11)?.remote == 0x90)
        check(w.link.send(UInt16(c), keep(pattern(400)), &w.q) == .success)
        let f = w.sent()
        check(f.count == 1 && f[0].cid == 0x90 && f[0].d == pattern(400))
        check(w.link.send(UInt16(c), keep(pattern(501)), &w.q) == .invalidArgument)
        check(w.rx(c, [1, 2, 3])?.1 == [1, 2, 3] && w.rx(c, zeros(1001)) == nil && w.rx(0x300, [1]) == nil)

        // Frames larger than the controller's credits leave in stages.
        w.sim.autoCredit = false
        check(w.q.push(0x41, 0x90, keep(pattern(450))))
        w.q.flush(&w.host)
        check(w.sim.outstanding == 3 && !w.q.isEmpty && w.sim.frames.isEmpty)
        w.sim.credit(3); _ = w.host.poll(into: bytes(10))
        w.q.flush(&w.host)
        check(w.q.isEmpty && w.one() == pattern(450))
        w.sim.credit(w.sim.outstanding); w.sim.autoCredit = true
        check(w.q.push(0x41, 0x90, keep([1])) && w.q.push(0x42, 0x90, keep([2])))
        w.q.purge(0x41); w.q.purge(0x42)
        check(w.q.isEmpty)

        // Fixed channels, echo, information, and unknown commands.
        check(w.rx(3, [1]) == nil)
        w.link.fixedChannels = 1 << 3
        check(w.rx(3, [1])?.0 == 3)
        w.cmd(8, 4, [9, 8])
        check(w.one() == sig(9, 4, [9, 8]))
        w.cmd(0x0a, 5, le16(2)); check(w.one() == sig(0x0b, 5, words(2, 0) + le32(0x80)))
        w.cmd(0x0a, 5, le16(3)); check(w.one() == sig(0x0b, 5, words(3, 0) + le64(0x0a)))
        w.cmd(0x0a, 5, le16(9)); check(w.one() == sig(0x0b, 5, words(9, 1)))
        w.cmd(0x7e, 6, []); check(w.one() == sig(1, 6, le16(0)))
        w.rx(1, [2, 7, 9, 0, 1]); check(w.one() == sig(1, 7, le16(0)))
        w.rx(1, sig(8, 0, [1]) + [1, 2]); check(w.sent().isEmpty)
        w.rx(1, sig(8, 1, [1]) + sig(8, 2, [2])); check(w.sent().count == 2)
        w.link.requestFeatures(&w.q)
        w.cmd(0x0b, w.one()[1], words(2, 0) + le32(0x2b8))
        check(w.link.remoteFeatures == 0x2b8)

        // Incoming channels.
        w.cmd(2, 10, words(0x19, 0x60)); check(w.one() == sig(3, 10, words(0, 0x60, 2, 0)))
        w.cmd(2, 10, words(0x13, 0x20)); check(w.one() == sig(3, 10, words(0, 0x20, 6, 0)))
        w.cmd(2, 10, words(0x13, 0x90)); check(w.one() == sig(3, 10, words(0, 0x90, 7, 0)))
        w.cmd(2, 11, words(0x13, 0x60))
        let s = w.sent()
        check(s.count == 2 && s[0].d[0] == 3 && s[1].d[0] == 4)
        let i = getLE(s[0].d, 4, 2)
        // Configuration negotiation.
        w.cmd(4, 12, words(i, 0) + [1, 2] + le16(20)); check(w.one() == sig(5, 12, words(0x60, 0, 1) + [1, 2] + le16(48)))
        w.cmd(4, 12, words(i, 0) + [4, 9, 3] + zeros(8)); check(w.one() == sig(5, 12, words(0x60, 0, 1) + [4, 9] + zeros(9)))
        w.cmd(4, 12, words(i, 0) + [0x30, 1, 5]); check(w.one() == sig(5, 12, words(0x60, 0, 3) + [0x30, 1, 5]))
        w.cmd(4, 12, words(i, 0) + [1, 9, 5]); check(w.one() == sig(1, 12, le16(0)))
        w.cmd(4, 12, words(0x200, 0)); check(w.one() == sig(1, 12, words(2, 0x200, 0)))
        w.cmd(5, s[1].d[1], words(i, 0, 1) + [1, 2] + le16(600))
        let again = w.one()
        check(Array(again[8...]) == [1, 2] + le16(600))
        w.cmd(5, again[1], words(i, 0, 0))
        w.cmd(4, 13, words(i, 1) + [0xb0, 1, 5]); check(w.one() == sig(5, 13, words(0x60, 1, 0)))
        check(w.link.nextEvent() == nil)
        w.cmd(4, 14, words(i, 0)); check(w.one() == sig(5, 14, words(0x60, 0, 0)))
        check(w.link.nextEvent() == .opened(channel: UInt16(i), psm: 0x13))

        w.cmd(2, 15, words(0x17, 0x61))
        let pend = w.one(), d = getLE(pend, 4, 2)
        check(pend == sig(3, 15, words(d, 0x61, 1, 1)) && w.link.nextEvent() == .requested(channel: UInt16(d), psm: 0x17))
        w.link.answer(UInt16(d), result: 3, &w.q)
        check(w.one() == sig(3, 15, words(0, 0x61, 3, 0)) && w.link.channel(UInt16(d)) == nil)

        // Disconnection both ways.
        w.cmd(6, 16, words(i, 0x61)); check(w.one() == sig(1, 16, words(2, i, 0x61)))
        w.cmd(6, 16, words(i, 0x60)); check(w.one() == sig(7, 16, words(i, 0x60)))
        check(w.link.nextEvent() == .closed(channel: UInt16(i), psm: 0x13, reason: 0))
        w.link.disconnect(UInt16(c), &w.q)
        let bye = w.one()
        check(bye[0] == 6 && Array(bye[4...]) == words(0x90, c))
        w.cmd(7, bye[1], words(0x90, c))
        check(w.link.nextEvent() == .closed(channel: UInt16(c), psm: 0x11, reason: 0))

        // Refusal, rejection, and timeout.
        var n = w.link.connect(psm: 1, &w.q)!
        w.cmd(3, w.one()[1], words(0, Int(n), 2, 0))
        check(w.link.nextEvent() == .closed(channel: n, psm: 1, reason: 2))
        n = w.link.connect(psm: 1, &w.q)!
        w.cmd(1, w.one()[1], le16(0))
        check(w.link.nextEvent() == .closed(channel: n, psm: 1, reason: 0xffff))
        n = w.link.connect(psm: 1, &w.q)!
        _ = w.one()
        w.link.expire(now: 14_000, &w.q); check(w.link.nextEvent() == nil)
        w.link.expire(now: 16_000, &w.q)
        check(w.link.nextEvent() == .closed(channel: n, psm: 1, reason: 0xffff))
    }

    static func creditChannels() {
        let w = Wire(le: true, listeners: [L2CAPListener(psm: 0x81, lowEnergy: true)], credit: 2)
        w.cmd(0x12, 1, words(6, 12, 0, 300))
        check(w.one() == sig(0x13, 1, le16(0)) && w.link.nextEvent() == .parameters(BluetoothLEParameters(minimum: 6, maximum: 12, latency: 0, timeout: 300)))
        w.cmd(0x12, 2, words(6, 3200, 10, 10)); check(w.one() == sig(0x13, 2, le16(1)) && w.link.nextEvent() == nil)
        w.cmd(2, 3, words(1, 0x40)); check(w.one() == sig(1, 3, le16(0)))
        w.rx(5, sig(0x12, 1, words(6, 12, 0, 300)) + sig(0x12, 2, words(6, 12, 0, 300))); check(w.one() == sig(1, 1, le16(0)))

        let c = w.link.connect(psm: 0x80, &w.q)!
        let req = w.one()
        check(req[0] == 0x14 && Array(req[4...]) == words(0x80, Int(c), 1000, 247, 8))
        w.cmd(0x15, req[1], words(0x50, 800, 100, 2, 0))
        check(w.link.nextEvent() == .opened(channel: c, psm: 0x80))
        let msg = pattern(350)
        check(w.link.send(c, keep(msg), &w.q) == .success && w.link.send(c, keep(msg), &w.q) == .busy)
        var s = w.sent()
        check(s.count == 2 && s.allSatisfy { $0.cid == 0x50 && $0.d.count == 100 })
        w.cmd(0x16, 4, words(0x50, 5))
        s += w.sent()
        check(s.count == 4 && s.flatMap { $0.d } == le16(350) + msg && w.link.channel(c)?.remoteCredits == 3)

        let inbound = le16(600) + pattern(600, 1)
        var got: (Int, [UInt8])?
        for o in stride(from: 0, to: inbound.count, by: 100) {
            check(got == nil)
            got = w.rx(Int(c), Array(inbound[o..<min(o + 100, inbound.count)]))
        }
        check(got?.1 == pattern(600, 1))
        let grant = w.one()
        check(grant[0] == 0x16 && Array(grant[4...]) == words(Int(c), 4))
        w.rx(Int(c), le16(2000))
        check(w.one()[0] == 6)

        w.cmd(0x14, 5, words(0x82, 0x51, 100, 50, 4)); check(getLE(w.one(), 12, 2) == 2)
        w.cmd(0x14, 5, words(0x81, 0x51, 10, 50, 4)); check(getLE(w.one(), 12, 2) == 0xb)
        w.cmd(0x14, 6, words(0x81, 0x51, 100, 50, 0))
        let acc = w.one(), d = getLE(acc, 4, 2)
        check(acc == sig(0x15, 6, words(d, 1000, 247, 8, 0)) && w.link.nextEvent() == .opened(channel: UInt16(d), psm: 0x81))
        w.cmd(0x16, 7, words(0x51, 0xffff)); w.cmd(0x16, 8, words(0x51, 1))
        check(w.one()[0] == 6)
    }

    static func securityManager() {
        // Just Works with consent and key distribution both ways.
        let own = key(pattern(16, 4))
        var p = Pairing(policy { $0.localIdentityKey = own })
        check(p.peer.preq == [1, 1, 0, 0x0d, 16, 2, 6])
        check(p.m.prompt == .consent && p.m.method == .justWorks)
        p.answer(true)
        p.finish()
        let b = p.m.bond
        check(p.m.bonded && b.secureConnections && !b.authenticated && b.lowEnergy && b.keyBytes == 16)
        check(raw(b.key) == p.peer.stored && raw(b.identityKey) == p.peer.identity && raw(b.signingKey) == p.peer.signing)
        check(b.address == remote && !b.random && b.matches(privateAddress, random: true, lowEnergy: true))
        check(p.peer.received.suffix(2) == [[8] + pattern(16, 4), [9, 0] + bd(local)])

        p = Pairing(); p.answer(false); p.failed(8)
        check(p.peer.failure == 8)

        // Numeric comparison.
        p = Pairing { $0.io = 1 }
        check(p.m.method == .numericComparison && p.m.prompt == .compare(p.peer.shown))
        p.answer(true); p.finish()
        check(p.m.bond.authenticated)
        p = Pairing { $0.io = 4 }; p.answer(false); p.failed(0x0c)

        // Passkey shown here and typed on the peer.
        p = Pairing { $0.io = 2; $0.method = .displayPasskey; $0.hold = true }
        guard case .display(let shown)? = p.m.prompt else { fatalError("no passkey") }
        check(shown < 1_000_000 && p.peer.held.count == 1)
        p.peer.passkey = shown; p.peer.hold = false
        for r in p.peer.handle(p.peer.held[0]) { p.feed(r) }
        p.pump(); p.finish()
        check(p.m.bond.authenticated)

        p = Pairing(policy(.keyboardOnly)) { $0.io = 0; $0.method = .enterPasskey; $0.passkey = 678_974; $0.size = 12 }
        check(p.m.prompt == .enterPasskey)
        check(p.m.enter(passkey: 1_000_000, &p.rng, &p.w.q) == .invalidArgument)
        check(p.m.enter(passkey: p.peer.passkey, &p.rng, &p.w.q) == .success)
        p.pump()
        check(p.peer.received.filter { $0[0] == 3 }.count == 20)
        p.finish()
        check(p.m.bond.authenticated && p.m.bond.keyBytes == 12 && Array(raw(p.m.bond.key)[12...]) == zeros(4))

        p = Pairing(policy(.keyboardOnly)) { $0.io = 0; $0.method = .enterPasskey; $0.passkey = 111111 }
        check(p.m.enter(passkey: 111110, &p.rng, &p.w.q) == .success)
        p.pump(); p.failed(4)

        // Failures.
        let quiet = policy { $0.confirmJustWorks = false }
        p = Pairing(quiet) { $0.tamperConfirm = true }; p.failed(4)
        p = Pairing(quiet) { $0.tamperCheck = true }; p.failed(0x0b)
        p = Pairing(quiet) { $0.reflect = true }; p.failed(0x0b)
        p = Pairing(quiet) { $0.publicKey = debugPublic }; p.failed(0x0b)
        p = Pairing(quiet) { $0.publicKey = zeros(64) }; p.failed(0x0b)
        p = Pairing(quiet) { $0.refuse = 5 }; p.failed(5); check(p.last[0] == 1)
        p = Pairing(quiet) { $0.size = 6 }; p.failed(0x0a)
        p = Pairing(quiet) { $0.io = 9 }; p.failed(0x0a)
        p = Pairing(policy { $0.minimumKeyBytes = 16 }) { $0.size = 7 }; p.failed(6)
        p = Pairing(quiet) { $0.auth = 5 }; p.failed(3)
        p = Pairing(quiet, require: true); p.failed(3)
        p = Pairing(); p.feed([0x55]); p.failed(7)
        p = Pairing(); p.feed([3, 1]); p.failed(0x0a)
        p = Pairing(); p.feed([4] + zeros(16)); p.failed(8)
        p = Pairing(); p.m.expire(now: 30_000, &p.w.q); check(p.m.active)
        p.m.expire(now: 31_000, &p.w.q); p.failed(0xff); check(p.w.sent().isEmpty)
        p = Pairing(quiet)
        p.m.encrypted(now: 1000, &p.rng, &p.w.q)
        p.feed([0x0a] + zeros(16)); p.failed(8)

        // Without bonding no keys move.
        p = Pairing(policy(.none) { $0.bond = false })
        check(p.peer.preq == [1, 3, 0, 0x08, 16, 0, 0])
        p.finish(); check(!p.m.bonded)

        // Legacy pairing when allowed.
        let legacy = policy { $0.allowLegacyLE = true; $0.confirmJustWorks = false }
        p = Pairing(legacy) { $0.auth = 1; $0.give = 3; $0.size = 10 }
        p.finish()
        check(!p.m.bond.secureConnections && raw(p.m.bond.key) == p.peer.stored && p.m.bond.diversifier == 0x1234 && p.m.bond.randomizer == 0x0102_0304_0506_0708)
        check(p.peer.received.suffix(2).map { $0[0] } == [6, 7])
        p = Pairing(policy(.keyboardOnly) { $0.allowLegacyLE = true }) { $0.auth = 5; $0.io = 0; $0.method = .enterPasskey; $0.passkey = 4242; $0.give = 1 }
        check(p.m.enter(passkey: 4242, &p.rng, &p.w.q) == .success)
        p.pump(); p.finish()

        typealias M = BluetoothSecurityManager
        check(M.method(initiator: .keyboardDisplay, responder: .displayOnly, secure: true) == .enterPasskey)
        check(M.method(initiator: .displayOnly, responder: .keyboardDisplay, secure: true) == .displayPasskey)
        check(M.method(initiator: .displayYesNo, responder: .displayOnly, secure: true) == .justWorks)
        check(M.method(initiator: .keyboardDisplay, responder: .keyboardDisplay, secure: true) == .numericComparison)
        check(M.method(initiator: .keyboardDisplay, responder: .keyboardDisplay, secure: false) == .displayPasskey)
        check(M.method(initiator: .keyboardDisplay, responder: .displayYesNo, secure: false) == .enterPasskey)
        check(M.method(initiator: .displayYesNo, responder: .keyboardDisplay, secure: false) == .displayPasskey)
        check(M.method(initiator: .none, responder: .keyboardOnly, secure: true) == .justWorks)
    }

    static func sdp() {
        var c = BluetoothSDPClient(buffer: bytes(1000))
        let o = bytes(64)
        var n = c.search(0x1124, mtu: 672, into: o)!
        check(Array(o[0..<n]) == hexBytes("06 0001 000f 3503191124 0287 35050a0000ffff 00"))
        let rec = hidRecord(numberedKeyboard)
        var rounds = 0
        while n > 0 { rounds += 1; n = c.receive(keep(sdpAnswer(Array(o[0..<n]), rec)), into: o) }
        check(rounds > 2 && c.state == .done && Array(c.result) == rec)
        let r = BluetoothHIDRecord(c.result)!
        check(Array(r.descriptor) == numberedKeyboard && r.control == 0x11 && r.interrupt == 0x13 && r.subclass == 0x40)
        check(r.virtualCable && r.reconnects && r.bootDevice && !r.normallyConnectable)
        for k in 0..<rec.count { check(BluetoothHIDRecord(keep(Array(rec[..<k]))) == nil) }
        check(BluetoothHIDRecord(keep([0x35, 0])) == nil)
        check(BluetoothSDPElement(h("1a00001124"))?.uuid == 0x1124)
        check(BluetoothSDPElement(h("1c0000112400001000800000805f9b34fb"))?.uuid == 0x1124)
        check(BluetoothSDPElement(h("1c0000112400001000800000805f9b34fc"))?.uuid == nil)
        check(BluetoothSDPElement(h("37ffffffff00")) == nil && BluetoothSDPElement(h("3000")) == nil)

        _ = c.search(0x1124, mtu: 100, into: o)
        _ = c.receive(h("01 0000 0002 0003"), into: o); check(c.state == .waiting)
        _ = c.receive(keep([1] + Array(o[1...2]) + [0, 2, 0, 3]), into: o)
        check(c.state == .failed && c.error == 3)
        for bad in ["0003 0010 00", "0004 0001 00 11", "0003 0000 00 ff"] {
            _ = c.search(0x1124, mtu: 100, into: o)
            _ = c.receive(keep([7] + Array(o[1...2]) + hexBytes(bad)), into: o)
            check(c.state == .failed)
        }
        var small = BluetoothSDPClient(buffer: bytes(20))
        n = small.search(0x1124, mtu: 100, into: o)!
        _ = small.receive(keep(sdpAnswer(Array(o[0..<n]), rec)), into: o)
        check(small.state == .failed)
    }

    static func gatt() {
        var a = arena()
        var g = BluetoothGATTClient(arena: &a)!
        let s = GATTServer.keyboard(), o = bytes(300), v = bytes(600)
        func run(_ first: Int) {
            var n = first
            while n > 0 { n = g.receive(keep(s.handle(Array(o[0..<n]))!), o) }
        }
        run(g.exchangeMTU(o)); check(g.mtu == 23 && g.state == .done)
        run(g.discoverServices(0, o)); check(g.services.count == 3 && g.service(0x180f)?.end == UInt16(s.db.count))
        run(g.discoverServices(0x1812, o)); check(g.services.count == 1)
        run(g.discoverCharacteristics(g.services[0], o)); check(g.characteristics.count == 6)
        let input = (0..<g.characteristics.count).map { g.characteristics[$0] }.first { $0.handle == s.input }!
        check(input.properties == 0x12 && input.end == UInt16(s.input + 2))
        run(g.discoverDescriptors(input, o))
        check(g.descriptor(0x2902) == UInt16(s.input + 1) && g.descriptor(0x2908) == UInt16(s.input + 2))
        run(g.read(UInt16(s.map), into: v, o)); check(Array(g.result) == numberedKeyboard)
        s[s.map] = pattern(44)
        run(g.read(UInt16(s.map), into: v, o)); check(g.state == .done && Array(g.result) == pattern(44))
        run(g.read(UInt16(s.map), into: bytes(10), o)); check(g.state == .failed)
        run(g.subscribe(UInt16(s.input + 1), o)); check(s[s.input + 1] == [1, 0])
        s.denied = 5
        run(g.read(UInt16(s.map), into: v, o)); check(g.error == 5 && BluetoothATT.needsSecurity(g.error))
        check(g.write(1, keep(zeros(21)), o) == 0 && g.state == .failed)
        check(BluetoothATT.uuid(h("fb349b5f8000008000100000 12180000")) == 0x1812 && BluetoothATT.uuid(keep(pattern(16))) == 0)

        // Hostile or missing replies.
        for bad in ["11 06 0100 0500 1218 0100 0500 1218", "11 06 0500 0100 1218", "11 07 00", "11 06", "11 06 0100"] {
            _ = g.discoverServices(0, o)
            check(g.receive(h(bad), o) == 0 && g.state == .failed)
        }
        _ = g.discoverServices(0, o)
        check(g.receive(h("11 06 f0ff ffff 1218"), o) == 0 && g.state == .done)
        g.expire(now: 100)
        _ = g.read(3, into: v, o)
        check(g.read(3, into: v, o) == 0)
        g.expire(now: 30_100); check(g.state == .failed && g.error == 0xfe)
        check(g.serve(h("10 0100 ffff 0028"), o) == 5 && Array(o[0..<5]) == hexBytes("01 10 0100 0a"))
        check(g.serve(h("02 4000"), o) == 3 && g.mtu == 64)
        check(g.serve(h("0b 00"), o) == 0 && g.serve(h("52 0100 00"), o) == 0)
    }

    static func leStack() {
        // A keyboard pairs with a displayed passkey from a private address.
        let r = Rig(le: true) { s in
            s.peer = privateAddress; s.randomPeer = true
            s.smp.io = 2; s.smp.method = .displayPasskey; s.smp.hold = true
        }
        check(r.sim.last(0x2001) == le64(0x7f) && r.sim.last(0x0c6d) == [1, 0])
        check(r.stack.discover(true) == .success)
        r.sim.advertise(); r.run()
        check(r.stack.host.peers.count == 2)
        let found = r.stack.host.peers[1]
        check(found.isInputDevice && found.lowEnergy && found.random)
        check(r.stack.connect(found) == .success)
        r.run()
        guard case .display(let shown)? = r.prompt else { fatalError("no passkey shown") }
        r.sim.smp.passkey = shown; r.sim.smp.hold = false
        r.sim.frame(6, r.sim.smp.held[0])
        r.run(40)
        check(r.ready, "\(r.events)")
        check(r.events == [.connected(handle: 0x41, peer: privateAddress), .prompt(handle: 0x41), .bonded(handle: 0x41, peer: remote), .ready(handle: 0x41, kind: .keyboard)])
        let link = r.stack.host.link(0x41)!
        check(link.encrypted && link.authenticated && link.keyBytes == 16 && link.random && link.interval == 24)
        let g = r.sim.gatt
        check(g[g.input + 1] == [1, 0] && g[g.battery + 1] == [1, 0])
        r.notify(g.input, keyReport(4))
        r.notify(g.input, keyReport(0))
        check(r.signals() == [.key(usage: 0x70004, down: true), .key(usage: 0x70004, down: false)] && r.stack.kind == .keyboard)
        check(r.stack.battery(0x41) == 87)
        r.notify(g.battery, [50]); check(r.stack.battery(0x41) == 50)
        g[g.battery] = [49]
        check(r.stack.refreshBattery(0x41) == .success); r.run(); check(r.stack.battery(0x41) == 49)
        check(r.stack.output(0x41, id: 3, keep([2])) == .success); r.run(); check(g[g.output] == [2])
        r.sim.deliver(5, sig(0x12, 1, words(6, 9, 20, 300))); r.run()
        check(r.stack.host.link(0x41)?.interval == 6 && r.stack.host.link(0x41)?.latency == 20)
        r.sim.deliver(4, [0x1d] + le16(g.input) + keyReport(5)); r.run()
        check(r.sim.frames.contains { $0.cid == 4 && $0.d == [0x1e] })
        r.sim.drop(0x08); r.run()
        check(r.signals() == [.key(usage: 0x70005, down: true), .key(usage: 0x70005, down: false)])
        check(r.failure == BluetoothFailure.none && r.code == 0x08)

        // Reconnection happens on its own, with a fresh private address.
        check(r.sim.last(0x200c) == [1, 0] && r.sim.last(0x200b)?[0] == 0)
        let asked = r.sim.smp.received.count
        let prand: UInt32 = 0x412345
        r.sim.peer = UInt64(prand) << 24 | UInt64(BluetoothSMPCrypto.ah(k: keep(rev(r.sim.smp.identity)), r: prand)!)
        r.events = []
        r.sim.advertise(); r.run(40)
        check(r.ready && r.sim.smp.received.count == asked && r.sim.encryptions.count == 2)
        check(r.events == [.connected(handle: 0x41, peer: r.sim.peer), .ready(handle: 0x41, kind: .keyboard)])
        check(r.stack.disconnect(0x41) == .success); r.run()

        // A peer that lost its key is reported, and the bond is kept.
        r.sim.smp.stored = zeros(16)
        r.sim.advertise(); r.run()
        check(r.failure == .keyRejected && r.code == 6 && r.stack.keys.count == 1)
        check(r.sim.last(0x200c) == [0, 0])
        r.wait(6000); check(r.sim.last(0x200c) == [1, 0])
        check(r.stack.forget(remote, lowEnergy: true) == .success && r.stack.keys.count == 0)
        r.run(); check(r.sim.last(0x200c) == [0, 0])

        // Mouse in boot mode, numeric comparison.
        var m = Rig(le: true) { $0.gatt = .bootMouse(); $0.smp.io = 1 }
        m.connect()
        check(m.prompt == .compare(m.sim.smp.shown))
        m.accept()
        check(m.ready && m.sim.gatt[m.sim.gatt.mode] == [0] && m.stack.kind == .mouse)
        m.notify(m.sim.gatt.input, [1, 5, 0xfb])
        check(m.signals() == [.key(usage: 0x90001, down: true), .motion(dx: 5, dy: -5)])
        check(m.stack.battery(0x41) == nil && m.stack.refreshBattery(0x41) == .unsupported)
        m.sim.push(m.sim.enc(0, 0)); m.run()
        check(m.failure == .encryption)

        // Passkey entry.
        m = Rig(le: true, policy(.keyboardOnly)) { $0.smp.io = 0; $0.smp.method = .enterPasskey; $0.smp.passkey = 90210 }
        m.connect()
        check(m.prompt == .enterPasskey && m.stack.enterPasskey(0x41, 90210) == .success)
        m.run(40); check(m.ready)

        // Refusals and faults.
        m = Rig(le: true) { $0.smp.auth = 1 }
        m.connect(); check(m.failure == .pairingFailed && m.code == 3 && m.stack.keys.count == 0)
        m = Rig(le: true)
        m.connect(); check(m.prompt == .consent)
        // Input injected before encryption goes nowhere.
        m.notify(m.sim.gatt.input, keyReport(4)); check(m.signals().isEmpty)
        m.wait(31_000); check(m.failure == .timeout)
        m = Rig(le: true) { $0.gatt.denied = 0x0f }
        m.connect(); m.accept(); check(m.failure == .weakKey && m.code == 0x0f)
        m = Rig(le: true) { $0.gatt = GATTServer(); $0.gatt.service(0x1800) }
        m.connect(); m.accept(); check(m.failure == .noInput)
        m = Rig(le: true) { $0.gatt.silent = true }
        m.connect(); m.accept(); m.wait(31_000); check(m.failure == .timeout)
        m = Rig(le: true) { $0.connectable = false }
        m.connect(); check(m.stack.connect(m.peer) == .busy)
        m.wait(16_000)
        check(m.events == [.connectFailed(peer: remote, code: 8)] && m.sim.count(0x200e) == 1 && m.stack.connecting == nil)
        m.sim.push(event(0x10, [0x42])); m.run()
        check(m.events.last == .fault(code: 0x42) && !m.stack.started && m.stack.host.hardwareError == 0x42)

        // Legacy bonds reconnect with their diversifier.
        m = Rig(le: true, policy { $0.allowLegacyLE = true }) { $0.smp.auth = 1; $0.smp.give = 1 }
        m.connect(); m.accept(); check(m.ready)
        m.sim.drop(); m.run()
        m.sim.advertise(); m.run(40)
        check(m.ready && Array(m.sim.encryptions[1][2..<12]) == le64(0x0102_0304_0506_0708) + le16(0x1234))
        let again = Rig(le: true, keys: m.stack.keys)
        again.connect(); check(again.failure == .legacyRefused && again.sim.count(0x0406) == 1)
    }

    static func classicStack() {
        var r = Rig(le: false) { $0.io = 2 }
        check(r.sim.last(0x0c56) == [1] && r.sim.last(0x0c7a) == [1] && r.sim.last(0x0c45) == [2] && r.sim.last(0x0c1a) == [0])
        check(r.sim.last(0x080f) == [5, 0] && r.sim.last(0x0c13)?.count == 248)
        check(r.stack.discover(true) == .success); r.run()
        let found = r.stack.host.peers[0]
        check(found.isInputDevice && found.withName { string($0) } == "Keys" && !r.stack.host.inquiring)
        check(r.stack.connect(found) == .success); r.run(40)
        check(r.sim.last(0x0405) == cat(bd(remote), le16(0xcc18), [1, 0], le16(0x9234), [1]))
        check(r.sim.last(0x042b) == bd(remote) + [1, 0, 5])
        check(r.ready, "\(r.events)")
        check(r.events == [.connected(handle: 0x41, peer: remote), .prompt(handle: 0x41), .bonded(handle: 0x41, peer: remote), .ready(handle: 0x41, kind: .keyboard)])
        let b = r.stack.keys.find(remote)!
        check(raw(b.key) == r.sim.linkKey && b.keyType == 8 && b.authenticated && b.secureConnections && b.classOfDevice == 0x2540)
        check(r.sim.last(0x0c1a) == [2] && r.sim.channels.count == 2 && r.stack.connection(0x41)?.l2cap.remoteFeatures == 0x80)
        check(r.stack.host.link(0x41)?.cipher == 2 && r.stack.host.link(0x41)?.authenticated == true)
        check(r.sim.control == [[0x43, 4]] && r.stack.battery(0x41) == 75)
        r.sim.charge = 100
        check(r.stack.refreshBattery(0x41) == .success); r.run(); check(r.stack.battery(0x41) == 50)
        r.sim.sendOn(0x13, [0xa1, 3] + keyReport(0x1e)); r.run()
        check(r.signals() == [.key(usage: 0x7001e, down: true)])
        check(r.stack.output(0x41, id: 3, keep([1])) == .success); r.run()
        check(r.sim.interrupt == [[0xa2, 3, 1]])
        r.sim.drop(); r.run()
        check(r.signals() == [.key(usage: 0x7001e, down: false)])

        // The device reconnects and secures the link itself.
        r.events = []
        r.sim.push(event(0x04, bd(0x1234) + le(0x2540, 3) + [1])); r.run()
        check(r.sim.last(0x040a) == bd(0x1234) + [0x0f] && r.events.isEmpty)
        r.sim.push(event(0x04, bd(remote) + le(0x2540, 3) + [1])); r.run()
        check(r.sim.last(0x0409) == bd(remote) + [0] && r.stack.connection(0x41)?.phase == .idle)
        r.sim.push(event(0x17, bd(remote))); r.run()
        check(r.sim.last(0x040b) == bd(remote) + raw(b.key))
        r.sim.open(0x11); r.run()
        check(r.sim.channels.isEmpty)
        r.sim.onOpen = { [unowned r] psm in if psm == 0x11 { r.sim.open(0x13) } }
        r.sim.push(r.sim.enc(0, 2)); r.run(40)
        check(r.ready && r.sim.count(0x0411) == 1, "\(r.events)")
        r.sim.onOpen = nil
        r.sim.drop(); r.run()

        // A device that waits for the host.
        r.sim.push(event(0x04, bd(remote) + le(0x2540, 3) + [1])); r.run()
        r.wait(3500); r.wait(3500); r.run()
        check(r.ready && r.sim.count(0x0411) == 2 && r.sim.count(0x042b) == 1)
        // Virtual cable unplug removes the bond.
        r.sim.sendOn(0x11, [0x15]); r.run()
        check(r.stack.keys.count == 0 && r.stack.connection(0x41) == nil && r.sim.last(0x0c1a) == [0])

        // Numeric comparison and Just Works.
        r = Rig(le: false) { $0.io = 1 }
        r.connect(); check(r.prompt == .compare(654321)); r.accept(); check(r.ready)
        r.sim.drop(); r.run()
        r.sim.linkKey = nil
        r.connect(); check(r.failure == .keyRejected && r.stack.keys.count == 1)
        r = Rig(le: false) { $0.io = 1 }
        r.connect(); check(r.stack.confirm(0x41, false) == .success); r.run()
        check(r.failure == .pairingFailed && r.sim.count(0x042d) == 1)
        r = Rig(le: false) { $0.record = hidRecord([], subclass: 0x80) }
        r.connect(); check(r.prompt == .consent); r.accept()
        check(r.ready && r.sim.control == [[0x70]] && r.stack.kind == .mouse)
        r.sim.sendOn(0x13, [0xa1, 2, 0, 3, 4]); r.run()
        check(r.signals() == [.motion(dx: 3, dy: 4)])
        r = Rig(le: false, policy(.keyboardOnly)) { $0.io = 0 }
        r.connect(); check(r.prompt == .enterPasskey && r.stack.enterPasskey(0x41, 123456) == .success)
        r.run(); check(r.ready && r.stack.keys.find(remote)?.keyType == 5)

        // Pairing started by the device, when allowed.
        r = Rig(le: false, policy { $0.acceptRemotePairing = true }) { $0.peerStarted = true }
        r.sim.push(event(0x04, bd(remote) + le(0x2540, 3) + [1])); r.run()
        r.sim.push(event(0x32, bd(remote) + [3, 0, 2]), event(0x31, bd(remote))); r.run()
        r.sim.push(event(0x33, bd(remote) + le32(1))); r.run()
        check(r.prompt == .consent); r.accept()
        r.sim.onOpen = { [unowned r] psm in if psm == 0x11 { r.sim.open(0x13) } }
        r.sim.open(0x11)
        r.sim.push(r.sim.enc(0, 2)); r.run(40)
        check(r.ready && r.stack.keys.count == 1, "\(r.events)")
        r.sim.onOpen = nil

        // Legacy PIN pairing.
        r = Rig(le: false) { $0.ssp = false }
        r.connect(); check(r.failure == .legacyRefused && r.sim.count(0x0411) == 0)
        r = Rig(le: false, policy { $0.allowLegacyPIN = true }) { $0.ssp = false }
        r.connect(); check(r.prompt == .enterPIN)
        check(r.stack.enterPIN(0x41, keep("0000")) == .success); r.run()
        check(r.ready && r.sim.last(0x040d) == bd(remote) + [4] + Array("0000".utf8) + zeros(12))
        let strict = Rig(le: false, keys: r.stack.keys)
        strict.connect(); check(strict.failure == .legacyRefused)

        // Weak keys and other faults.
        r = Rig(le: false) { $0.io = 2; $0.keySize = 1 }
        r.connect(); check(r.failure == .weakKey && r.stack.keys.count == 0)
        r = Rig(le: false) { $0.io = 2; $0.keyType = 3 }
        r.connect(); check(r.failure == .weakKey)
        r = Rig(le: false, policy { $0.requireAuthentication = true })
        r.connect(); check(r.failure == .pairingFailed && r.sim.count(0x042d) == 1)
        r = Rig(le: false) { $0.io = 2; $0.record = hidRecord([], subclass: 0, boot: false) }
        r.connect(); check(r.failure == .noInput)
        r = Rig(le: false) { $0.custom = { op, _ in op == 0x0411 ? [status(op)] : nil } }
        r.connect()
        r.sim.push(r.sim.enc()); r.run()
        check(r.failure == .encryption)
        r.sim.push(event(0x31, bd(remote))); r.run()
        check(r.sim.last(0x0434) == bd(remote) + [0x18])
        r = Rig(le: false) { $0.connectable = false }
        r.connect(); r.wait(16_000)
        check(r.events == [.connectFailed(peer: remote, code: 8)])
        r.sim.custom = { op, _ in op == 0x0405 ? [status(op), event(0x03, cat([4, 0, 0], bd(remote), [1, 0]))] : nil }
        r.connect(); check(r.events.last == .connectFailed(peer: remote, code: 4))

        // Garbage on every path must not trap.
        r = Rig(le: false) { $0.io = 2 }
        r.connect()
        let rng = MockRandom(5), junk = bytes(64)
        for i in 0..<400 {
            _ = rng.fill(junk)
            let j = Array(junk[0..<(i % 64)])
            r.sim.push(event(UInt8([0x02, 0x07, 0x12, 0x22, 0x2f, 0x3e, 0x3b, 0x32][i % 8]), j))
            r.sim.deliver(1, j)
            if let c = r.sim.channels.values.first(where: { $0.psm == 0x13 }) { r.sim.deliver(c.host, j) }
            r.run(1)
        }
        let l = Rig(le: true)
        l.connect(); l.accept()
        for i in 0..<300 {
            _ = rng.fill(junk)
            l.sim.deliver([4, 5, 6][i % 3], Array(junk[0..<(i % 40)]))
            l.run(1)
        }
        check(true)
    }

    static func qualcomm() {
        let v = QCABluetoothVersion(product: 0x19, patch: 0, rom: 0x200, soc: 0x4017_0200)
        check(rendered { QCABluetooth.patchPath(v, &$0) } == "qca/hmtbtfw20.tlv")
        check(rendered { QCABluetooth.configPath(v, board: 0x10f, &$0) } == "qca/hmtnv20.b10f")
        check(rendered { QCABluetooth.configPath(v, board: 0x0a, &$0) } == "qca/hmtnv20.b0a")
        check(rendered { QCABluetooth.configPath(v, board: 0xffff, &$0) } == "qca/hmtnv20.bin")
        check(QCABluetoothPatch(keep(patchImage()))?.product == 0x19 && QCABluetoothPatch(keep(nvmImage(0))) == nil)
        check(QCABluetooth.configAddress(keep(nvmImage(0))) == 0x5aad && QCABluetooth.configAddress(keep(tlv(4, nvmImage(0)))) == 0x5aad)

        func make(_ files: [String: [UInt8]], address: UInt64 = 0) -> (QCA, QCAChip, MockResources, MockClock) {
            let chip = QCAChip(), res = MockResources(), clock = MockClock()
            clock.step = 1000
            var a = arena(QCA.memory)
            return (QCA(port: chip.uart, clock: clock, resources: res, firmware: MockFirmware(files), arena: &a, address: address)!, chip, res, clock)
        }
        let files = ["qca/hmtbtfw20.tlv": patchImage(), "qca/hmtnv20.b10f": nvmImage(1), "qca/hmtnv20.bin": nvmImage(2)]
        var (c, chip, res, clock) = make(files, address: 0x0011_2233_4455)
        check(c.start() == .success && c.step == .ready, "\(c.step) \(c.status)")
        check(res.has("supply vddaon on") && res.has("supply vddrfa1p8 on"))
        check(c.boardID == 0x10f && !c.genericConfig && c.speedConfirmed && string(c.buildLabel) == "BTFW1")
        var want = nvmImage(1)
        _ = withMutableBytes(&want) { QCABluetooth.prepareConfig($0, baud: 3_200_000, inBandSleep: true) }
        check(chip.images == [patchImage(), want] && want[4 + 18 + 12] == 0x95)
        check(chip.sim.last(0xfc14) == hexBytes("001122334455") && c.host.info.address == 0x0011_2233_4455 && !c.defaultAddress)

        // In-band sleep.
        chip.ibs = true
        chip.beforeAck = [4] + event(0x05, [0, 1, 0, 0x13])
        check(c.host.send(0x0c01) == .success && chip.wakes == 1)
        let o = bytes(1100)
        check(c.host.transport.receive(into: o)?.length == 6 && o[0] == 5 && c.host.transport.receive(into: o)?.length == 6 && o[0] == 0x0e)
        chip.uart.rx += [0xfd, 0xfd]
        chip.uart.emit(.acl, words(0x2edc, 2) + [1, 2])
        chip.uart.emit(.event, event(0xff, [1, 8, 0, 0]))
        chip.uart.emit(.event, event(0x10, [3]))
        check(c.host.transport.receive(into: o)?.length == 3 && o[0] == 0x10)
        check(chip.acks == 2 && c.host.transport.diagnostics == 1 && c.host.transport.crashed)
        clock.t += 3_000_000
        check(c.host.transport.receive(into: o) == nil && chip.sleeps == 1)
        chip.deaf = true
        check(c.host.send(0x0c01) == .timedOut && c.host.transport.wakeFailures == 1)
        chip.deaf = false
        c.stop()
        check(c.step == .off && chip.sim.count(0xfc08) == 0 && res.has("supply vddaon off"))

        // Unknown board, lost confirmation, and a retry.
        (c, chip, res, clock) = make(files)
        chip.board = 0x333; chip.confirms = false; chip.mute = 1
        check(c.start() == .success && c.genericConfig && !c.speedConfirmed && c.defaultAddress)
        check(chip.images[1][chip.images[1].count - 301] == 2)
        check(res.log.filter { $0 == "supply vddaon on" }.count == 2)
        chip.ibs = true
        c.stop()
        check(chip.sim.ops.last == 0xfc08)

        (c, chip, res, clock) = make([:])
        check(c.start() == .notReady && c.step == .patch && res.log.filter { $0 == "supply vddaon on" }.count == 1 && res.has("supply vddaon off"))
        (c, chip, res, clock) = make(["qca/hmtbtfw20.tlv": patchImage(rom: 0x100)])
        check(c.start() == .invalidArgument && c.step == .patch)
        (c, chip, res, clock) = make(["qca/hmtbtfw20.tlv": patchImage()])
        check(c.start() == .notReady && c.step == .config)
        (c, chip, res, clock) = make(files)
        res.failing = ["vddwlmx"]
        check(c.start() == .fault && c.step == .power && res.has("supply vddwlcx off"))
    }
}
