struct AArch64NetworkBootClock: NetworkBootClock {
    @inline(__always)
    mutating func counterValue() -> UInt64 {
        AArch64.counterValue
    }

    @inline(__always)
    mutating func spinWaitHint() {
        AArch64.spinHint()
    }
}
