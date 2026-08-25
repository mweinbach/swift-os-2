private nonisolated(unsafe) var serviceCallCount = 0

@_cdecl("swiftos_kernel_monitor_service_hook_test_spy")
func kernelMonitorServiceHookTestSpy() {
    serviceCallCount += 1
}

private struct KernelMonitorStartupPresentationSpy:
    KernelMonitorStartupPresentation {
    var events: [UInt8] = []
    var presentationSucceeds = true

    mutating func serviceStartupTransport() {
        events.append(1)
    }

    mutating func presentStartupFrame() -> Bool {
        events.append(2)
        return presentationSucceeds
    }
}

@main
struct KernelMonitorServiceHookTests {
    static func main() {
        serviceKernelMonitorWorkOnce(nil)
        expect(serviceCallCount == 0, "nil service hook must be inert")

        let hook: KernelMonitorServiceHook =
            kernelMonitorServiceHookTestSpy
        serviceKernelMonitorWorkOnce(hook)
        expect(serviceCallCount == 1, "service hook runs exactly once")

        serviceKernelMonitorWorkOnce(hook)
        expect(serviceCallCount == 2, "each iteration runs one service step")

        var presentation = KernelMonitorStartupPresentationSpy()
        expect(
            presentKernelMonitorStartupFrame(&presentation),
            "successful startup frame was rejected"
        )
        expect(
            presentation.events == [1, 2, 1],
            "USB startup transport must bracket full-frame presentation"
        )

        var failedPresentation = KernelMonitorStartupPresentationSpy()
        failedPresentation.presentationSucceeds = false
        expect(
            !presentKernelMonitorStartupFrame(&failedPresentation),
            "failed startup frame was accepted"
        )
        expect(
            failedPresentation.events == [1, 2],
            "failed startup presentation did not preserve service ordering"
        )

        print("kernel monitor service hook host tests: 5 passed")
    }

    private static func expect(
        _ condition: @autoclosure () -> Bool,
        _ message: StaticString
    ) {
        if !condition() {
            fatalError("kernel monitor service hook test failed: \(message)")
        }
    }
}
