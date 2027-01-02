import SwiftOSDriverCore
import SwiftOSFirmware

/// Text console on the framebuffer that firmware left running.
struct BringUpScreen {
    let pixels: UnsafeMutablePointer<UInt32>
    let width: Int
    let height: Int
    let stride: Int
    let swap: Bool
    let scale: Int
    let margin: Int
    let top: Int
    let columns: Int
    let rows: Int
    private(set) var column = 0
    private(set) var row = 0

    var cellWidth: Int { 6 * scale }
    var cellHeight: Int { 10 * scale }

    init?(_ fb: BootFramebuffer, pixels: UnsafeMutablePointer<UInt32>) {
        self.pixels = pixels
        width = Int(fb.width); height = Int(fb.height); stride = Int(fb.strideInPixels)
        swap = fb.format == .rgbx8888
        // About 100 columns on any panel.
        scale = max(1, min(width / 600, 6))
        margin = 8 * scale
        top = margin + 16 * scale
        columns = (width - 2 * margin) / (6 * scale)
        rows = (height - top - margin) / (10 * scale)
        guard columns >= 20, rows >= 4 else { return nil }
    }

    /// Takes 0xRRGGBB.
    func color(_ rgb: UInt32) -> UInt32 {
        swap ? (rgb & 0xff00) | (rgb & 0xff) << 16 | (rgb >> 16) & 0xff : rgb
    }

    var background: UInt32 { color(0x101418) }
    var ink: UInt32 { color(0xe8ecf0) }
    var accent: UInt32 { color(0xf0883e) }

    func fill(_ x: Int, _ y: Int, _ w: Int, _ h: Int, _ c: UInt32) {
        let x1 = min(x + w, width), y1 = min(y + h, height)
        guard x >= 0, y >= 0, x < x1, y < y1 else { return }
        var j = y
        while j < y1 {
            let line = pixels + j * stride
            var i = x
            while i < x1 { line[i] = c; i += 1 }
            j += 1
        }
    }

    static func pack(_ a: UInt64, _ b: UInt64, _ c: UInt64, _ d: UInt64, _ e: UInt64, _ f: UInt64, _ g: UInt64) -> UInt64 {
        a | b << 5 | c << 10 | d << 15 | e << 20 | f << 25 | g << 30
    }

    /// The kernel font plus the punctuation that boot lines use.
    static func glyph(_ ch: UInt8) -> UInt64 {
        switch ch {
        case 33: return pack(4, 4, 4, 4, 4, 0, 4)
        case 34: return pack(10, 10, 10, 0, 0, 0, 0)
        case 36: return pack(4, 15, 20, 14, 5, 30, 4)
        case 38: return pack(12, 18, 20, 8, 21, 18, 13)
        case 39: return pack(4, 4, 8, 0, 0, 0, 0)
        case 94: return pack(4, 10, 17, 0, 0, 0, 0)
        case 96: return pack(8, 4, 2, 0, 0, 0, 0)
        case 123: return pack(2, 4, 4, 8, 4, 4, 2)
        case 125: return pack(8, 4, 4, 2, 4, 4, 8)
        case 35: return pack(10, 10, 31, 10, 31, 10, 10)
        case 37: return pack(24, 25, 2, 4, 8, 19, 3)
        case 40: return pack(2, 4, 8, 8, 8, 4, 2)
        case 41: return pack(8, 4, 2, 2, 2, 4, 8)
        case 42: return pack(0, 4, 21, 14, 21, 4, 0)
        case 43: return pack(0, 4, 4, 31, 4, 4, 0)
        case 44: return pack(0, 0, 0, 0, 12, 4, 8)
        case 47: return pack(1, 1, 2, 4, 8, 16, 16)
        case 59: return pack(0, 12, 12, 0, 12, 4, 8)
        case 60: return pack(1, 2, 4, 8, 4, 2, 1)
        case 61: return pack(0, 0, 31, 0, 31, 0, 0)
        case 63: return pack(14, 17, 1, 2, 4, 0, 4)
        case 92: return pack(16, 16, 8, 4, 2, 1, 1)
        case 124: return pack(4, 4, 4, 4, 4, 4, 4)
        default: return BitmapFont.glyph(for: ch)
        }
    }

    func draw(_ ch: UInt8, _ x: Int, _ y: Int, _ c: UInt32, _ s: Int) {
        let g = Self.glyph(ch)
        var r = 0
        while r < 7 {
            var k = 0
            while k < 5 {
                if (g >> UInt64(r * 5 + 4 - k)) & 1 != 0 { fill(x + k * s, y + r * s, s, s, c) }
                k += 1
            }
            r += 1
        }
    }

    func draw(_ text: StaticString, _ x: Int, _ y: Int, _ c: UInt32, _ s: Int) {
        let b = Bytes.view(text)
        var i = 0
        while i < b.count { draw(b[i], x + i * 6 * s, y, c, s); i += 1 }
    }

    mutating func clear() {
        fill(0, 0, width, height, background)
        draw("SWIFTOS", margin, margin, accent, scale + 1)
        // One bar per primary color shows whether channels are in order.
        let bar = 12 * scale, x = width - margin - 3 * bar
        fill(x, margin, bar, 10 * scale, color(0xe03030))
        fill(x + bar, margin, bar, 10 * scale, color(0x30c050))
        fill(x + 2 * bar, margin, bar, 10 * scale, color(0x3060e0))
        column = 0; row = 0
    }

    func clearRow(_ r: Int) { fill(0, top + r * cellHeight, width, cellHeight, background) }

    mutating func newline() {
        column = 0
        row += 1
        if row >= rows { row = 0; clearRow(0) }
        // Keep a blank row below the newest text once the screen wraps.
        clearRow((row + 1) % rows)
    }

    mutating func write(_ bytes: UnsafeRawBufferPointer, _ c: UInt32? = nil) {
        let c = c ?? ink
        var i = 0
        while i < bytes.count {
            let ch = bytes[i]
            i += 1
            if ch == 10 { newline(); continue }
            if column >= columns { newline() }
            draw(ch, margin + column * cellWidth, top + row * cellHeight, c, scale)
            column += 1
        }
    }

    /// Removes the last `n` characters, across wrapped rows.
    mutating func erase(_ n: Int) {
        var k = n
        while k > 0 {
            if column == 0 { column = columns; row = (row + rows - 1) % rows }
            column -= 1
            fill(margin + column * cellWidth, top + row * cellHeight, cellWidth, cellHeight, background)
            k -= 1
        }
    }

    mutating func cursor(_ on: Bool) {
        if column >= columns { if !on { return }; newline() }
        fill(margin + column * cellWidth, top + row * cellHeight + 7 * scale, 5 * scale, scale, on ? accent : background)
    }

    mutating func write(_ text: StaticString, _ c: UInt32? = nil) { write(Bytes.view(text), c) }

    /// Copies the screen into `out` as a grayscale PGM, sampling every
    /// `step`th pixel. Returns the number of bytes written.
    func snapshot(into out: UnsafeMutableRawBufferPointer) -> Int {
        var step = scale
        while (width / step) * (height / step) + 32 > out.count { step += 1 }
        let w = width / step, h = height / step
        guard w > 0, h > 0 else { return 0 }
        var head = TextWriter(storage: out)
        head.text("P5\n"); head.decimal(UInt64(w)); head.byte(32); head.decimal(UInt64(h)); head.text("\n255\n")
        var o = head.count
        var y = 0
        while y < h {
            let line = pixels + y * step * stride
            var x = 0
            while x < w {
                let p = line[x * step]
                let sum = (p & 0xff) + ((p >> 8) & 0xff) * 2 + ((p >> 16) & 0xff)
                out[o] = UInt8(sum >> 2)
                o += 1; x += 1
            }
            y += 1
        }
        return o
    }
}
