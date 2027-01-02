// Generated from hardware facts. The record format is described at ClockTable.

extension GlymurClocks {
    /// Reference clock gates. Only these registers may be touched; reading the rest of the block resets the machine.
    public static var tcsr: ClockTable {
        ClockTable(name: "tcsr", compatible: "qcom,glymur-tcsr", aperture: 0x98, storage: 1024, text: """
in 0 19200000
gate 0 tcsr_edp_clkref_en 0x60 i0 -
gate 1 tcsr_pcie_1_clkref_en 0x48 i0 -
gate 2 tcsr_pcie_2_clkref_en 0x4c i0 -
gate 3 tcsr_pcie_3_clkref_en 0x54 i0 -
gate 4 tcsr_pcie_4_clkref_en 0x58 i0 -
gate 5 tcsr_usb2_1_clkref_en 0x6c i0 -
gate 6 tcsr_usb2_2_clkref_en 0x70 i0 -
gate 7 tcsr_usb2_3_clkref_en 0x74 i0 -
gate 8 tcsr_usb2_4_clkref_en 0x88 i0 -
gate 9 tcsr_usb3_0_clkref_en 0x64 i0 -
gate 10 tcsr_usb3_1_clkref_en 0x68 i0 -
gate 11 tcsr_usb4_1_clkref_en 0x44 i0 -
gate 12 tcsr_usb4_2_clkref_en 0x5c i0 -
""")
    }

    /// Supplies each reference clock needs, as space-separated names on the controller node.
    public static func tcsrSupplies(_ id: UInt32) -> StaticString {
        switch id {
        case 0: return "vdda-refgen4-0p9 vdda-refgen4-1p2 vdda-qreftx1-0p9 vdda-qrefrpt0-0p9 vdda-qrefrx0-0p9"
        case 1: return "vdda-refgen3-0p9 vdda-refgen3-1p2 vdda-qrefrx5-0p9 vdda-qreftx0-0p9 vdda-qreftx0-1p2"
        case 2: return "vdda-refgen4-0p9 vdda-refgen4-1p2 vdda-qreftx1-0p9 vdda-qrefrpt0-0p9 vdda-qrefrpt1-0p9 vdda-qrefrpt2-0p9 vdda-qrefrx2-0p9"
        case 3: return "vdda-refgen4-0p9 vdda-refgen4-1p2 vdda-qreftx1-0p9 vdda-qrefrpt0-0p9 vdda-qrefrpt1-0p9 vdda-qrefrx1-0p9"
        case 4: return "vdda-refgen4-0p9 vdda-refgen4-1p2 vdda-qreftx1-0p9 vdda-qrefrpt0-0p9 vdda-qrefrpt1-0p9 vdda-qrefrpt2-0p9 vdda-qrefrx2-0p9"
        case 5: return "vdda-refgen4-0p9 vdda-refgen4-1p2 vdda-qreftx1-0p9 vdda-qrefrpt3-0p9 vdda-qrefrpt4-0p9 vdda-qrefrx4-0p9"
        case 6: return "vdda-refgen4-0p9 vdda-refgen4-1p2 vdda-qreftx1-0p9 vdda-qrefrpt0-0p9 vdda-qrefrpt1-0p9 vdda-qrefrx1-0p9"
        case 7: return "vdda-refgen4-0p9 vdda-refgen4-1p2 vdda-qreftx1-0p9 vdda-qrefrpt3-0p9 vdda-qrefrpt4-0p9 vdda-qrefrx4-0p9"
        case 8: return "vdda-refgen4-0p9 vdda-refgen4-1p2 vdda-qreftx1-0p9 vdda-qrefrpt3-0p9 vdda-qrefrpt4-0p9 vdda-qrefrx4-0p9"
        case 9: return "vdda-refgen4-0p9 vdda-refgen4-1p2 vdda-qreftx1-0p9 vdda-qrefrpt3-0p9 vdda-qrefrpt4-0p9 vdda-qrefrx4-0p9"
        case 10: return "vdda-refgen4-0p9 vdda-refgen4-1p2 vdda-qreftx1-0p9 vdda-qrefrpt3-0p9 vdda-qrefrpt4-0p9 vdda-qrefrx4-0p9"
        case 11: return "vdda-refgen3-0p9 vdda-refgen3-1p2 vdda-qrefrx5-0p9 vdda-qreftx0-0p9 vdda-qreftx0-1p2"
        case 12: return "vdda-refgen4-0p9 vdda-refgen4-1p2 vdda-qreftx1-0p9 vdda-qrefrpt0-0p9 vdda-qrefrpt1-0p9 vdda-qrefrx1-0p9"
        default: return ""
        }
    }

    /// Audio subsystem resets.
    public static var lpasscc: ClockTable {
        ClockTable(name: "lpasscc", compatible: "qcom,glymur-lpasscc", aperture: 0xa02c, storage: 1024, text: """
reset 0 0xa028 1 -
""")
    }

    /// Audio codec resets. Resets 3 and 4 lie outside the 4 KiB window firmware describes.
    public static var lpassAudioCC: ClockTable {
        ClockTable(name: "lpassaudiocc", compatible: "qcom,glymur-lpassaudiocc", aperture: 0xdc, storage: 1024, text: """
reset 0 0xa0 1 -
reset 1 0xb0 1 -
reset 2 0xd8 1 -
""")
    }

    /// GPU core power switch, run by the GPU management processor.
    public static var gxclkctl: ClockTable {
        ClockTable(name: "gxclkctl", compatible: "qcom,glymur-gxclkctl", aperture: 0x403c, storage: 1024, text: """
domain 0 gx_clkctl_gx_gdsc 0x4024 0x4024 0x4024 0 0x22f - cfg
""")
    }
}
