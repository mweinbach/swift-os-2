import SwiftOSDriverCore

/// Per-board boot policy. Generic boot code reads these fields so adding a
/// board does not add branches throughout `KernelMain`.
struct BoardPolicy {
    let family: SoCFamily
    let banner: StaticString
    /// Whether a missing timer interrupt or secondary CPU stops the boot.
    let requiresTimerAndSMP: Bool
    /// Whether CPU0 may leave the monitor for the EL0 scheduler.
    let handsOffToScheduler: Bool
    /// Whether drivers bind synchronously during boot or later from the
    /// cooperative loop.
    let defersDriverActivation: Bool
    /// Whether the kernel may probe the SMCCC TRNG service.
    let probesFirmwareEntropy: Bool
    let stagesKernelUpdates: Bool
    let dmaAdmission: DMAAdmissionPolicy

    static func policy(for board: BoardKind) -> BoardPolicy {
        switch board {
        case .qemuVirt:
            return BoardPolicy(
                family: .qemuVirt,
                banner: "QEMU VIRT AARCH64  EMBEDDED SWIFT\n",
                requiresTimerAndSMP: true,
                handsOffToScheduler: true,
                defersDriverActivation: false,
                probesFirmwareEntropy: true,
                stagesKernelUpdates: false,
                dmaAdmission: .permissive
            )
        case .raspberryPi5:
            return BoardPolicy(
                family: .bcm2712,
                banner: "RASPBERRY PI 5  EMBEDDED SWIFT\n",
                // Pi debug and display services stay usable when physical
                // interrupt or SMP bring-up needs another iteration.
                requiresTimerAndSMP: false,
                // Until Pi service work has its own kernel thread, CPU0 stays
                // in the monitor so polled USB and display keep progressing.
                handsOffToScheduler: false,
                defersDriverActivation: true,
                // Unverified firmware call; left off on physical hardware.
                probesFirmwareEntropy: false,
                stagesKernelUpdates: true,
                dmaAdmission: .permissive
            )
        }
    }

    /// Confirms the discovered console lies where this board's bootstrap map
    /// can reach it.
    static func acceptsConsole(of platform: Platform) -> Bool {
        switch platform.kind {
        case .qemuVirt:
            guard let firmware = platform.firmwareConfiguration else { return false }
            return platform.serial.baseAddress == 0x0900_0000 && firmware.length >= 0x18
        case .raspberryPi5:
            return platform.serial.baseAddress >= 0x1_0000_0000
        }
    }
}

extension Platform {
    var policy: BoardPolicy { BoardPolicy.policy(for: kind) }
}
