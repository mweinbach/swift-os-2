/// Turns touchpad contacts into pointer motion, buttons and scrolling.
/// Signals from a mouse pass through. Times are in milliseconds.
public struct InputPointer {
    public let surface: HIDSurface
    /// Pointer counts per millimetre at slow speed.
    public var speed: Int32 = 8
    public var accelerate = true
    public var tapToClick = true
    /// The whole surface is one button; two fingers or the lower right
    /// corner make it a right click.
    public var clickpad = true
    /// Content follows the fingers.
    public var naturalScroll = false
    public var scrollMicrometres: Int32 = 4000
    public var tapMilliseconds: UInt64 = 200
    public var tapMicrometres: Int32 = 2000

    struct Finger { var id: UInt8 = 0, x: Int64 = 0, y: Int64 = 0, x0: Int64 = 0, y0: Int64 = 0, down = false, fresh = false }

    let width: Int64, height: Int64
    var fingers = [10 of Finger](repeating: Finger())
    var out = [16 of InputSignal](repeating: .sync)
    var head = 0, count = 0
    var touched = false, changed = false
    var button = false, buttonWas = false, pressed: UInt32 = 0
    var began: UInt64 = 0, last: UInt64 = 0
    var most = 0, active = false, spoiled = false
    var restX: Int64 = 0, restY: Int64 = 0, scrollX: Int64 = 0, scrollY: Int64 = 0

    public init(_ surface: HIDSurface, clickpad: Bool = true) {
        self.surface = surface; self.clickpad = clickpad
        let w = Int64(surface.maxX) - Int64(surface.minX), h = Int64(surface.maxY) - Int64(surface.minY)
        // Without a stated size, assume a 100 mm wide pad.
        width = surface.widthMicrometres > 0 ? min(Int64(surface.widthMicrometres), 4_000_000) : 100_000
        if surface.heightMicrometres > 0 { height = min(Int64(surface.heightMicrometres), 4_000_000) }
        else { height = w > 0 && h > 0 ? min(max(width * h / w, 1000), 4_000_000) : 60_000 }
    }

    func scale(_ v: Int32, _ lo: Int32, _ hi: Int32, _ size: Int64) -> Int64 {
        let span = Int64(hi) - Int64(lo)
        guard span > 0 else { return 0 }
        return (min(max(Int64(v), Int64(lo)), Int64(hi)) - Int64(lo)) * size / span
    }

    mutating func emit(_ s: InputSignal) {
        guard count < 16 else { return }
        out[(head + count) % 16] = s; count += 1
    }

    public mutating func next() -> InputSignal? {
        guard count > 0 else { return nil }
        let s = out[head]
        head = (head + 1) % 16; count -= 1
        return s
    }

    public var fingerCount: Int {
        var n = 0, i = 0
        while i < 10 { if fingers[i].down { n += 1 }; i += 1 }
        return n
    }

    public mutating func feed(_ s: InputSignal, now: UInt64) {
        switch s {
        case .contact(let id, let x, let y, let down):
            touched = true
            let px = scale(x, surface.minX, surface.maxX, width), py = scale(y, surface.minY, surface.maxY, height)
            var i = 0, free = -1
            while i < 10 {
                if fingers[i].down && fingers[i].id == id { break }
                if !fingers[i].down && free < 0 { free = i }
                i += 1
            }
            if i < 10 {
                if down { move(i, px, py) } else { fingers[i].down = false; changed = true }
            } else if down && free >= 0 {
                fingers[free] = Finger(id: id, x: px, y: py, x0: px, y0: py, down: true, fresh: true)
                changed = true
            }
        case .key(let u, let down):
            if u == 0x9_0001 && clickpad { button = down; touched = true }
            else { emit(s) }
        case .sync: frame(now)
        default: emit(s)
        }
    }

    var dx: Int64 = 0, dy: Int64 = 0, movers: Int64 = 0, lead = -1, leadX: Int64 = 0, leadY: Int64 = 0

    mutating func move(_ i: Int, _ x: Int64, _ y: Int64) {
        let mx = x - fingers[i].x, my = y - fingers[i].y
        fingers[i].x = x; fingers[i].y = y
        if abs(x - fingers[i].x0) + abs(y - fingers[i].y0) > Int64(tapMicrometres) { spoiled = true }
        guard !fingers[i].fresh else { return }
        dx += mx; dy += my; movers += 1
        // While dragging, the finger that travels furthest leads.
        if lead < 0 || abs(mx) + abs(my) > abs(leadX) + abs(leadY) { lead = i; leadX = mx; leadY = my }
    }

    mutating func pointer(_ x: Int64, _ y: Int64, _ dt: UInt64) {
        var gain: Int64 = 256
        if accelerate && dt > 0 {
            // Micrometres per millisecond; speed up beyond 60 mm/s.
            let v = (abs(x) + abs(y)) / Int64(min(max(dt, 4), 10_000))
            if v > 60 { gain += min((v - 60) * 2, 512) }
        }
        let k = Int64(min(max(speed, 0), 1000)) * gain
        restX += x * k; restY += y * k
        let ox = restX / 256_000, oy = restY / 256_000
        restX -= ox * 256_000; restY -= oy * 256_000
        if ox != 0 || oy != 0 { emit(.motion(dx: Int32(clamping: ox), dy: Int32(clamping: oy))) }
    }

    mutating func scroll(_ x: Int64, _ y: Int64) {
        let step = Int64(max(scrollMicrometres, 100))
        scrollX += x; scrollY += y
        let ox = scrollX / step, oy = scrollY / step
        scrollX -= ox * step; scrollY -= oy * step
        guard ox != 0 || oy != 0 else { return }
        // Wheel up is positive; fingers moving up scroll up unless natural.
        let sign: Int64 = naturalScroll ? -1 : 1
        emit(.scroll(dx: Int32(clamping: ox * sign), dy: Int32(clamping: -oy * sign)))
    }

    mutating func frame(_ now: UInt64) {
        defer { dx = 0; dy = 0; movers = 0; lead = -1; leadX = 0; leadY = 0; touched = false; changed = false }
        guard touched || button != buttonWas else { emit(.sync); return }
        let n = fingerCount, dt = now >= last ? now - last : 0
        last = now
        if n > 0 && !active {
            active = true; began = now; most = 0; spoiled = button || pressed != 0
            restX = 0; restY = 0; scrollX = 0; scrollY = 0
        }
        most = max(most, n)
        if changed { scrollX = 0; scrollY = 0 }
        else if movers > 0 {
            if pressed != 0 { pointer(leadX, leadY, dt) }
            else if n == 1 { pointer(dx, dy, dt) }
            else if n == 2 { scroll(dx / movers, dy / movers) }
        }
        if button != buttonWas {
            buttonWas = button
            if button {
                spoiled = true
                pressed = n >= 2 || inCorner() ? 0x9_0002 : 0x9_0001
                if n >= 3 { pressed = 0x9_0003 }
                emit(.key(usage: pressed, down: true))
            } else if pressed != 0 { emit(.key(usage: pressed, down: false)); pressed = 0 }
        }
        if n == 0 && active {
            active = false
            if tapToClick && !spoiled && now >= began && now - began <= tapMilliseconds && most <= 3 {
                let u: UInt32 = most == 1 ? 0x9_0001 : most == 2 ? 0x9_0002 : 0x9_0003
                emit(.key(usage: u, down: true)); emit(.sync); emit(.key(usage: u, down: false))
            }
        }
        var i = 0
        while i < 10 { fingers[i].fresh = false; i += 1 }
        emit(.sync)
    }

    func inCorner() -> Bool {
        var i = 0
        while i < 10 {
            if fingers[i].down && fingers[i].x > width / 2 && fingers[i].y > height * 4 / 5 { return true }
            i += 1
        }
        return false
    }

    /// Forgets all fingers and releases a held button.
    public mutating func reset() {
        var i = 0
        while i < 10 { fingers[i] = Finger(); i += 1 }
        if pressed != 0 { emit(.key(usage: pressed, down: false)); emit(.sync) }
        pressed = 0; button = false; buttonWas = false; active = false
        dx = 0; dy = 0; movers = 0; lead = -1
    }
}
