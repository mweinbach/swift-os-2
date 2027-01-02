nonisolated(unsafe) var checksRun = 0

func check(_ condition: @autoclosure () -> Bool, _ message: String = "", line: UInt = #line) {
    checksRun += 1
    if !condition() {
        fatalError("check failed at line \(line): \(message)")
    }
}

func withBytes<R>(_ bytes: [UInt8], _ body: (UnsafeRawBufferPointer) -> R) -> R {
    bytes.withUnsafeBytes(body)
}

func withBytes<R>(_ text: String, _ body: (UnsafeRawBufferPointer) -> R) -> R {
    Array(text.utf8).withUnsafeBytes(body)
}

func withMutableBytes<R>(_ bytes: inout [UInt8], _ body: (UnsafeMutableRawBufferPointer) -> R) -> R {
    bytes.withUnsafeMutableBytes(body)
}

func storage<T>(_ count: Int) -> UnsafeMutableBufferPointer<T> {
    UnsafeMutableBufferPointer<T>.allocate(capacity: count)
}

func hexBytes(_ text: String) -> [UInt8] {
    let digits = Array(text.utf8).filter { $0 != 32 }
    return stride(from: 0, to: digits.count, by: 2).map {
        UInt8(String(decoding: digits[$0..<$0 + 2], as: UTF8.self), radix: 16)!
    }
}
