import SwiftOSDriverCore

extension VulkanDevice {
    func inside(_ o: VkOffset2D, _ e: VkExtent2D, _ i: AdrenoImage) -> Bool {
        o.x >= 0 && o.y >= 0 && e.width > 0 && e.height > 0
            && UInt64(o.x) + UInt64(e.width) <= UInt64(i.width) && UInt64(o.y) + UInt64(e.height) <= UInt64(i.height)
    }

    func texel(_ i: AdrenoImage, _ o: VkOffset2D) -> UInt64 {
        i.address + UInt64(o.y) * UInt64(i.pitch) + UInt64(o.x) * UInt64(i.format.bytes)
    }

    /// Runs one of the internal transfer programs over a rectangle of bytes.
    func transfer(_ c: UnsafeMutablePointer<CommandObject>, from src: UInt64, _ srcPitch: UInt32, to dst: UInt64, _ dstPitch: UInt32,
                  bytes: UInt32, rows: UInt32, fill: (UInt32, UInt32, UInt32, UInt32)? = nil) {
        guard bytes > 0, rows > 0, let u = c.pointee.data(64) else { return }
        let src = fill == nil ? src : dst
        let sb = src & ~3, db = dst & ~3
        let so = UInt32(src - sb), dof = UInt32(dst - db)
        let aligned = (so | dof | srcPitch | dstPitch | bytes) & 3 == 0
        let kind: AdrenoInternal.Program = fill != nil ? .fill : aligned ? .copyWords : .copyBytes
        let span = (dof + bytes + 3) & ~3
        var gx = min((span / 4 + AdrenoInternal.group - 1) / AdrenoInternal.group, 1024)
        var gy = min(rows, 4096)
        var local = AdrenoInternal.group, xstep = gx * local * 4
        if kind == .copyBytes && rows > 1 && (dstPitch < span + 4 && (dstPitch | dof) & 3 != 0) {
            // Rows may share a word, so one lane does them in order.
            gx = 1; gy = 1; local = 1; xstep = 4
        }
        let w = u.cpu
        Bytes.w64(sb, w, 0); Bytes.w64(db, w, 8)
        Bytes.w32(so, w, 16); Bytes.w32(dof, w, 20); Bytes.w32(srcPitch, w, 24); Bytes.w32(dstPitch, w, 28)
        Bytes.w32(bytes, w, 32); Bytes.w32(rows, w, 36); Bytes.w32(xstep, w, 40); Bytes.w32(gy, w, 44)
        if let f = fill { Bytes.w32(f.0, w, 48); Bytes.w32(f.1, w, 52); Bytes.w32(f.2, w, 56); Bytes.w32(f.3, w, 60) }
        c.pointee.stream.limit((c.pointee.top - 1024) / 4)
        c.pointee.stream.dispatch(program(kind), AdrenoBindings(uniforms: u.device, vectors: 4), local: (local, 1, 1), groups: (gx, gy, 1))
    }

    public func cmdCopyBuffer(_ h: VkCommandBuffer, from: VkBuffer, _ srcOffset: UInt64 = 0, to: VkBuffer, _ dstOffset: UInt64 = 0, size: UInt64) {
        guard let c = outside(h) else { return }
        guard let s = bound(from), let d = bound(to), size != vkWholeSize, range(srcOffset, size, s.size) != nil,
              range(dstOffset, size, d.size) != nil else { c.pointee.fail(); return }
        let a = s.address + srcOffset, b = d.address + dstOffset
        guard a + size <= b || b + size <= a else { c.pointee.fail(); return }
        transfer(c, from: a, 0, to: b, 0, bytes: UInt32(size), rows: 1)
    }

    public func cmdFillBuffer(_ h: VkCommandBuffer, _ b: VkBuffer, offset: UInt64 = 0, size: UInt64 = vkWholeSize, data: UInt32) {
        guard let c = outside(h) else { return }
        guard let o = bound(b), let r = range(offset, size, o.size), offset & 3 == 0, size == vkWholeSize || size & 3 == 0 else { c.pointee.fail(); return }
        transfer(c, from: 0, 0, to: o.address + offset, 0, bytes: UInt32(r.1) & ~3, rows: 1, fill: (data, data, data, data))
    }

    public func cmdUpdateBuffer(_ h: VkCommandBuffer, _ b: VkBuffer, offset: UInt64 = 0, _ data: UnsafeRawBufferPointer) {
        guard let c = outside(h) else { return }
        guard let o = bound(b), data.count <= 65536, (offset | UInt64(data.count)) & 3 == 0,
              range(offset, UInt64(data.count), o.size) != nil else { c.pointee.fail(); return }
        guard let s = c.pointee.data(data.count) else { return }
        _ = Bytes.move(data, into: s.cpu)
        transfer(c, from: s.device, 0, to: o.address + offset, 0, bytes: UInt32(data.count), rows: 1)
    }

    func bufferImage(_ h: VkCommandBuffer, _ b: VkBuffer, _ i: VkImage, _ r: VkBufferImageCopy, upload: Bool) {
        guard let c = outside(h) else { return }
        guard let o = bound(b), let t = bound(i)?.image, inside(r.imageOffset, r.imageExtent, t),
              r.bufferRowLength == 0 || r.bufferRowLength >= r.imageExtent.width, r.bufferRowLength <= 1 << 20,
              r.bufferOffset % UInt64(t.format.bytes) == 0 else { c.pointee.fail(); return }
        let bpp = t.format.bytes
        let pitch = (r.bufferRowLength == 0 ? r.imageExtent.width : r.bufferRowLength) * bpp
        let row = r.imageExtent.width * bpp
        let need = UInt64(pitch) * UInt64(r.imageExtent.height - 1) + UInt64(row)
        guard range(r.bufferOffset, need, o.size) != nil else { c.pointee.fail(); return }
        let lin = o.address + r.bufferOffset, img = texel(t, r.imageOffset)
        if upload { transfer(c, from: lin, pitch, to: img, t.pitch, bytes: row, rows: r.imageExtent.height) }
        else { transfer(c, from: img, t.pitch, to: lin, pitch, bytes: row, rows: r.imageExtent.height) }
    }

    public func cmdCopyBufferToImage(_ h: VkCommandBuffer, _ b: VkBuffer, _ i: VkImage, _ r: VkBufferImageCopy) { bufferImage(h, b, i, r, upload: true) }
    public func cmdCopyImageToBuffer(_ h: VkCommandBuffer, _ i: VkImage, _ b: VkBuffer, _ r: VkBufferImageCopy) { bufferImage(h, b, i, r, upload: false) }

    public func cmdCopyImage(_ h: VkCommandBuffer, from: VkImage, _ src: VkOffset2D = VkOffset2D(), to: VkImage, _ dst: VkOffset2D = VkOffset2D(),
                             extent: VkExtent2D) {
        guard let c = outside(h) else { return }
        guard let s = bound(from)?.image, let d = bound(to)?.image, s.format.bytes == d.format.bytes,
              inside(src, extent, s), inside(dst, extent, d) else { c.pointee.fail(); return }
        if s.address == d.address {
            let overlapX = abs(Int64(src.x) - Int64(dst.x)) < Int64(extent.width), overlapY = abs(Int64(src.y) - Int64(dst.y)) < Int64(extent.height)
            if overlapX && overlapY { c.pointee.fail(); return }
        }
        transfer(c, from: texel(s, src), s.pitch, to: texel(d, dst), d.pitch, bytes: extent.width * s.format.bytes, rows: extent.height)
    }

    public func cmdClearColorImage(_ h: VkCommandBuffer, _ i: VkImage, _ color: VkClearColorValue) {
        guard let c = outside(h) else { return }
        guard let t = bound(i)?.image else { c.pointee.fail(); return }
        c.pointee.stream.beginPass(t)
        clear(c, VkRect2D(0, 0, t.width, t.height), color)
        c.pointee.stream.endPass()
    }

    /// Scales `src` onto `dst`. Reversed corners mirror the image.
    public func cmdBlitImage(_ h: VkCommandBuffer, from: VkImage, _ s0: VkOffset2D, _ s1: VkOffset2D,
                             to: VkImage, _ d0: VkOffset2D, _ d1: VkOffset2D, filter: VkFilter = .nearest) {
        guard let c = outside(h) else { return }
        func fits(_ p: VkOffset2D, _ i: AdrenoImage) -> Bool { p.x >= 0 && p.y >= 0 && p.x <= Int32(i.width) && p.y <= Int32(i.height) }
        guard let s = bound(from)?.image, let d = bound(to)?.image, s.address != d.address,
              fits(s0, s), fits(s1, s), fits(d0, d), fits(d1, d), s0.x != s1.x, s0.y != s1.y, d0.x != d1.x, d0.y != d1.y,
              (s.format.type == .f32) == (d.format.type == .f32) else { c.pointee.fail(); return }
        let integer = s.format.type != .f32
        guard let t = c.pointee.data(128) else { return }
        AdrenoDescriptor.texture(s, into: t.cpu, at: 0)
        AdrenoDescriptor.sampler(AdrenoSampler(linear: filter == .linear && !integer), into: t.cpu, at: 64)
        let kx = Float(s1.x - s0.x) / Float(d1.x - d0.x) / Float(s.width)
        let ky = Float(s1.y - s0.y) / Float(d1.y - d0.y) / Float(s.height)
        let bx = Float(s0.x) / Float(s.width) - Float(d0.x) * kx
        let by = Float(s0.y) / Float(s.height) - Float(d0.y) * ky
        let rect = VkRect2D(min(d0.x, d1.x), min(d0.y, d1.y), UInt32(abs(d1.x - d0.x)), UInt32(abs(d1.y - d0.y)))
        c.pointee.stream.limit((c.pointee.top - 1024) / 4)
        c.pointee.stream.beginPass(d)
        cover(c, rect, integer ? .blitInteger : .blit, (kx.bitPattern, ky.bitPattern, bx.bitPattern, by.bitPattern), descriptors: t.device)
        c.pointee.stream.endPass()
    }
}
