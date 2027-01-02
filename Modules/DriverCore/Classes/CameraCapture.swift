public struct CameraRawFrame {
    public var slot: Int
    public var sequence: UInt64
    public var timestamp: UInt64
    public var buffer: DMABuffer
    public init(slot: Int, sequence: UInt64, timestamp: UInt64, buffer: DMABuffer) {
        self.slot = slot; self.sequence = sequence; self.timestamp = timestamp; self.buffer = buffer
    }
}

/// Hardware that receives a CSI-2 stream and writes untouched Bayer frames
/// to memory. Processing happens separately, in an `ImageSignalProcessor`.
public protocol CameraRawCapture {
    /// The layout of captured frames once configured.
    var layout: ImageLayout? { get }
    /// Bytes each buffer must hold; hardware may write past the last row.
    var bufferBytes: Int { get }
    mutating func configure(_ mode: SensorMode, order: BayerOrder) -> DriverStatus
    mutating func enqueue(slot: Int, _ b: DMABuffer) -> DriverStatus
    /// Services the hardware. Returns the number of frames ready.
    @discardableResult mutating func poll() -> Int
    /// A finished frame, already visible to the CPU.
    mutating func dequeue() -> CameraRawFrame?
    mutating func start() -> DriverStatus
    /// On success the hardware no longer touches any buffer.
    mutating func stop() -> DriverStatus
}

public extension CameraRawCapture {
    var bufferBytes: Int { Int(layout?.bytes ?? 0) }
}
