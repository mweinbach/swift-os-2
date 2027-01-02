// Hardware facts for the Adreno X2-85 (chip 0x44070001). Registers are
// numbered in 32-bit words from the start of the GPU block; the management
// unit's window begins at word 0x1b000.

enum AdrenoReg {
    // GPU core.
    static let coreHalt: UInt32 = 0xa, coreHaltAck: UInt32 = 0xb
    static let status: UInt32 = 0x12, miscStatus: UInt32 = 0x1e
    static let hangControl: UInt32 = 0x2f, sliceHangControl: UInt32 = 0x58f
    static let irqClear: UInt32 = 0x61, irqMask: UInt32 = 0x62, irqStatus: UInt32 = 0x6a
    static let fuseStatus: UInt32 = 0x71, fuseMask: UInt32 = 0x72
    static let gateGlobal: UInt32 = 0x9a, gateLoad: UInt32 = 0x9b, gateTrigger: UInt32 = 0x9c, gateStatus: UInt32 = 0x9f
    static let gateSetup: UInt32 = 0x10b
    static let busyMasked: UInt32 = 0x19e
    static let counterClear: UInt32 = 0x449, sliceCounterClear: UInt32 = 0x5e8, counterCleared: UInt32 = 0x19f
    static let counterControl: UInt32 = 0x460, sliceCounterControl: UInt32 = 0x500
    static let ringBase: UInt32 = 0x800, ringControl: UInt32 = 0x802, readShadow: UInt32 = 0x804
    static let readPointer: UInt32 = 0x806, writePointer: UInt32 = 0x807, binningShadow: UInt32 = 0x808
    static let sequencer: UInt32 = 0x815, sequencerCode: UInt32 = 0x816, helperCode: UInt32 = 0x818
    static let aperture: UInt32 = 0x81c, scratch: UInt32 = 0x82c
    static let privilege: UInt32 = 0x84d, protectControl: UInt32 = 0x84e, protectStatus: UInt32 = 0x84f
    static let protectGlobal: UInt32 = 0x850, protectPipe: UInt32 = 0x8a0
    static let cpHard: UInt32 = 0x8b3, cpHardMask: UInt32 = 0x8b4, cpGlobal: UInt32 = 0x8b5, cpGlobalMask: UInt32 = 0x8b6
    static let cpSoft: UInt32 = 0x8b7, cpSoftMask: UInt32 = 0x8b8
    static let cpCounterSelect: UInt32 = 0x8d0, alwaysOn: UInt32 = 0x8e7
    static let cachePrefetch: UInt32 = 0xe11
    static let busConfig: UInt32 = 0x3c00, busSide: UInt32 = 0x3c03, busHalt: UInt32 = 0x3c45, busHaltAck: UInt32 = 0x3c46
    static let tileLimit: UInt32 = 0x8e09, tileSave: UInt32 = 0x8e50, bicubic: UInt32 = 0xb606
    static let trustControl: UInt32 = 0xf400, trustedBase: UInt32 = 0xf800, trustedSize: UInt32 = 0xf802, trustedControl: UInt32 = 0xf803

    // Resource sequencer, inside the GPU window at 0x50000.
    static let rscStatus: UInt32 = 0x14004, rscBusy: UInt32 = 0x14101, rscCommands: UInt32 = 0x1434a

    // Management unit.
    static let gmuBase: UInt32 = 0x1b000
    static let codeMemory: UInt32 = 0x1b400, dataMemory: UInt32 = 0x1c400, firmwareVersion: UInt32 = 0x1d3f8
    static let codeCache: UInt32 = 0x1f400, dataCache: UInt32 = 0x1f401, systemBus: UInt32 = 0x1f40f, busPriority: UInt32 = 0x1f50b
    static let keepAlive: UInt32 = 0x1f7e4, powerStatus: UInt32 = 0x1f7e8, powerState: UInt32 = 0x1f7e9
    static let fabricNow: UInt32 = 0x1f7ec, fabricNext: UInt32 = 0x1f7ed
    static let gmuReset: UInt32 = 0x1f800, gmuBoot: UInt32 = 0x1f801, gmuResult: UInt32 = 0x1f81c, gmuConfig: UInt32 = 0x1f82d
    static let gmuCounter: UInt32 = 0x1f840
    static let hfiStatus: UInt32 = 0x1f980, hfiInfo: UInt32 = 0x1f984, hfiTable: UInt32 = 0x1f985, hfiStart: UInt32 = 0x1f986
    static let toHostClear: UInt32 = 0x1f991, toHost: UInt32 = 0x1f992, toHostMask: UInt32 = 0x1f993, toGMU: UInt32 = 0x1f994
    static let gmuLog: UInt32 = 0x1f9c8, gmuResponse: UInt32 = 0x1f9c9, gmuChip: UInt32 = 0x1f9ca
    static let busyCounter: UInt32 = 0x1fc10, busySelect0: UInt32 = 0x1fc40, busySelect1: UInt32 = 0x1fc41
    static let aoClear: UInt32 = 0x23b04, aoStatus: UInt32 = 0x23b05, aoMask: UInt32 = 0x23b06
    static let rscRequest: UInt32 = 0x23b07, rscAck: UInt32 = 0x23b08
    static let gmuGate: UInt32 = 0x23b09
    static let busy: UInt32 = 0x23b0c, busyMask: UInt32 = 0x23b0e
    static let fenceControl: UInt32 = 0x23b10, fenceRange: UInt32 = 0x23b11, fenceStatus: UInt32 = 0x23b13, fenceClear: UInt32 = 0x23b14

    // Always-on side block ("cx_mem").
    static let slices: UInt32 = 0x87, fuses: UInt32 = 0x400, speedFuse: UInt32 = 0x405
}

enum AdrenoX285 {
    static let chipID: UInt32 = 0x4407_0001
    static let gmuChipID: UInt32 = 0x0801_0100
    static let tileBytes: UInt64 = 21 << 20
    static let irqMask: UInt32 = 0x33d2_83c2
    static let irqHang: UInt32 = 1 << 23, irqCommand: UInt32 = 1 << 9, irqFuse: UInt32 = 1 << 29

    // Pipe numbers: 0 shared, 1 render, 2 binning, 3 low-power compute.
    static let render: UInt32 = 1, binning: UInt32 = 2, skippedPipe: UInt32 = 3

    /// Operating points: kHz, voltage level, peak kB/s, speed bin mask,
    /// adaptive clock data.
    static let points: [60 of UInt32] = [
        310_000, 0x38, 2_136_719, 0xf, 0,
        410_000, 0x40, 6_074_219, 0xf, 0,
        572_000, 0x80, 12_449_219, 0xf, 0xe02d_5ffd,
        760_000, 0xc0, 12_449_219, 0xf, 0xc028_5ffd,
        820_000, 0xe0, 16_500_000, 0xf, 0xa82e_5ffd,
        915_000, 0x100, 16_500_000, 0xf, 0x882d_5ffd,
        1_070_000, 0x140, 16_500_000, 0xf, 0x882b_5ffd,
        1_185_000, 0x180, 16_500_000, 0xf, 0x882a_5ffd,
        1_350_000, 0x1a0, 18_597_657, 0xf, 0x882a_5ffd,
        1_550_000, 0x1c0, 18_597_657, 0x7, 0xa829_5ffd,
        1_700_000, 0x1c4, 18_597_657, 0x7, 0x8829_5ffd,
        1_850_000, 0x1c8, 18_597_657, 0x3, 0x8828_5ffd,
    ]
    /// Management unit operating points: kHz, voltage level.
    static let gmuPoints: [8 of UInt32] = [575_000, 0x40, 700_000, 0x80, 725_000, 0xc0, 750_000, 0x100]

    /// Speed bin bit for a fuse value. Unknown fuses take the default bin.
    static func speedBin(_ fuse: UInt32) -> UInt32 {
        switch fuse & 0x1ff {
        case 388: return 2
        case 357: return 4
        case 284: return 8
        default: return 1
        }
    }

    /// Current limiter setup for the core and memory rails.
    static let currentLimit: [13 of UInt32] = [
        0x0002_0001,
        0x22fc_0000, 0, 0, 1, 0, 100,
        0x30fc_0000, 0, 0, 1, 0, 100,
    ]
    /// Mitigation table: version, type, count, stride, then per entry the
    /// kind and rail, enable, three zero fields, sensor, time, and limit.
    static let mitigation: [36 of UInt32] = [
        0, 10, 4, 8,
        0x000, 1, 0, 0, 0, 12, 5, 18000,
        0x100, 1, 0, 0, 0, 18, 2000, 6000,
        0x001, 1, 0, 0, 0, 6, 3, 66000,
        0x101, 0, 0, 0, 0, 6, 3, 18000,
    ]

    /// Memory compression layout for UBWC 5 with bank bit 16 and no swizzle.
    static let compression: [10 of UInt32] = [
        0x600_8700, 0x78, 0x200_8e08, 0x36, 0x200_8f00, 0x2_0006, 0x100_ae02, 0x3026, 0x100_b604, 0xc6,
    ]

    // Pairs of (pipe mask << 24 | register, value).
    static let nonContext: [78 of UInt32] = [
        0x1000814, 0x101, 0x6008702, 0x800, 0x6008600, 0x200000,
        0x6009e0a, 0x1, 0x6009e0d, 0x10010000, 0x6009e64, 0x2,
        0x6009e50, 0x3, 0x6009f20, 0x200, 0x6009e22, 0x500000,
        0x6009e23, 0x500050, 0x2008f01, 0x7, 0x2008f02, 0x4000,
        0x1000440, 0x1, 0x1000500, 0x1, 0x10005ec, 0x1,
        0x1000010, 0x30, 0x1000011, 0x30, 0x100002f, 0xfffffff,
        0x1000008, 0x22122212, 0x100009d, 0x40, 0x100ae09, 0x820800,
        0x100ae0a, 0x300000, 0x100ae0f, 0x3f, 0x100ae74, 0x80000000,
        0x100ae6b, 0x80, 0x100ae6d, 0x1ff00, 0x100b600, 0x10000000,
        0x100b602, 0x6000720, 0x1000e01, 0x80080000, 0x1000f01, 0x1000,
        0x1000f02, 0x800, 0x1000e12, 0x10240e0, 0x1000e10, 0x20,
        0x600a600, 0x8000, 0x600a639, 0x500050, 0x600a63a, 0x600060,
        0x600a63b, 0x200020, 0x600a63c, 0x20, 0x6009741, 0x1,
    ]

    // Command processor protection spans: base, length - 1 at bit 18, no-read at bit 31.
    static let protection: [66 of UInt32] = [
        0xe6c0008, 0x22c03b4, 0x80000440, 0x80580449, 0x17c0580, 0x845c05e8,
        0x14074a, 0x980759, 0x789, 0x4c078c, 0x80a40800, 0x82640837,
        0x32408e7, 0x830c08ec, 0x894009b1, 0x40ce0, 0xdf0, 0x80000df1,
        0x80000e01, 0x80700e03, 0x80780f01, 0x83143c00, 0xe43cc6, 0xfffc3d00,
        0x803c8600, 0x803c8700, 0x82fc8740, 0x803c8e00, 0x83108e3b, 0x8f00,
        0x80088f01, 0x867c8f20, 0x81bc9600, 0x803c9680, 0x803c9740, 0x823c9770,
        0xb94981a, 0x80bc9e00, 0x82bc9e50, 0x837c9f20, 0x803ca600, 0x873ca630,
        0x8000a82e, 0x8000ae00, 0x8010ae02, 0x8018ae08, 0x813cae10, 0x8064ae66,
        0xbcaed0, 0x89fcaf00, 0x807cb600, 0x8ffcd200, 0xfffcdc00, 0x7ffcfc00,
        0x80fd8400, 0x4fd8440, 0xfffd8580, 0xfffdb400, 0x91ddf400, 0x141df878,
        0x8cbdf930, 0xfffdfd80, 0x81fe7800, 0x67880, 0x8df67882, 0x80027c06,
    ]

    // Followed by the 64 global protection spans.
    static let restoreCollapse: [20 of UInt32] = [
        0x440, 0x5ec, 0xae02, 0xae03, 0xae05, 0xae08, 0xae09, 0xae0a,
        0xae0b, 0xae0f, 0x500, 0x58f, 0xae6c, 0xae73, 0xae74, 0xae76,
        0xae12, 0xae13, 0x8b6, 0x460,
    ]

    // Followed by the 20 bicubic weights.
    static let restoreSwitch: [28 of UInt32] = [
        0xae6b, 0xae6d, 0xe01, 0xe10, 0xe12, 0xf01, 0xf02, 0xe04,
        0xf08, 0xf09, 0xf0a, 0xf0b, 0xf06, 0xf07, 0xf04, 0xf05,
        0xe16, 0xe06, 0xe07, 0xe08, 0xe09, 0xe11, 0x8f00, 0xae10,
        0xae11, 0xb604, 0xb600, 0xb602,
    ]

    // The 16 per-pipe protection spans go in at index 26.
    static let restorePiped: [29 of UInt32] = [
        0x6008600, 0x6008700, 0x6008702, 0x6009e0a, 0x6009e50, 0x6009f20,
        0x6009e22, 0x6009e23, 0x6009e64, 0x6009e0d, 0x2008e07, 0x2008e06,
        0x2008e08, 0x2008f00, 0x2008e01, 0x2008f01, 0x2008f02, 0x600a600,
        0x600a639, 0x600a63a, 0x600a63b, 0x600a63c, 0x6009741, 0xfe0008b4,
        0xfe0008b8, 0xe00084e, 0x2008e09, 0x2008e0a, 0x2008e50,
    ]

    static let bicubic: [20 of UInt32] = [
        0x0, 0x3fe05ff4, 0x3fa0ebee, 0x3f5193ed, 0x3f0243f0,
        0x0, 0x3fd093e8, 0x3f4133dc, 0x3ea1dfdb, 0x3e0283e0,
        0xac2b, 0xf01d, 0x114412, 0x21980a, 0x51ec05,
        0x380e, 0x3ff09001, 0x3fc10bfa, 0x3f9193f7, 0x3f7227f7,
    ]

    static let restorePipedSplit = 26
}
