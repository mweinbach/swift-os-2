/// An `ImageSignalProcessor` assembled from two separate halves: `capture`
/// is hardware that writes raw Bayer frames, and `processor` turns them
/// into output frames on the CPU. Processing runs inside `dequeue`.
public struct ISPCamera<Raw: CameraRawCapture, D: DeviceDMA>: ImageSignalProcessor {
    public var capture: Raw
    public var processor: ISPProcessor
    public var dma: D
    public private(set) var status = DriverStatus.success
    public private(set) var processed: UInt64 = 0
    let count: Int
    var raw = [8 of DMABuffer?](repeating: nil)
    var slots = [16 of DMABuffer?](repeating: nil)
    var order = [16 of UInt8](repeating: 0)
    var head = 0, queued = 0
    var running = false, configured = false

    /// Output slots are numbered 0-15. `rawBuffers` frames of capture memory come from `dma`; `arena` holds
    /// the processor's scratch rows.
    public init?(capture: Raw, dma: D, arena: inout StorageArena, maxWidth: Int = 4096, rawBuffers: Int = 4) {
        guard rawBuffers >= 2, rawBuffers <= 8, let p = ISPProcessor(arena: &arena, maxWidth: maxWidth) else { return nil }
        self.capture = capture; self.dma = dma; processor = p; count = rawBuffers
    }

    mutating func result(_ s: DriverStatus) -> DriverStatus { status = s; return s }

    public mutating func configure(input: SensorMode, order: BayerOrder, output: ImageLayout) -> DriverStatus {
        guard !running else { return .busy }
        configured = false
        var s = capture.configure(input, order: order)
        guard s == .success else { return result(s) }
        guard let l = capture.layout else { return result(.fault) }
        s = processor.configure(input: l, output: output)
        guard s == .success else { return result(s) }
        var i = 0
        while i < count {
            // Buffers that still fit are kept for allocators that cannot reuse.
            if let b = raw[i], b.length < UInt64(capture.bufferBytes) { dma.free(b); raw[i] = nil }
            if raw[i] == nil { raw[i] = dma.allocate(bytes: capture.bufferBytes, alignment: 4096) }
            guard raw[i] != nil else { release(); return result(.exhausted) }
            i += 1
        }
        configured = true
        return result(.success)
    }

    /// Frees the capture buffers.
    public mutating func release() {
        guard !running else { return }
        var i = 0
        while i < count { if let b = raw[i] { dma.free(b); raw[i] = nil }; i += 1 }
        configured = false
    }

    public mutating func apply(_ s: ISPSettings) -> DriverStatus { result(processor.apply(s)) }

    public mutating func enqueue(slot: Int, _ b: DMABuffer) -> DriverStatus {
        guard configured, let o = processor.output else { return .notReady }
        guard slot >= 0, slot < 16, slots[slot] == nil, b.length >= o.bytes else { return .invalidArgument }
        slots[slot] = b
        order[(head + queued) & 15] = UInt8(slot); queued += 1
        return .success
    }

    public mutating func start() -> DriverStatus {
        guard configured else { return .notReady }
        guard !running else { return .success }
        var i = 0, s = DriverStatus.success
        while i < count && s == .success { if let b = raw[i] { s = capture.enqueue(slot: i, b) }; i += 1 }
        if s == .success { s = capture.start() }
        if s != .success { _ = capture.stop(); return result(s) }
        running = true
        return result(.success)
    }

    public mutating func stop() -> DriverStatus {
        let s = capture.stop()
        guard s == .success else { return result(s) }
        running = false
        while queued > 0 { _ = take() }
        return result(.success)
    }

    mutating func take() -> (Int, DMABuffer?) {
        let slot = Int(order[head]), b = slots[slot]
        slots[slot] = nil; head = (head + 1) & 15; queued -= 1
        return (slot, b)
    }

    /// Keeps capture fed between frames.
    public mutating func poll() { if running { capture.poll() } }

    public mutating func dequeue() -> CapturedFrame? {
        guard running, queued > 0, var f = capture.dequeue() else { return nil }
        // Process only the newest frame.
        var skipped = 0
        while skipped < count, let next = capture.dequeue() { _ = capture.enqueue(slot: f.slot, f.buffer); f = next; skipped += 1 }
        let (slot, b) = take()
        var stats: ImageStatistics?
        if let b = b {
            // Processing can outlast a frame, so keep capture fed meanwhile.
            let p = processor
            stats = p.process(Bytes.frozen(f.buffer.cpu), into: b.cpu) { capture.poll() }
        }
        let s = capture.enqueue(slot: f.slot, f.buffer)
        if s != .success { status = s }
        guard let st = stats else { status = .fault; return nil }
        processed += 1
        return CapturedFrame(slot: slot, sequence: f.sequence, timestamp: f.timestamp, statistics: st)
    }
}
