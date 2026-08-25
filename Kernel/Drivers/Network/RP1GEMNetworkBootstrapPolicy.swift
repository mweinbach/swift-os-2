enum RP1GEMNetworkBootstrapObservation: UInt8, Equatable {
    case waiting
    case configured
    case timedOut
    case inactive
}

/// Owns the bounded observation window after the physical GEM link exists.
/// DHCP itself remains in the ordinary cooperative network service, so a
/// missing lease never monopolizes the CPU that also advances USB and SD.
struct RP1GEMNetworkBootstrapPolicy {
    private let startedAtTicks: UInt64
    private let timeoutTicks: UInt64
    private(set) var isActive = true

    init?(startedAtTicks: UInt64, timeoutTicks: UInt64) {
        guard timeoutTicks > 0 else { return nil }
        self.startedAtTicks = startedAtTicks
        self.timeoutTicks = timeoutTicks
    }

    mutating func observe(
        nowTicks: UInt64,
        isConfigured: Bool
    ) -> RP1GEMNetworkBootstrapObservation {
        guard isActive else { return .inactive }
        if isConfigured {
            isActive = false
            return .configured
        }
        guard nowTicks &- startedAtTicks < timeoutTicks else {
            isActive = false
            return .timedOut
        }
        return .waiting
    }
}
