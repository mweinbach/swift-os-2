@main
struct RP1GEMNetworkBootstrapPolicyTests {
    static func main() {
        waitsWithoutOwningTheCooperativeCPU()
        expiresExactlyOnceAcrossCounterRollover()
        acceptsConfigurationBeforeAndAtTheDeadline()
        preservesPostTimeoutNetworkOwnership()
        print("RP1 GEM cooperative network bootstrap: 4 groups passed")
    }

    private static func waitsWithoutOwningTheCooperativeCPU() {
        expect(
            RP1GEMNetworkBootstrapPolicy(
                startedAtTicks: 0,
                timeoutTicks: 0
            ) == nil,
            "zero-length DHCP observation window was accepted"
        )
        guard var policy = RP1GEMNetworkBootstrapPolicy(
                  startedAtTicks: 100,
                  timeoutTicks: 12
              )
        else { fail("valid DHCP observation window was rejected") }

        expect(
            policy.observe(nowTicks: 100, isConfigured: false) == .waiting,
            "the first DHCP observation did not return immediately"
        )
        expect(
            policy.observe(nowTicks: 111, isConfigured: false) == .waiting,
            "an unexpired DHCP observation terminated early"
        )
        expect(policy.isActive, "waiting consumed the observation window")
    }

    private static func expiresExactlyOnceAcrossCounterRollover() {
        guard var policy = RP1GEMNetworkBootstrapPolicy(
                  startedAtTicks: UInt64.max - 2,
                  timeoutTicks: 5
              )
        else { fail("wrapping DHCP observation window was rejected") }

        expect(
            policy.observe(nowTicks: 1, isConfigured: false) == .waiting,
            "counter rollover caused an early DHCP timeout"
        )
        expect(
            policy.observe(nowTicks: 2, isConfigured: false) == .timedOut,
            "DHCP timeout did not fire at its wrap-safe deadline"
        )
        expect(!policy.isActive, "DHCP timeout remained active")
        expect(
            policy.observe(nowTicks: 3, isConfigured: false) == .inactive,
            "DHCP timeout was reported more than once"
        )
    }

    private static func acceptsConfigurationBeforeAndAtTheDeadline() {
        guard var beforeDeadline = RP1GEMNetworkBootstrapPolicy(
                  startedAtTicks: 20,
                  timeoutTicks: 12
              ), var atDeadline = RP1GEMNetworkBootstrapPolicy(
                  startedAtTicks: 20,
                  timeoutTicks: 12
              )
        else { fail("configured DHCP observation window was rejected") }

        expect(
            beforeDeadline.observe(nowTicks: 21, isConfigured: true)
                == .configured,
            "a cooperative DHCP lease was not observed"
        )
        expect(
            beforeDeadline.observe(nowTicks: 22, isConfigured: true)
                == .inactive,
            "a configured DHCP lease was reported twice"
        )
        expect(
            atDeadline.observe(nowTicks: 32, isConfigured: true)
                == .configured,
            "a lease present at the deadline was incorrectly timed out"
        )
    }

    private static func preservesPostTimeoutNetworkOwnership() {
        guard var policy = RP1GEMNetworkBootstrapPolicy(
                  startedAtTicks: 50,
                  timeoutTicks: 12
              )
        else { fail("post-timeout DHCP observation window was rejected") }

        expect(
            policy.observe(nowTicks: 62, isConfigured: false) == .timedOut,
            "missing DHCP lease did not report its observation timeout"
        )
        expect(
            policy.observe(nowTicks: 63, isConfigured: true) == .inactive,
            "late DHCP lease restarted or duplicated bootstrap reporting"
        )
        // The policy never owns or disables the network service. Runtime
        // retains that service and reports a later lease through its normal
        // one-shot configuration path after this window becomes inactive.
    }

    private static func expect(
        _ condition: @autoclosure () -> Bool,
        _ message: StaticString
    ) {
        if !condition() { fail(message) }
    }

    private static func fail(_ message: StaticString) -> Never {
        fatalError("RP1 GEM cooperative network bootstrap test failed: \(message)")
    }
}
