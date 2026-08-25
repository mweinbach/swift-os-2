@main
struct RuntimeMemoryIntrinsicTests {
    static func main() {
        copiesAndMovesBytes()
        fillsBytesWithTheLowEightBits()
        comparesEqualRangesAndEmptyRanges()
        comparesUnsignedBytesInLexicographicOrder()
        respectsTheRequestedComparisonLength()
        print("runtime memory intrinsic host tests: 5 groups passed")
    }

    private static func copiesAndMovesBytes() {
        var destination = [UInt8](repeating: 0, count: 4)
        let source: [UInt8] = [1, 2, 3, 4]
        destination.withUnsafeMutableBytes { destinationBytes in
            source.withUnsafeBytes { sourceBytes in
                expect(
                    swiftOSMemcpy(
                        destinationBytes.baseAddress,
                        sourceBytes.baseAddress,
                        UInt(sourceBytes.count)
                    ) == destinationBytes.baseAddress,
                    "memcpy did not return its destination"
                )
            }
        }
        expect(destination == source, "memcpy did not preserve every byte")

        var overlap: [UInt8] = [0, 1, 2, 3, 4]
        overlap.withUnsafeMutableBytes { bytes in
            let base = bytes.baseAddress!
            expect(
                swiftOSMemmove(base.advanced(by: 1), base, 4)
                    == base.advanced(by: 1),
                "memmove did not return its overlapping destination"
            )
        }
        expect(overlap == [0, 0, 1, 2, 3], "memmove lost backwards overlap")

        overlap.withUnsafeMutableBytes { bytes in
            let base = bytes.baseAddress!
            _ = swiftOSMemmove(base, base.advanced(by: 1), 4)
        }
        expect(overlap == [0, 1, 2, 3, 3], "memmove lost forwards overlap")
    }

    private static func fillsBytesWithTheLowEightBits() {
        var bytes = [UInt8](repeating: 0, count: 4)
        bytes.withUnsafeMutableBytes { buffer in
            expect(
                swiftOSMemset(buffer.baseAddress, 0x1a5, UInt(buffer.count))
                    == buffer.baseAddress,
                "memset did not return its destination"
            )
        }
        expect(bytes == [0xa5, 0xa5, 0xa5, 0xa5], "memset did not truncate")
        expect(swiftOSMemset(nil, 0, 0) == nil, "empty memset rejected nil")
    }

    private static func comparesEqualRangesAndEmptyRanges() {
        expect(swiftOSMemcmp(nil, nil, 0) == 0, "empty nil comparison")
        expect(compare([0, 0x80, 0xff], [0, 0x80, 0xff]) == 0, "equal bytes")
    }

    private static func comparesUnsignedBytesInLexicographicOrder() {
        expect(compare([0x80], [0x7f]) == 1, "high-bit byte became signed")
        expect(compare([0x7f], [0x80]) == -1, "high-bit reverse ordering")
        expect(compare([0], [0xff]) == -255, "unsigned minimum difference")
        expect(compare([0xff], [0]) == 255, "unsigned maximum difference")
        expect(compare([1, 2, 8], [1, 2, 5]) == 3, "last differing byte")
        expect(compare([5, 0], [2, 0xff]) == 3, "first differing byte")
    }

    private static func respectsTheRequestedComparisonLength() {
        let first: [UInt8] = [1, 2, 0]
        let second: [UInt8] = [1, 2, 0xff]
        expect(compare(first, second, count: 0) == 0, "zero byte prefix")
        expect(compare(first, second, count: 2) == 0, "equal prefix")
        expect(compare(first, second, count: 3) == -255, "full range")
    }

    private static func compare(
        _ first: [UInt8],
        _ second: [UInt8],
        count: UInt? = nil
    ) -> Int32 {
        first.withUnsafeBytes { firstBytes in
            second.withUnsafeBytes { secondBytes in
                swiftOSMemcmp(
                    firstBytes.baseAddress,
                    secondBytes.baseAddress,
                    count ?? UInt(firstBytes.count)
                )
            }
        }
    }

    private static func expect(
        _ condition: @autoclosure () -> Bool,
        _ message: StaticString
    ) {
        if !condition() {
            fatalError("runtime memory intrinsic test failed: \(message)")
        }
    }
}
