import SwiftOSDriverCore

/// A minimal DHCP responder for a point-to-point USB network. It hands out
/// addresses in one /24 and offers no router or DNS server, so the peer
/// keeps its own default route. Addresses are host-order integers.
public enum LinkDHCP {
    public static var replySize: Int { 300 }

    /// Builds the reply to `request`. Returns the reply length, or 0 when
    /// the packet should be ignored.
    public static func reply(to request: BootBytes, server: UInt32, into out: UnsafeMutableRawBufferPointer) -> Int {
        guard request.count >= 244, out.count >= replySize, request[0] == 1, request[1] == 1, request[2] == 6,
              Bytes.be32(request, 236) == 0x6382_5363
        else { return 0 }
        var kind: UInt8 = 0
        var wanted = Bytes.be32(request, 12) ?? 0
        var chosen: UInt32 = 0
        var o = 240
        while o < request.count {
            let code = request[o]
            if code == 255 { break }
            if code == 0 { o += 1; continue }
            guard o + 1 < request.count else { return 0 }
            let n = Int(request[o + 1])
            guard o + 2 + n <= request.count else { return 0 }
            if code == 53 && n == 1 { kind = request[o + 2] }
            if code == 50 && n == 4 { wanted = Bytes.be32(request, o + 2) ?? 0 }
            if code == 54 && n == 4 { chosen = Bytes.be32(request, o + 2) ?? 0 }
            o += 2 + n
        }
        guard kind == 1 || kind == 3, chosen == 0 || chosen == server else { return 0 }
        let host = UInt32(request[33] ^ request[32]) % 200 + 16
        let lease = server & 0xffff_ff00 | host
        var answer: UInt8 = kind == 1 ? 2 : 5
        if kind == 3 && wanted != 0 && wanted != lease { answer = 6 }

        Bytes.wipe(UnsafeMutableRawBufferPointer(rebasing: out[0..<replySize]))
        out[0] = 2; out[1] = 1; out[2] = 6
        Bytes.copy(BootBytes(rebasing: request[4..<12]), into: out, at: 4)
        Bytes.copy(BootBytes(rebasing: request[28..<44]), into: out, at: 28)
        if answer != 6 {
            Bytes.putBE(UInt64(lease), width: 4, into: out, at: 16)
            Bytes.putBE(UInt64(server), width: 4, into: out, at: 20)
        }
        Bytes.putBE(0x6382_5363, width: 4, into: out, at: 236)
        var p = 240
        func option(_ code: UInt8, _ v: UInt32) {
            out[p] = code; out[p + 1] = 4
            Bytes.putBE(UInt64(v), width: 4, into: out, at: p + 2)
            p += 6
        }
        out[p] = 53; out[p + 1] = 1; out[p + 2] = answer; p += 3
        option(54, server)
        if answer != 6 {
            option(51, 86400)
            option(1, 0xffff_ff00)
        }
        out[p] = 255
        return replySize
    }
}
