// Software cryptography shared by the Wi-Fi and Bluetooth stacks. All
// buffers are raw bytes. Functions returning Bool return false on bad
// lengths. Output may overlap input.

public enum RadioHash: UInt8 {
    case sha1, sha256
    public var length: Int { self == .sha1 ? 20 : 32 }
}

public enum RadioCrypto {
    public static func hash(_ h: RadioHash, _ data: UnsafeRawBufferPointer, into out: UnsafeMutableRawBufferPointer) -> Bool {
        guard out.count == h.length else { return false }
        var s = CryptoHasher(h)
        s.update(data)
        s.finish(out)
        return true
    }

    /// HMAC over the concatenation of up to four parts.
    public static func hmac(_ h: RadioHash, key: UnsafeRawBufferPointer, _ a: UnsafeRawBufferPointer,
                            _ b: UnsafeRawBufferPointer = Bytes.empty, _ c: UnsafeRawBufferPointer = Bytes.empty,
                            _ d: UnsafeRawBufferPointer = Bytes.empty, into out: UnsafeMutableRawBufferPointer) -> Bool {
        guard out.count == h.length else { return false }
        var m = CryptoHMAC(h, key: key)
        m.update(a); m.update(b); m.update(c); m.update(d)
        m.finish(out)
        return true
    }

    /// AES-128 single block, big-endian standard byte order.
    public static func aesEncrypt(key: UnsafeRawBufferPointer, _ input: UnsafeRawBufferPointer,
                                  into out: UnsafeMutableRawBufferPointer) -> Bool {
        guard key.count == 16, input.count == 16, out.count == 16 else { return false }
        var aes = CryptoAES(key)
        aes.encrypt(CryptoBlock(input)).store(out)
        aes.wipe()
        return true
    }

    public static func aesDecrypt(key: UnsafeRawBufferPointer, _ input: UnsafeRawBufferPointer,
                                  into out: UnsafeMutableRawBufferPointer) -> Bool {
        guard key.count == 16, input.count == 16, out.count == 16 else { return false }
        var aes = CryptoAES(key)
        aes.decrypt(CryptoBlock(input)).store(out)
        aes.wipe()
        return true
    }

    /// AES-128-CMAC (RFC 4493) over the concatenation of the parts.
    public static func cmac(key: UnsafeRawBufferPointer, _ a: UnsafeRawBufferPointer,
                            _ b: UnsafeRawBufferPointer = Bytes.empty, _ c: UnsafeRawBufferPointer = Bytes.empty,
                            _ d: UnsafeRawBufferPointer = Bytes.empty, into out: UnsafeMutableRawBufferPointer) -> Bool {
        guard key.count == 16, out.count == 16 else { return false }
        var m = CryptoCMAC(key)
        m.update(a); m.update(b); m.update(c); m.update(d)
        m.finish().store(out)
        return true
    }
}
