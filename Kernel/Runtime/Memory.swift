#if !RUNTIME_MEMORY_INTRINSICS_HOST_TEST
@_cdecl("memcpy")
#endif
@_optimize(none)
func swiftOSMemcpy(
    _ destination: UnsafeMutableRawPointer?,
    _ source: UnsafeRawPointer?,
    _ count: UInt
) -> UnsafeMutableRawPointer? {
    guard let destination, let source else {
        return destination
    }
    var index: UInt = 0
    while index < count {
        let byte = source.advanced(by: Int(index)).load(as: UInt8.self)
        destination.advanced(by: Int(index)).storeBytes(of: byte, as: UInt8.self)
        index += 1
    }
    return destination
}

#if !RUNTIME_MEMORY_INTRINSICS_HOST_TEST
@_cdecl("memmove")
#endif
@_optimize(none)
func swiftOSMemmove(
    _ destination: UnsafeMutableRawPointer?,
    _ source: UnsafeRawPointer?,
    _ count: UInt
) -> UnsafeMutableRawPointer? {
    guard let destination, let source else {
        return destination
    }
    if UInt(bitPattern: destination) <= UInt(bitPattern: source) {
        return swiftOSMemcpy(destination, source, count)
    }

    var index = count
    while index > 0 {
        index -= 1
        let byte = source.advanced(by: Int(index)).load(as: UInt8.self)
        destination.advanced(by: Int(index)).storeBytes(of: byte, as: UInt8.self)
    }
    return destination
}

#if !RUNTIME_MEMORY_INTRINSICS_HOST_TEST
@_cdecl("memcmp")
#endif
@_optimize(none)
func swiftOSMemcmp(
    _ first: UnsafeRawPointer?,
    _ second: UnsafeRawPointer?,
    _ count: UInt
) -> Int32 {
    guard let first, let second else {
        return 0
    }

    var index: UInt = 0
    while index < count {
        let firstByte = first.advanced(by: Int(index)).load(as: UInt8.self)
        let secondByte = second.advanced(by: Int(index)).load(as: UInt8.self)
        if firstByte != secondByte {
            return Int32(firstByte) - Int32(secondByte)
        }
        index += 1
    }
    return 0
}

#if !RUNTIME_MEMORY_INTRINSICS_HOST_TEST
@_cdecl("memset")
#endif
@_optimize(none)
func swiftOSMemset(
    _ destination: UnsafeMutableRawPointer?,
    _ value: Int32,
    _ count: UInt
) -> UnsafeMutableRawPointer? {
    guard let destination else {
        return nil
    }
    let byte = UInt8(truncatingIfNeeded: value)
    var index: UInt = 0
    while index < count {
        destination.advanced(by: Int(index)).storeBytes(of: byte, as: UInt8.self)
        index += 1
    }
    return destination
}
