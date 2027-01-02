public enum AudioReachStep: UInt8 {
    case idle, memory, mapping, open, configure, prepare, ready, start, running, stop, close, faulted
}

/// One PCM stream through the audio DSP. Samples pass through a buffer of
/// the engine's own that is registered with the DSP, so the caller's ring
/// may be any memory.
public struct AudioReachEngine<C: MessageChannel, K: DriverClock, D: DeviceDMA>: PCMEngine {
    public static var maxPeriodBytes: Int { 65536 }
    public static func minPeriodBytes(capture: Bool) -> Int { capture ? 6144 : 128 }
    /// Unity gain of the DSP volume stage.
    public static var unityGain: UInt16 { 0x2000 }

    public let link: AudioReachLink<C, K>
    public var dma: D
    public var speakers: AudioReachPort
    public var microphones: AudioReachPort
    let streamTag: UInt64
    /// Longest command sent inline. Longer ones travel in shared memory.
    public var inlineLimit = 4096
    /// How long a partial last period waits before it is played out.
    public var tailMilliseconds: UInt64 = 60

    public private(set) var step = AudioReachStep.idle
    /// Raw DSP status behind the last failure.
    public private(set) var lastError: UInt32 = 0
    public private(set) var periods = 0
    public private(set) var completed: UInt64 = 0
    public private(set) var underruns = 0
    public private(set) var errors = 0
    public private(set) var gain: UInt16 = 0x2000

    var memory: DMABuffer?
    var handle: UInt32 = 0
    var base: UInt64 = 0
    var client = Bytes.emptyMutable
    var capture = false
    var period = 0
    var slot = 0
    var sample = 2
    var widen = false
    var front: AudioReachFormat, back: AudioReachFormat
    var port: UInt32 = 0
    var claimed = false
    var opened = 0
    var started = 0
    var running = false
    var tracked = false
    var committed: UInt64 = 0
    var queued: UInt64 = 0
    var done: UInt64 = 0
    var reported: UInt64 = 0
    var idleSince: UInt64 = 0

    /// `streamID` is the first IOMMU stream of the DSP's audio node; the DSP
    /// expects its low four bits above the 32-bit buffer address.
    public init(link: AudioReachLink<C, K>, dma: D, streamID: UInt32 = 0x1001,
                speakers: AudioReachPort = .speakers(), microphones: AudioReachPort = .microphones) {
        self.link = link; self.dma = dma; self.speakers = speakers; self.microphones = microphones
        streamTag = UInt64(streamID & 0xf) << 32
        front = AudioReachFormat(AudioFormat(sampleRate: 48000, channels: 2, bitsPerSample: 16)!)
        back = front
    }

    // MARK: Memory

    /// Device memory one stream of this shape needs.
    public static func memoryBytes(ringBytes: Int) -> Int { 4096 + Bytes.alignUp(max(0, min(ringBytes, 1 << 24)), 4096) }

    mutating func reserve(_ bytes: Int) -> DriverStatus {
        let need = Self.memoryBytes(ringBytes: bytes)
        if let m = memory, m.cpu.count >= need, handle != 0 { return .success }
        var s = releaseMemory()
        guard s == .success else { return s }
        step = .memory
        guard let m = dma.allocate(bytes: need, alignment: 4096) else { return .exhausted }
        guard m.cpu.count >= need, m.device & 0xfff == 0, m.device <= (1 << 32) - UInt64(need) else {
            dma.free(m); return .invalidArgument
        }
        step = .mapping
        guard let h = link.map(address: m.device | streamTag, bytes: need) else {
            s = note(link.lastStatus == 0 ? .fault : link.failure)
            dma.free(m)
            return s
        }
        memory = m; handle = h; base = m.device | streamTag
        return .success
    }

    mutating func releaseMemory() -> DriverStatus {
        guard let m = memory else { return .success }
        if handle != 0 {
            let s = link.unmap(handle)
            // The DSP may still reach the buffer, so it stays allocated.
            guard s == .success else { return note(s) }
            handle = 0
        }
        dma.free(m)
        memory = nil
        return .success
    }

    mutating func note(_ s: DriverStatus) -> DriverStatus {
        if s != .success { lastError = link.lastStatus }
        return s
    }

    func region(_ i: Int) -> DMABuffer? { memory?.slice(4096 + i * slot, slot) }
    func address(_ i: Int) -> UInt64 { base + UInt64(4096 + i * slot) }

    // MARK: Graph

    var first: AudioReachGraph.Part { capture ? .captureStream : .playbackDevice }
    var second: AudioReachGraph.Part { capture ? .captureDevice : .playbackStream }

    mutating func open(_ p: AudioReachGraph.Part) -> DriverStatus {
        guard let m = memory, let cmd = m.slice(0, 4096) else { return .notReady }
        guard let n = AudioReachGraph.encode(p, into: cmd.cpu) else { return .exhausted }
        var s = DriverStatus.exhausted
        if n + 40 <= inlineLimit {
            s = link.command(0x0100_1000, Bytes.frozen(cmd.cpu, n))
            if s == .success || !link.unsent { return note(s) }
            inlineLimit = min(inlineLimit, n + 39)
        }
        dma.syncForDevice(cmd)
        return note(link.command(0x0100_1000, shared: base, handle: handle, bytes: n))
    }

    mutating func setUp(_ p: AudioReachGraph.Part) -> DriverStatus {
        let device = p == .playbackDevice || p == .captureDevice
        let f = device ? back : front, hw = capture ? microphones : speakers
        step = .configure
        var i = 0
        while i < AudioReachGraph.count(p) {
            let k = AudioReachGraph.kind(p, i)
            if k == .logger {
                let s = note(link.command(0x0100_1006, AudioReachGraph.word(AudioReachGraph.base(p) + UInt32(i), 0x0800_1026, 1, into: link.scratch)))
                guard s == .success else { return s }
            }
            if k != .write {
                guard let b = AudioReachGraph.configure(p, i, f, port: hw, into: link.scratch) else { return .exhausted }
                if b.count > 0 {
                    let s = note(link.command(0x0100_1006, b))
                    guard s == .success else { return s }
                }
            }
            i += 1
        }
        if p == .playbackStream {
            guard let b = AudioReachGraph.configure(p, 0, f, port: hw, into: link.scratch) else { return .exhausted }
            let s = note(link.command(0x0100_1006, from: port, to: AudioReachGraph.endpoint(capture: false), b))
            guard s == .success else { return s }
        }
        step = .prepare
        return note(link.step(.prepare, AudioReachGraph.id(p)))
    }

    mutating func build() -> DriverStatus {
        step = .open
        port = link.allocatePort()
        var s = open(AudioReachGraph.upstream(capture: capture))
        if s == .success { opened = 1; s = open(AudioReachGraph.downstream(capture: capture)) }
        if s == .success { opened = 2; s = setUp(first) }
        if s == .success { s = setUp(second) }
        if s == .success { step = .ready } else { abandon() }
        return s
    }

    /// Tears down after a failure and keeps the failing step on record.
    mutating func abandon() {
        let at = step, code = lastError
        _ = tearDown()
        step = at; lastError = code
    }

    mutating func tearDown() -> DriverStatus {
        var result = DriverStatus.success
        running = false
        while started > 0 {
            step = .stop
            let p = capture ? (started == 2 ? second : first) : (started == 2 ? first : second)
            let s = note(link.step(.stop, AudioReachGraph.id(p)))
            if result == .success { result = s }
            started -= 1
        }
        while opened > 0 {
            step = .close
            let p = opened == 2 ? AudioReachGraph.downstream(capture: capture) : AudioReachGraph.upstream(capture: capture)
            let s = note(link.step(.close, AudioReachGraph.id(p)))
            if result == .success { result = s }
            opened -= 1
        }
        if port != 0 { link.forget(port: port); port = 0 }
        return result
    }

    /// Closes the graph and returns its memory.
    @discardableResult
    public mutating func release() -> DriverStatus {
        var s = tearDown()
        if claimed { link.unclaim(capture: capture); claimed = false }
        client = Bytes.emptyMutable
        periods = 0
        let m = releaseMemory()
        if s == .success { s = m }
        if s == .success { step = .idle }
        return s
    }

    // MARK: PCMEngine

    public func periodFrames(_ f: AudioFormat, capture: Bool) -> Int {
        let frame = max(1, f.frameBytes)
        let scale = !capture && f.channels == 2 && speakers.channels == 4 ? 2 : 1
        var frames = max(1, f.frames(milliseconds: 10))
        let least = Self.minPeriodBytes(capture: capture)
        if frames * frame < least { frames = (least + frame - 1) / frame }
        return min(frames, Self.maxPeriodBytes / (frame * scale))
    }

    public mutating func prepare(_ f: AudioFormat, capture c: Bool, ring: DMABuffer, period p: Int) -> DriverStatus {
        guard !running else { return .busy }
        let frame = f.frameBytes
        guard f.bitsPerSample != 32, f.channels >= 2, f.channels <= (c ? 4 : 8), f.channels != 7,
              f.sampleRate >= 8000, f.sampleRate <= (c ? 48000 : 192_000) else { return .unsupported }
        let hw = c ? microphones : speakers
        let wide = !c && f.channels == 2 && hw.channels == 4
        guard p >= Self.minPeriodBytes(capture: c), p <= Self.maxPeriodBytes,
              p % frame == 0, ring.cpu.count % p == 0 else { return .invalidArgument }
        let size = wide ? p * 2 : p
        guard size <= Self.maxPeriodBytes else { return .invalidArgument }
        let n = ring.cpu.count / p
        guard n >= 2, n <= 8 else { return .invalidArgument }
        guard let dev = AudioFormat(sampleRate: hw.rate, channels: hw.channels == 0 ? f.channels : hw.channels,
                                    bitsPerSample: f.bitsPerSample) else { return .invalidArgument }
        let b = AudioReachFormat(dev, map: hw.map)
        // Matching layouts pass straight through the converters.
        let a = AudioReachFormat(wide ? AudioFormat(sampleRate: f.sampleRate, channels: 4, bitsPerSample: f.bitsPerSample)! : f,
                                 map: wide || f.channels == dev.channels ? b.map : 0)
        guard a.isValid, b.isValid else { return .unsupported }

        let old = tearDown()
        periods = 0
        if claimed && (capture != c || old != .success) { link.unclaim(capture: capture); claimed = false }
        guard old == .success else { return old }
        var s: DriverStatus
        if !claimed {
            guard link.claim(capture: c) else { return .busy }
            claimed = true
        }
        capture = c; front = a; back = b; widen = wide
        sample = f.bitsPerSample == 16 ? 2 : 4
        s = reserve(n * size)
        if s == .success { s = build() }
        guard s == .success else { link.unclaim(capture: c); claimed = false; return s }
        client = ring.cpu; period = p; slot = size; periods = n
        tracked = false; committed = 0
        rewind()
        return .success
    }

    mutating func rewind() { queued = 0; done = 0; reported = 0 }

    mutating func run(_ p: AudioReachGraph.Part) -> DriverStatus {
        let s = note(link.step(.start, AudioReachGraph.id(p)))
        if s == .success { started += 1 }
        return s
    }

    public mutating func trigger(_ on: Bool) -> DriverStatus {
        guard periods > 0 else { return on ? .notReady : .success }
        if !on {
            guard opened > 0 else { return .success }
            let s = tearDown()
            rewind(); committed = 0
            if s == .success { step = .idle }
            return s
        }
        if running { return .success }
        var s = DriverStatus.success
        if started > 0 { _ = tearDown() }
        // A stopped graph is rebuilt, which drops whatever it still held.
        if opened < 2 { s = build() }
        guard s == .success else { return s }
        rewind()
        step = .start
        if capture {
            s = run(first)
            if s == .success { running = true; fill(); s = run(second) }
        } else {
            s = run(second)
            if s == .success { s = run(first) }
            if s == .success { s = sendGain() }
            if s == .success { running = true; idleSince = link.now(); fill() }
        }
        guard s == .success else { abandon(); rewind(); return s }
        step = .running
        return .success
    }

    mutating func sendGain() -> DriverStatus {
        note(link.command(0x0100_1006, AudioReachGraph.word(0x6004, 0x0800_1035, UInt32(gain), into: link.scratch)))
    }

    /// DSP volume in Q13, capped at unity.
    @discardableResult
    public mutating func setGain(q13 g: UInt16) -> DriverStatus {
        gain = min(g, Self.unityGain)
        return running && !capture ? sendGain() : .success
    }

    public mutating func commit(_ bytes: UInt64) {
        tracked = true
        guard bytes != committed else { return }
        if committed <= queued { idleSince = link.now() }
        committed = bytes
        if running { poll() }
    }

    public mutating func position() -> Int {
        guard periods > 0 else { return 0 }
        poll()
        // The ring cannot tell a full lap from standing still.
        let lap = UInt64(periods)
        reported = min(done, reported + lap - 1)
        return Int(reported % lap) * period
    }

    // MARK: Data

    /// Collects finished periods and hands the DSP new ones.
    public mutating func poll() {
        guard running else { return }
        link.poll()
        while let c = link.completion(port: port) {
            let i = Int(done % UInt64(periods))
            guard done < queued, c.capture == capture, c.tag == UInt32(done & 0x7fff_ffff) else { errors += 1; continue }
            if c.address == 0 && c.status != 0 {
                // Refused outright; queueing more would only repeat it.
                lastError = c.status; errors += 1
                step = .faulted; running = false
                return
            }
            guard c.address == address(i) else { errors += 1; lastError = 0xffff_fffe; step = .faulted; running = false; return }
            if c.status != 0 { errors += 1; lastError = c.status }
            if capture { collect(i, c) }
            done += 1; completed += 1
            if done == queued { idleSince = link.now() }
        }
        fill()
    }

    mutating func collect(_ i: Int, _ c: AudioReachCompletion) {
        guard let r = region(i) else { return }
        let out = Bytes.part(client, i * period, period)
        var n = Int(c.bytes)
        if c.status != 0 || n > slot { if c.status == 0 { errors += 1 }; n = 0 }
        if n > 0 {
            dma.syncForCPU(r)
            _ = Bytes.move(Bytes.part(Bytes.frozen(r.cpu), 0, n), into: out)
        }
        if n < period { Bytes.zero(Bytes.part(out, n, period - n)) }
    }

    func load(_ i: Int, valid: Int) {
        guard let r = region(i) else { return }
        let src = Bytes.part(Bytes.frozen(client), i * period, valid)
        var used = valid
        if widen {
            // Left, left, right, right.
            var o = 0
            if sample == 2 {
                while o + 4 <= valid {
                    let l = UInt32(Bytes.r16(src, o)), rt = UInt32(Bytes.r16(src, o + 2))
                    Bytes.w32(l | l << 16, r.cpu, o * 2); Bytes.w32(rt | rt << 16, r.cpu, o * 2 + 4)
                    o += 4
                }
            } else {
                while o + 8 <= valid {
                    let l = Bytes.r32(src, o), rt = Bytes.r32(src, o + 4)
                    Bytes.w32(l, r.cpu, o * 2); Bytes.w32(l, r.cpu, o * 2 + 4)
                    Bytes.w32(rt, r.cpu, o * 2 + 8); Bytes.w32(rt, r.cpu, o * 2 + 12)
                    o += 8
                }
            }
            used = valid * 2
        } else {
            _ = Bytes.move(src, into: r.cpu)
        }
        if used < slot { Bytes.zero(Bytes.part(r.cpu, used, slot - used)) }
    }

    mutating func fill() {
        let size = UInt64(period)
        while queued - done < UInt64(periods) {
            let i = Int(queued % UInt64(periods))
            guard let r = region(i) else { return }
            var tail = false
            if !capture {
                var valid = period
                if tracked {
                    let at = queued * size
                    let have = committed > at ? committed - at : 0
                    if have < size {
                        guard have > 0, queued == done, link.now() &- idleSince >= link.ticksPerSecond / 1000 * min(tailMilliseconds, 10_000)
                        else { return }
                        valid = Int(have); tail = true
                    }
                }
                load(i, valid: valid)
            }
            dma.syncForDevice(r)
            let s = link.queue(port: port, endpoint: AudioReachGraph.endpoint(capture: capture), handle: handle,
                               address: address(i), bytes: UInt32(slot), capture: capture, tag: UInt32(queued & 0x7fff_ffff))
            guard s == .success else {
                if s != .busy { errors += 1; step = .faulted; running = false }
                return
            }
            if tail { underruns += 1 }
            queued += 1
        }
    }
}
