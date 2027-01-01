/*
 * Entry and exit for a kernel started by the SwiftOS bootloader. The header
 * of a packaged kernel branches here with x0 = device tree and x1 = handoff
 * record.
 *
 * Assembly maps only the arena the loader reserved, so that Swift can run
 * with caches on. Swift adds every other mapping.
 */

/* Offsets in the handoff record. */
.equ REC_SIZE, 0x08
.equ REC_PSCI, 0xa8
.equ REC_ARENA, 0xd0
.equ REC_ARENA_SIZE, 0xd8
.equ REC_NEXT, 0xe0
.equ REC_LOG, 0xf0
.equ REC_NEEDED, 0x110

/* Offsets in handoff_state, shared with BringUpMain.swift. */
.equ ST_EL, 0x00
.equ ST_HCR, 0x08
.equ ST_CPTR, 0x10
.equ ST_CNTHCTL, 0x18
.equ ST_SCTLR, 0x20
.equ ST_VBAR, 0x28
.equ ST_CNTVOFF, 0x30
.equ ST_SRE, 0x38
.equ ST_HSTR, 0x40
.equ ST_VTTBR, 0x48
.equ ST_MDCR, 0x50
.equ ST_PSCI, 0x58
.equ ST_ARENA, 0x60
.equ ST_ARENA_SIZE, 0x68
.equ ST_FAULTS, 0x70
.equ ST_SCTLR1, 0x78
.equ ST_NEXT, 0x80
.equ ST_LOG, 0x90
.equ ST_ESCAPED, 0xa8
.equ ST_FGT, 0xb0

.macro LOAD reg, sym
    adrp    \reg, \sym
    add     \reg, \reg, :lo12:\sym
.endm

.macro CLEAR reg, off
    mrs     x3, \reg
    str     x3, [x9, #\off]
    msr     \reg, xzr
.endm

.macro RESTORE reg, off
    ldr     x3, [x9, #\off]
    msr     \reg, x3
.endm

.macro CLEAN
    ldp     x4, x5, [x21, #ST_ARENA]
    add     x5, x4, x5
    mrs     x3, ctr_el0
    ubfx    x3, x3, #16, #4
    mov     x6, #4
    lsl     x6, x6, x3
    dsb     sy
1:  dc      civac, x4
    add     x4, x4, x6
    cmp     x4, x5
    b.lo    1b
    dsb     sy
.endm

#if defined(SWIFTOS_RPI5)
/* The Raspberry Pi image is never entered this way. */
.section .text.handoff_stubs, "ax"
.global arch_handoff_sync_tables, arch_handoff_trap, arch_handoff_leave
arch_handoff_sync_tables:
    ret
arch_handoff_trap:
arch_handoff_leave:
    wfe
    b       arch_handoff_leave
#else
.section .text.handoff, "ax"
.align 4
.global handoff_start
.type handoff_start, %function
handoff_start:
    msr     daifset, #0xf
    mov     x20, x1
    LOAD    x21, handoff_state
    ldr     x2, [x20, #REC_PSCI]
    str     x2, [x21, #ST_PSCI]
    mrs     x22, CurrentEL
    lsr     x22, x22, #2
    str     x22, [x21, #ST_EL]
    cmp     x22, #2
    b.eq    1f
    cmp     x22, #1
    b.ne    .Lreset
1:
    ldr     x2, [x20, #REC_SIZE]
    cmp     x2, #REC_NEEDED
    b.lo    .Lreset

    /* The arena: whole 2 MiB blocks, at most 1 GiB, inside 39 bits, and
     * holding both this code and the record. */
    ldr     x23, [x20, #REC_ARENA]
    ldr     x24, [x20, #REC_ARENA_SIZE]
    cbz     x24, .Lreset
    orr     x2, x23, x24
    tst     x2, #0x1fffff
    b.ne    .Lreset
    mov     x2, #(1 << 30)
    cmp     x24, x2
    b.hi    .Lreset
    lsr     x2, x23, #39
    cbnz    x2, .Lreset
    add     x25, x23, x24
    mov     x2, #(1 << 39)
    cmp     x25, x2
    b.hi    .Lreset
    LOAD    x2, __kernel_start
    cmp     x2, x23
    b.lo    .Lreset
    LOAD    x2, __kernel_end
    cmp     x2, x25
    b.hi    .Lreset
    cmp     x20, x23
    b.lo    .Lreset
    add     x2, x20, #REC_NEEDED
    cmp     x2, x25
    b.hi    .Lreset
    stp     x23, x24, [x21, #ST_ARENA]

    /* Remember the way out for faults that Swift cannot report. */
    ldp     x2, x3, [x20, #REC_LOG]
    ldp     x4, x5, [x20, #REC_NEXT]
    cbz     x4, 8f
    cbz     x5, 8f
    cmp     x3, #256
    b.lo    8f
    cmp     x3, x24
    b.hi    8f
    cmp     x2, x23
    b.lo    8f
    sub     x6, x25, x3
    cmp     x2, x6
    b.hi    8f
    stp     x4, x5, [x21, #ST_NEXT]
    stp     x2, x3, [x21, #ST_LOG]
8:

    cmp     x22, #2
    b.ne    .Lat_el1

    mrs     x2, hcr_el2
    mrs     x3, cptr_el2
    stp     x2, x3, [x21, #ST_HCR]
    mrs     x2, cnthctl_el2
    mrs     x3, sctlr_el2
    stp     x2, x3, [x21, #ST_CNTHCTL]
    mrs     x2, vbar_el2
    mrs     x3, cntvoff_el2
    stp     x2, x3, [x21, #ST_VBAR]
    mrs     x2, hstr_el2
    mrs     x3, vttbr_el2
    stp     x2, x3, [x21, #ST_HSTR]
    mrs     x2, mdcr_el2
    str     x2, [x21, #ST_MDCR]
    mrs     x3, sctlr_el1
    str     x3, [x21, #ST_SCTLR1]

    adr     x2, .Lel2_vectors
    msr     vbar_el2, x2
    mov     x2, #(1 << 31)          /* EL1 executes AArch64 */
    msr     hcr_el2, x2
    isb
    msr     cptr_el2, xzr
    mov     x2, #3
    msr     cnthctl_el2, x2
    msr     cntvoff_el2, xzr
    msr     hstr_el2, xzr
    msr     vttbr_el2, xzr
    and     x2, x2, #0x1f           /* keep the PMU counter count only */
    msr     mdcr_el2, x2
    mrs     x2, midr_el1
    msr     vpidr_el2, x2
    mrs     x2, mpidr_el1
    msr     vmpidr_el2, x2

    /* Fine-grained traps have no defined reset value. */
    mrs     x2, id_aa64mmfr0_el1
    ubfx    x2, x2, #56, #4
    cbz     x2, 9f
    add     x9, x21, #ST_FGT
    CLEAR   S3_4_C1_C1_4, 0x00      /* HFGRTR_EL2 */
    CLEAR   S3_4_C1_C1_5, 0x08      /* HFGWTR_EL2 */
    CLEAR   S3_4_C1_C1_6, 0x10      /* HFGITR_EL2 */
    CLEAR   S3_4_C3_C1_4, 0x18      /* HDFGRTR_EL2 */
    CLEAR   S3_4_C3_C1_5, 0x20      /* HDFGWTR_EL2 */
    mrs     x2, id_aa64pfr0_el1
    ubfx    x2, x2, #44, #4
    cbz     x2, 9f
    CLEAR   S3_4_C3_C1_6, 0x28      /* HAFGRTR_EL2 */
9:
    mrs     x2, id_aa64pfr0_el1
    ubfx    x2, x2, #24, #4
    cbz     x2, 2f
    mrs     x2, icc_sre_el2
    str     x2, [x21, #ST_SRE]
    mov     x3, #9
    orr     x2, x2, x3
    msr     icc_sre_el2, x2
    isb
2:
    /* Firmware may leave stale EL1 translation state behind. */
    ldr     x2, =0x30d00800
    msr     sctlr_el1, x2
    mov     x2, #0x3c5
    msr     spsr_el2, x2
    adr     x2, .Lat_el1
    msr     elr_el2, x2
    isb
    eret

.Lat_el1:
    msr     daifset, #0xf
    adr     x2, .Learly_vectors
    msr     vbar_el1, x2
    isb
    msr     tpidr_el1, xzr
    msr     spsel, #1
    LOAD    x2, __boot_stack_top
    mov     sp, x2
    mrs     x2, cpacr_el1
    orr     x2, x2, #(3 << 20)
    msr     cpacr_el1, x2
    msr     cntkctl_el1, xzr
    msr     cntp_ctl_el0, xzr
    isb

    LOAD    x2, __bss_start
    LOAD    x3, __bss_end
3:  cmp     x2, x3
    b.hs    4f
    stp     xzr, xzr, [x2], #16
    b       3b
4:
    /* One root table and up to two second-level tables. */
    LOAD    x4, __final_l1_table
    mov     x2, x4
    mov     x3, #(3 * 4096 / 16)    /* l1 is followed directly by l2 */
5:  stp     xzr, xzr, [x2], #16
    subs    x3, x3, #1
    b.ne    5b

    add     x5, x4, #4096
    mov     x6, x23
6:  lsr     x7, x6, #30
    ldr     x8, [x4, x7, lsl #3]
    cbnz    x8, 7f
    orr     x8, x5, #3
    str     x8, [x4, x7, lsl #3]
    add     x5, x5, #4096
7:  and     x8, x8, #~0xfff
    ubfx    x7, x6, #21, #9
    mov     x9, #0x705              /* normal WB, inner-shareable, AF */
    orr     x9, x9, x6
    str     x9, [x8, x7, lsl #3]
    add     x6, x6, #(1 << 21)
    cmp     x6, x25
    b.lo    6b
    dsb     sy

    ldr     x2, =0x44ff00
    msr     mair_el1, x2
    ldr     x2, =0xb5a03519
    mrs     x3, id_aa64mmfr0_el1
    and     x3, x3, #0xf
    cmp     x3, #5
    mov     x7, #5
    csel    x3, x7, x3, hi          /* 48 bits at most with 4 KiB pages */
    orr     x2, x2, x3, lsl #32
    msr     tcr_el1, x2
    msr     ttbr0_el1, x4
    msr     ttbr1_el1, xzr
    isb
    tlbi    vmalle1
    dsb     sy
    isb
    ic      iallu
    dsb     nsh
    isb
    ldr     x2, =0x30d0181d
    msr     sctlr_el1, x2
    isb

    adr     x2, .Lvectors
    msr     vbar_el1, x2
    isb
    mov     x0, x20
    mov     x1, x21
    mov     x2, x4
    bl      swiftos_handoff_main
    b       .Lreset
.size handoff_start, . - handoff_start

/* Resets through PSCI from either exception level. */
.Lreset:
    LOAD    x9, handoff_state
    ldr     x9, [x9, #ST_PSCI]
    ldr     x0, =0x84000009
    mov     x1, xzr
    mov     x2, xzr
    mov     x3, xzr
    cmp     x9, #1
    b.eq    1f
    cmp     x9, #2
    b.ne    2f
    hvc     #0
    b       2f
1:  smc     #0
2:  wfe
    b       2b

/* Makes newly added translations visible. */
.global arch_handoff_sync_tables
.type arch_handoff_sync_tables, %function
arch_handoff_sync_tables:
    dsb     ishst
    tlbi    vmalle1
    dsb     ish
    isb
    ret

/* Raises a synchronous exception, to prove faults are reported. */
.global arch_handoff_trap
.type arch_handoff_trap, %function
arch_handoff_trap:
    brk     #0x5357
    ret

/*
 * Leaves for the kernel at x0 with x1 in its x0, at the exception level
 * this kernel was entered at, with translation and caches off.
 */
.global arch_handoff_leave
.type arch_handoff_leave, %function
arch_handoff_leave:
    msr     daifset, #0xf
    msr     cntp_ctl_el0, xzr
    mov     x19, x0
    mov     x20, x1
    LOAD    x21, handoff_state
    CLEAN
    ldr     x2, =0x30d00800
    msr     sctlr_el1, x2
    isb
    tlbi    vmalle1
    ic      iallu
    dsb     sy
    isb
    ldr     x2, [x21, #ST_EL]
    cmp     x2, #2
    b.ne    .Lenter_next
    hvc     #0x5357
    b       .Lreset

.Lenter_next:
    mov     x0, x20
    mov     x1, xzr
    mov     x2, xzr
    mov     x3, xzr
    br      x19

.Lel2_call:
    mrs     x9, esr_el2
    lsr     x10, x9, #26
    cmp     x10, #0x16              /* HVC from AArch64 */
    b.ne    .Lel2_trap
    and     x10, x9, #0xffff
    cbnz    x10, 2f
    mov     x0, #-1                 /* no firmware behind HVC at this level */
    eret
2:  mov     x11, #0x5357
    cmp     x10, x11
    b.ne    .Lel2_trap
.Lrestore:
    LOAD    x21, handoff_state
    mrs     x2, id_aa64mmfr0_el1
    ubfx    x2, x2, #56, #4
    cbz     x2, 9f
    add     x9, x21, #ST_FGT
    RESTORE S3_4_C1_C1_4, 0x00
    RESTORE S3_4_C1_C1_5, 0x08
    RESTORE S3_4_C1_C1_6, 0x10
    RESTORE S3_4_C3_C1_4, 0x18
    RESTORE S3_4_C3_C1_5, 0x20
    mrs     x2, id_aa64pfr0_el1
    ubfx    x2, x2, #44, #4
    cbz     x2, 9f
    RESTORE S3_4_C3_C1_6, 0x28
9:  ldr     x2, [x21, #ST_MDCR]
    msr     mdcr_el2, x2
    ldr     x2, [x21, #ST_SRE]
    cbz     x2, 1f
    msr     icc_sre_el2, x2
1:  ldp     x2, x3, [x21, #ST_HSTR]
    msr     hstr_el2, x2
    msr     vttbr_el2, x3
    ldr     x2, [x21, #ST_SCTLR1]
    msr     sctlr_el1, x2
    ldp     x2, x3, [x21, #ST_HCR]
    msr     hcr_el2, x2
    isb
    msr     cptr_el2, x3
    ldp     x2, x3, [x21, #ST_CNTHCTL]
    msr     cnthctl_el2, x2
    ldp     x2, x3, [x21, #ST_VBAR]
    msr     vbar_el2, x2
    msr     cntvoff_el2, x3
    isb
    b       .Lenter_next

/*
 * Faults outside Swift's reach: traps to EL2, faults before the tables are
 * live, and a second fault. Append one line to the log and move on.
 */
.Lel2_trap:
    LOAD    x21, handoff_state
    mrs     x12, esr_el2
    mrs     x13, elr_el2
    mrs     x14, far_el2
    adr     x11, .Ltext_el2
    b       .Lescape
.Learly_fault:
    msr     daifset, #0xf
    LOAD    x21, handoff_state
    mrs     x12, esr_el1
    mrs     x13, elr_el1
    mrs     x14, far_el1
    adr     x11, .Ltext_el1
.Lescape:
    ldp     x19, x20, [x21, #ST_NEXT]
    cbz     x19, .Lreset
    ldr     x9, [x21, #ST_ESCAPED]
    cbnz    x9, .Lreset
    mov     x9, #1
    str     x9, [x21, #ST_ESCAPED]
    CLEAN
    ldp     x7, x8, [x21, #ST_LOG]
    add     x8, x7, x8
    sub     x8, x8, #128
1:  cmp     x7, x8
    b.hs    2f
    ldrb    w9, [x7]
    cbz     w9, 2f
    add     x7, x7, #1
    b       1b
2:  bl      .Lputs
    mov     x15, x12
    bl      .Lhex
    adr     x11, .Ltext_pc
    bl      .Lputs
    mov     x15, x13
    bl      .Lhex
    adr     x11, .Ltext_far
    bl      .Lputs
    mov     x15, x14
    bl      .Lhex
    mov     w9, #10
    strb    w9, [x7], #1
    strb    wzr, [x7]
    CLEAN
    ldr     x2, =0x30d00800
    msr     sctlr_el1, x2
    isb
    tlbi    vmalle1
    ic      iallu
    dsb     sy
    isb
    mrs     x2, CurrentEL
    cmp     x2, #8
    b.eq    .Lrestore
    ldr     x2, [x21, #ST_EL]
    cmp     x2, #2
    b.ne    .Lenter_next
    hvc     #0x5357
    b       .Lreset

.Lputs:
    ldrb    w9, [x11], #1
    cbz     w9, 1f
    strb    w9, [x7], #1
    b       .Lputs
1:  ret

.Lhex:
    mov     x10, #60
1:  lsr     x9, x15, x10
    and     x9, x9, #0xf
    cmp     x9, #10
    add     x11, x9, #87
    add     x9, x9, #48
    csel    x9, x11, x9, hs
    strb    w9, [x7], #1
    subs    x10, x10, #4
    b.ge    1b
    ret

/* Runs the Swift fault handler once, on a stack of its own. */
.Lfault:
    msr     daifset, #0xf
    LOAD    x9, handoff_state
    ldr     x10, [x9, #ST_FAULTS]
    cbnz    x10, .Learly_fault
    mov     x10, #1
    str     x10, [x9, #ST_FAULTS]
    msr     spsel, #1
    LOAD    x9, __secondary_stacks_end
    mov     sp, x9
    mov     x3, x0
    mrs     x0, esr_el1
    mrs     x1, elr_el1
    mrs     x2, far_el1
    mov     x4, x30
    bl      swiftos_handoff_fault
    b       .Lreset

.ltorg
.Ltext_el2: .asciz "SWIFTOS:FAULT el2 esr=0x"
.Ltext_el1: .asciz "SWIFTOS:FAULT early esr=0x"
.Ltext_pc:  .asciz " pc=0x"
.Ltext_far: .asciz " far=0x"

.align 11
.Learly_vectors:
.rept 16
    b       .Learly_fault
    .space  124
.endr

.align 11
.Lvectors:
.set slot, 0
.rept 16
    mov     x0, #slot
    b       .Lfault
    .space  120
.set slot, slot + 1
.endr

.align 11
.Lel2_vectors:
.rept 8
    b       .Lel2_trap
    .space  124
.endr
    b       .Lel2_call
    .space  124
.rept 7
    b       .Lel2_trap
    .space  124
.endr

.section .data.handoff, "aw"
.align 4
handoff_state:
    .space  0x100
#endif
