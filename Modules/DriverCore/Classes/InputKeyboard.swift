public enum InputKey: UInt8 {
    case character, enter, escape, backspace, tab, insert, delete, home, end, pageUp, pageDown
    case left, right, up, down, function, menu, printScreen, pause
    case volumeUp, volumeDown, mute, playPause, next, previous, brightnessUp, brightnessDown, microphoneMute, airplane
}

public struct InputModifiers: Equatable {
    /// HID modifier bits: left control, shift, alt, gui, then the right four.
    public var bits: UInt8 = 0
    public init(_ bits: UInt8 = 0) { self.bits = bits }
    public var control: Bool { bits & 0x11 != 0 }
    public var shift: Bool { bits & 0x22 != 0 }
    public var alt: Bool { bits & 0x44 != 0 }
    public var command: Bool { bits & 0x88 != 0 }
}

public struct InputKeystroke: Equatable {
    public var key: InputKey
    /// ASCII for `.character`, the function number for `.function`.
    public var character: UInt8
    public var usage: UInt32
    public var modifiers: InputModifiers
    public var repeated: Bool
}

/// Translates key signals to keystrokes on a US layout, with auto-repeat.
/// Times are in milliseconds.
public struct InputKeyboard {
    public var repeatDelay: UInt64 = 500
    public var repeatInterval: UInt64 = 33
    public private(set) var modifiers = InputModifiers()
    public var capsLock = false
    public var numLock = true
    public var scrollLock = false
    var held: UInt32 = 0
    var due: UInt64 = 0

    public init() {}

    /// Indicator bits for `HIDDevice.setIndicators`.
    public var indicators: UInt8 { (numLock ? 1 : 0) | (capsLock ? 2 : 0) | (scrollLock ? 4 : 0) }

    // Usages 0x1e through 0x38, then 0x64.
    static var plain: StaticString { "1234567890\n\u{1b}\u{8}\t -=[]\\#;'`,./\\" }
    static var shifted: StaticString { "!@#$%^&*()\n\u{1b}\u{8}\t _+{}|~:\"~<>?|" }
    static var keypad: StaticString { "/*-+\n1234567890." }

    static func navigation(_ k: UInt8) -> InputKey? {
        switch k {
        case 0x28, 0x58: return .enter
        case 0x29: return .escape
        case 0x2a: return .backspace
        case 0x2b: return .tab
        case 0x46: return .printScreen
        case 0x48: return .pause
        case 0x49: return .insert
        case 0x4a: return .home
        case 0x4b: return .pageUp
        case 0x4c: return .delete
        case 0x4d: return .end
        case 0x4e: return .pageDown
        case 0x4f: return .right
        case 0x50: return .left
        case 0x51: return .down
        case 0x52: return .up
        case 0x65: return .menu
        case 0x7f: return .mute
        case 0x80: return .volumeUp
        case 0x81: return .volumeDown
        default: return nil
        }
    }

    static func media(_ u: UInt32) -> InputKey? {
        switch u {
        case 0xc_00e9: return .volumeUp
        case 0xc_00ea: return .volumeDown
        case 0xc_00e2: return .mute
        case 0xc_00cd, 0xc_00b0, 0xc_00b1: return .playPause
        case 0xc_00b5: return .next
        case 0xc_00b6: return .previous
        case 0xc_006f: return .brightnessUp
        case 0xc_0070: return .brightnessDown
        case 0x1_00c6: return .airplane
        case 0xb_002f: return .microphoneMute
        default: return nil
        }
    }

    /// The keystroke a usage produces under the current modifiers.
    public func translate(_ usage: UInt32) -> InputKeystroke? {
        func make(_ k: InputKey, _ c: UInt8 = 0) -> InputKeystroke {
            InputKeystroke(key: k, character: c, usage: usage, modifiers: modifiers, repeated: false)
        }
        guard usage >> 16 == 7 else {
            guard let m = InputKeyboard.media(usage) else { return nil }
            return make(m)
        }
        guard usage & 0xffff < 256 else { return nil }
        let k = UInt8(usage & 0xff), shift = modifiers.shift
        if let n = InputKeyboard.navigation(k) { return make(n) }
        let table = Bytes.view(shift ? InputKeyboard.shifted : InputKeyboard.plain)
        switch k {
        case 0x04...0x1d:
            let c = 97 + (k - 4)
            if modifiers.control { return make(.character, c - 96) }
            return make(.character, shift != capsLock ? c - 32 : c)
        case 0x1e...0x38: return make(.character, table[Int(k - 0x1e)])
        case 0x64: return make(.character, table[27])
        case 0x3a...0x45: return make(.function, k - 0x39)
        case 0x68...0x73: return make(.function, k - 0x68 + 13)
        case 0x54...0x63:
            if !numLock && k >= 0x59 {
                switch k {
                case 0x59: return make(.end)
                case 0x5a: return make(.down)
                case 0x5b: return make(.pageDown)
                case 0x5c: return make(.left)
                case 0x5e: return make(.right)
                case 0x5f: return make(.home)
                case 0x60: return make(.up)
                case 0x61: return make(.pageUp)
                case 0x62: return make(.insert)
                case 0x63: return make(.delete)
                default: return nil
                }
            }
            return make(.character, Bytes.view(InputKeyboard.keypad)[Int(k - 0x54)])
        default: return nil
        }
    }

    static func repeats(_ k: InputKey) -> Bool {
        switch k {
        case .mute, .playPause, .next, .previous, .microphoneMute, .airplane, .printScreen, .pause, .menu: return false
        default: return true
        }
    }

    public mutating func feed(_ s: InputSignal, now: UInt64) -> InputKeystroke? {
        guard case .key(let u, let down) = s else { return nil }
        if u >= 0x7_00e0 && u <= 0x7_00e7 {
            let m = UInt8(1) << UInt8(u & 7)
            modifiers.bits = down ? modifiers.bits | m : modifiers.bits & ~m
            return nil
        }
        guard down else { if u == held { held = 0 }; return nil }
        switch u {
        case 0x7_0039: capsLock.toggle(); return nil
        case 0x7_0053: numLock.toggle(); return nil
        case 0x7_0047: scrollLock.toggle(); return nil
        default: break
        }
        guard let k = translate(u) else { return nil }
        held = InputKeyboard.repeats(k.key) ? u : 0
        due = now &+ repeatDelay
        return k
    }

    /// The next auto-repeated keystroke, if one is due.
    public mutating func poll(now: UInt64) -> InputKeystroke? {
        guard held != 0, repeatInterval > 0, now >= due, var k = translate(held) else { return nil }
        // After a stall, resume the cadence without a burst.
        due = now - due > repeatInterval ? now &+ repeatInterval : due &+ repeatInterval
        k.repeated = true
        return k
    }

    public mutating func reset() { modifiers = InputModifiers(); held = 0 }
}
