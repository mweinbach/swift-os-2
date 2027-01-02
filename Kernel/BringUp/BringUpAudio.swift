import SwiftOSDriverCore
import SwiftOSFirmware

typealias CoreAudioLink = AudioReachLink<CoreDSPChannel, BringUpDriverClock>
typealias CoreSoundCard = LPASSCard<BringUpRegisters, CoreDSPChannel, BringUpDriverClock, CoreResources>
typealias CoreSoundEngine = AudioReachEngine<CoreDSPChannel, BringUpDriverClock, CoreDMA>
typealias CoreSoundStream = PCMStream<CoreSoundEngine, CoreSoundCard>

extension BringUpDrivers {
    /// One side of the speaker wiring: bus, macro, and first amplifier.
    func speakerSide(after: Int) -> (bus: Int, macro: Int, amp: Int)? {
        let t = tree
        var at = after
        while let b = t.find("qcom,soundwire-v3.1.0", after: at) {
            at = b
            guard let m = t.reference(b, "clocks"), t.isCompatible(m, "qcom,glymur-lpass-wsa-macro") else { continue }
            var amp: Int?
            t.forEachChild(b) { c in if amp == nil && t.isCompatible(c, "sdw20217020400") { amp = c } }
            if let amp { return (b, m, amp) }
        }
        return nil
    }

    func describe(_ c: CoreSoundCard, _ s: DriverStatus) {
        let va = c.microphones
        report("AUDIO") { w in
            w.kv("status", s.label); w.kv("step", Int(c.step.rawValue)); w.kv("side", c.failedSide)
            w.kv("va", hex: UInt64(va.version))
            if s != .success {
                w.kv("op", hex: UInt64(c.link.lastOpcode)); w.kv("dsp", hex: UInt64(c.link.lastStatus))
                w.kv("clock", Int(c.clocks.lastClock)); w.kv("clock-err", hex: UInt64(c.clocks.lastError))
                w.kv("va-err", hex: UInt64(va.lastError))
            }
        }
        var i = 0
        while let b = c.bus(i) {
            let m = b.controller, macro = c.macro(i)
            var a = c.amplifier(i * 2)
            let temp = a?.readTemperature(), amp = a
            report("SOUNDWIRE") { w in
                w.kv("bus", i); w.kv("version", hex: UInt64(m.version)); w.kv("devices", b.deviceCount)
                w.kv("step", Int(b.step.rawValue)); w.kv("err", hex: UInt64(b.lastError | m.lastError))
                if let macro, s != .success { w.kv("macro", Int(macro.step.rawValue)); w.kv("macro-err", hex: UInt64(macro.lastError)) }
                if let amp { w.kv("amp", Int(amp.step.rawValue)); w.kv("variant", Int(amp.variant)) }
                if let temp { w.text(" temp="); w.signed(Int64(temp / 1000)); w.byte(67) }
            }
            i += 1
        }
    }

    func startAudio() -> Bool {
        let t = tree
        guard t.find("qcom,glymur-sndcard") != nil, let lpi = t.find("qcom,glymur-lpass-lpi-pinctrl"),
              let va = t.find("qcom,glymur-lpass-va-macro"), let gpr = t.find("qcom,gpr"),
              let dais = t.find("qcom,q6apm-dais"), let left = speakerSide(after: -1),
              let p = registers(lpi), let v = registers(va), let lm = registers(left.macro), let lb = registers(left.bus) else {
            return failed("AUDIO", "find", .unsupported)
        }
        var wiring = LPASSCardWiring()
        wiring.microphoneClock = t.resourceClock(va, named: "mclk")?.id ?? wiring.microphoneClock
        wiring.microphoneRate = t.cell(va, "qcom,dmic-sample-rate") ?? wiring.microphoneRate
        wiring.leftClock = t.resourceClock(left.macro, named: "mclk")?.id ?? wiring.leftClock
        wiring.leftReset = t.resourceGPIO(left.amp, named: "reset")?.ref.id ?? wiring.leftReset
        var blocks = LPASSCardBlocks(pins: p, microphones: v, leftMacro: lm, leftBus: lb)
        if let right = speakerSide(after: left.bus), let rm = registers(right.macro), let rb = registers(right.bus) {
            blocks.rightMacro = rm; blocks.rightBus = rb
            wiring.rightClock = t.resourceClock(right.macro, named: "mclk")?.id ?? wiring.rightClock
            wiring.rightReset = t.resourceGPIO(right.amp, named: "reset")?.ref.id ?? wiring.rightReset
        }

        guard let k = dsp(.audio) else { return false }
        let size = Int(min(max(t.cell(gpr, "qcom,intents") ?? 512, 512), 4096))
        let slots = Int(min(max(t.cell(gpr, "qcom,intents", 1) ?? 20, 4), 32))
        guard let ch = channel(k, AudioReach<CoreDSPChannel, BringUpDriverClock>.channelName, slots: slots, size: size) else {
            return failed("AUDIO", "channel", .timedOut)
        }
        let domain = UInt8(truncatingIfNeeded: t.cell(gpr, "qcom,domain") ?? 2)
        let board = resources(left.amp)
        guard let link = withArena({ CoreAudioLink(channel: ch, clock: clock, domain: domain, arena: &$0) }),
              let card = withArena({ CoreSoundCard(link: link, clock: clock, blocks: blocks, board: board, wiring: wiring, arena: &$0) })
        else { return failed("AUDIO", "setup", .invalidArgument) }
        if d.pointee.tracing { card.trace { s, v in BringUpDrivers.current?.mark("AUDIO", "step", UInt64(s) << 8 | v) } }
        let s = card.start()
        describe(card, s)
        guard s == .success else { return false }
        defer { card.stop() }

        let mem = dma(dais, aperture: MMIORange(base: 0x1000_0000, length: 0x1000_0000), budget: 4 << 20, mappings: 16)
        guard mem.isUsable, let f = AudioFormat(sampleRate: 48000, channels: 2, bitsPerSample: 16) else { return false }
        let engine = CoreSoundEngine(link: link, dma: mem, streamID: t.cell(dais, "iommus", 1) ?? 0x1001, speakers: card.speakerPort)
        return checkSound(engine, card, f)
    }

    func describe(_ what: StaticString, _ s: CoreSoundStream, _ st: DriverStatus, _ more: (inout TextWriter) -> Void) {
        let e = s.engine
        report("AUDIO") { w in
            w.byte(32); w.text(what); w.kv("status", st.label); w.kv("step", Int(e.step.rawValue))
            w.kv("done", e.completed)
            if e.lastError != 0 { w.kv("err", hex: UInt64(e.lastError)) }
            if e.underruns > 0 { w.kv("underruns", e.underruns) }
            if e.errors > 0 { w.kv("errors", e.errors) }
            more(&w)
        }
    }

    /// Records the room, then plays a 1 kHz tone and looks for it in the
    /// recording. Only levels are kept.
    func checkSound(_ e: CoreSoundEngine, _ card: CoreSoundCard, _ f: AudioFormat) -> Bool {
        let frames = 36000
        let tone = bytes(frames * 4), buf = bytes(8192)
        guard tone.count == frames * 4, buf.count == 8192 else { return false }
        var i = 0
        while i < frames {
            let fade = min(min(i, frames - i), 960)
            let v = UInt16(bitPattern: Int16(AudioMeter.wave(i) * 500 * fade / 960))
            Bytes.w16(v, tone, i * 4); Bytes.w16(v, tone, i * 4 + 2)
            i += 1
        }

        var mic = CoreSoundStream(engine: e, codec: card, buffer: DMABuffer(cpu: bytes(49152), physical: 0))
        var out = CoreSoundStream(engine: e, codec: card, buffer: DMABuffer(cpu: bytes(32768), physical: 0))
        _ = out.setVolume(percent: 80)
        var sent = 0
        func fill() { sent += out.write(Bytes.rest(Bytes.frozen(tone), from: sent)) }

        mark("AUDIO", "record")
        var heard = mic.configure(f, capture: true)
        var played = out.configure(f, capture: false)
        if heard == .success { heard = mic.start() }

        /// Fills `m` from the microphones and keeps the tone flowing.
        func measure(_ count: Int, _ m: inout AudioMeter) {
            guard heard == .success else { return }
            let ok = wait(ms: 2000) {
                card.poll()
                if out.running { out.engine.poll(); fill() }
                let n = mic.read(into: Bytes.part(buf, 0, min(buf.count, (count - m.frames) * 4)))
                m.add(Bytes.frozen(buf, n))
                return m.frames >= count || mic.engine.step == .faulted
            }
            if !ok { heard = .timedOut } else if mic.engine.step == .faulted || mic.engine.errors > 0 { heard = .fault }
        }

        // Digital microphones thump when their clock starts.
        var settling = AudioMeter(), room = AudioMeter(), during = AudioMeter(), lag = AudioMeter()
        measure(24000, &settling)
        measure(24000, &room)
        describe("record", mic, heard) { w in
            w.kv("bytes", mic.ring.map { Int($0.client) } ?? 0); w.kv("settle", settling.peak)
            room.write(&w)
        }

        mark("AUDIO", "play")
        if played == .success { fill(); played = out.start() }
        if played == .success {
            measure(4800, &lag)
            measure(24000, &during)
            let ok = wait(ms: 2000) {
                card.poll(); out.engine.poll(); fill()
                if mic.running { _ = mic.read(into: buf) }
                return (sent == tone.count && (out.ring?.filled ?? 0) == 0) || out.engine.step == .faulted
            }
            if !ok { played = .timedOut } else if out.engine.step == .faulted { played = .fault }
        }
        let n = sent, both = heard == .success && !during.isEmpty
        describe("play", out, played) { w in
            w.kv("bytes", n)
            if both { during.write(&w) }
        }
        Bytes.wipe(buf)
        _ = out.stop(); _ = out.engine.release()
        _ = mic.stop(); _ = mic.engine.release()
        return played == .success && heard == .success
    }
}
