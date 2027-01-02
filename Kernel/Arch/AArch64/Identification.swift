import SwiftOSDriverCore

/// CPU identification and SMCCC access usable at EL1 or EL2.
enum AArch64Identification {
    static var midr: UInt64 { archIDMIDR() }
    static var mpidr: UInt64 { archIDMPIDR() }

    static var features: CPUFeatures {
        CPUFeatures(isar0: archIDISAR0(), isar1: archIDISAR1(), isar2: archIDISAR2(), pfr0: archIDPFR0(),
                    pfr1: archIDPFR1(), mmfr0: archIDMMFR0(), mmfr1: archIDMMFR1())
    }

    static func monitorCall(_ f: inout SecureCallFrame) {
        var w = (f.x0, f.x1, f.x2, f.x3, f.x4, f.x5, f.x6, f.x7)
        withUnsafeMutableBytes(of: &w) { archSMCFrame($0.baseAddress!) }
        f = SecureCallFrame(w.0, w.1, w.2, w.3, w.4, w.5, w.6, w.7)
    }

    static var securityFeatures: ProcessorSecurityFeatures {
        ProcessorSecurityFeatures(
            isar0: archIDISAR0(), isar1: archIDISAR1(), isar2: archIDISAR2(),
            pfr0: archIDPFR0(), pfr1: archIDPFR1(), mmfr1: archIDMMFR1()
        )
    }
}

struct AArch64SMCCCConduit: FirmwareCallConduitDriver {
    let useHypervisorCall: Bool

    mutating func call(_ function: UInt64, _ a1: UInt64, _ a2: UInt64, _ a3: UInt64) -> FirmwareCallResult {
        call(function, a1, a2, a3, 0)
    }

    mutating func call(
        _ function: UInt64, _ a1: UInt64, _ a2: UInt64, _ a3: UInt64, _ a4: UInt64
    ) -> FirmwareCallResult {
        var out: (UInt64, UInt64, UInt64, UInt64) = (0, 0, 0, 0)
        withUnsafeMutableBytes(of: &out) { raw in
            if useHypervisorCall {
                archSMCCCHVC(function, a1, a2, a3, a4, raw.baseAddress!)
            } else {
                archSMCCCSMC(function, a1, a2, a3, a4, raw.baseAddress!)
            }
        }
        return FirmwareCallResult(out.0, out.1, out.2, out.3)
    }
}

/// FEAT_RNG entropy.
struct AArch64RandomSource: EntropySource {
    init?() {
        guard AArch64Identification.securityFeatures.contains(.randomNumber) else { return nil }
    }

    var kind: EntropySourceKind { .processor }

    mutating func read(into buffer: UnsafeMutableRawBufferPointer) -> EntropyRead {
        var offset = 0
        while offset < buffer.count {
            var word: UInt64 = 0
            var attempts = 0
            while archReadRNDR(&word) == 0 {
                attempts += 1
                if attempts > 16 { return .filled(byteCount: offset) }
            }
            let chunk = min(8, buffer.count - offset)
            Bytes.putLE(word, width: chunk, into: buffer, at: offset)
            offset += chunk
        }
        return .filled(byteCount: offset)
    }
}

@_silgen_name("arch_id_midr") private func archIDMIDR() -> UInt64
@_silgen_name("arch_id_mpidr") private func archIDMPIDR() -> UInt64
@_silgen_name("arch_id_isar0") private func archIDISAR0() -> UInt64
@_silgen_name("arch_id_isar1") private func archIDISAR1() -> UInt64
@_silgen_name("arch_id_isar2") private func archIDISAR2() -> UInt64
@_silgen_name("arch_id_pfr0") private func archIDPFR0() -> UInt64
@_silgen_name("arch_id_pfr1") private func archIDPFR1() -> UInt64
@_silgen_name("arch_id_mmfr0") private func archIDMMFR0() -> UInt64
@_silgen_name("arch_smc_frame") private func archSMCFrame(_ frame: UnsafeMutableRawPointer)
@_silgen_name("arch_id_mmfr1") private func archIDMMFR1() -> UInt64
@_silgen_name("arch_read_rndr") private func archReadRNDR(_ out: UnsafeMutablePointer<UInt64>) -> UInt64
@_silgen_name("arch_smccc_hvc")
private func archSMCCCHVC(_ f: UInt64, _ a: UInt64, _ b: UInt64, _ c: UInt64, _ d: UInt64, _ out: UnsafeMutableRawPointer)
@_silgen_name("arch_smccc_smc")
private func archSMCCCSMC(_ f: UInt64, _ a: UInt64, _ b: UInt64, _ c: UInt64, _ d: UInt64, _ out: UnsafeMutableRawPointer)
