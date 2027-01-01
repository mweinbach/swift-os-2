/// Checks the reports of the `swiftos_user_init` workload in Userland.
struct BringUpUserThread {
    static var reportCall: UInt64 { 1 }
    static var featureCall: UInt64 { 2 }
    static var interval: UInt64 { 0x4_0000 }
    static var wantedReports: UInt64 { 3 }
    static var wantedTicks: UInt64 { 5 }

    let id: UInt64
    var reports: UInt64 = 0
    var ticks: UInt64 = 0
    var calls: UInt64 = 0
    var iterations: UInt64 = 0
    var checksum: UInt64
    var rejected = false
    var timedOut = false
    var faultESR: UInt64 = 0
    var faultPC: UInt64 = 0
    var faultAddress: UInt64 = 0
    var faulted = false

    init(id: UInt64) {
        self.id = id
        checksum = id ^ 0x5357_4946_544f_5300
    }

    var finished: Bool { rejected || (reports >= Self.wantedReports && ticks >= Self.wantedTicks) }
    var passed: Bool { finished && !rejected && !timedOut && !faulted }

    /// Handles one system call and returns its result.
    mutating func call(_ number: UInt64, _ a: UInt64, _ b: UInt64, _ c: UInt64) -> UInt64 {
        calls += 1
        if number == Self.featureCall { return 0 }
        guard number == Self.reportCall, a == id, b == reports + 1 else { rejected = true; return UInt64.max }
        var i: UInt64 = 0
        while i < Self.interval {
            iterations &+= 1
            checksum = (checksum &* 6_364_136_223_846_793_005) &+ iterations &+ (id &* 1_442_695_040_888_963_407)
            i += 1
        }
        guard c == checksum else { rejected = true; return UInt64.max }
        reports = b
        return 0
    }
}
