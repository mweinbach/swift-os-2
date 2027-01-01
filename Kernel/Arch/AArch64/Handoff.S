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
.equ ST_WDT, 0xe0                   /* enable register of an armed watchdog */
.equ ST_SMP, 0xe8                   /* nonzero while other CPUs may run */
.equ ST_RESUME, 0xf0

/* Per-CPU launch line read with the MMU off. */
.equ LN_STACK, 0x00
.equ LN_INDEX, 0x08
.equ LN_FAILED, 0x10
.equ LN_ESR, 0x18
.equ LN_ELR, 0x20

/* Exception frame, shared with BringUpCore.swift. */
.equ FR_SLOT, 0xf8
.equ FR_ELR, 0x100
.equ FR_ESR, 0x110
.equ FR_SP, 0x120
.equ FR_FP, 0x130
.equ FR_Q, 0x140
.equ FR_SIZE, 0x340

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
.global arch_handoff_secondary_address, arch_handoff_cpu_off, arch_handoff_run_user
.global arch_handoff_icc_save, arch_handoff_icc_restore, arch_handoff_signal
.global arch_handoff_vtimer, arch_handoff_timer_status, arch_handoff_load
.global arch_handoff_store, arch_handoff_flush, arch_handoff_switch
arch_handoff_sync_tables:
arch_handoff_secondary_address:
arch_handoff_cpu_off:
arch_handoff_run_user:
arch_handoff_icc_save:
arch_handoff_icc_restore:
arch_handoff_signal:
arch_handoff_vtimer:
arch_handoff_timer_status:
arch_handoff_load:
arch_handoff_store:
arch_handoff_flush:
arch_handoff_switch:
    mov     x0, xzr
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
    msr     cntv_ctl_el0, xzr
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
    bl      .Lenable_mmu
    adr     x2, .Lvectors
    msr     vbar_el1, x2
    isb
    mov     x0, x20
    mov     x1, x21
    mov     x2, x4
    bl      swiftos_handoff_main
    b       .Lreset
.size handoff_start, . - handoff_start

/* Turns on translation through the root table in x4. */
.Lenable_mmu:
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
    ret

.global arch_handoff_secondary_address
.type arch_handoff_secondary_address, %function
arch_handoff_secondary_address:
    adr     x0, arch_handoff_secondary
    ret

/*
 * PSCI CPU_ON enters here with x0 = launch line, at the same exception
 * level as the boot CPU.
 */
.global arch_handoff_secondary
.type arch_handoff_secondary, %function
arch_handoff_secondary:
    msr     daifset, #0xf
    mov     x20, x0
    ldp     x23, x24, [x20, #LN_STACK]
    mrs     x22, CurrentEL
    lsr     x22, x22, #2
    cmp     x22, #2
    b.ne    .Lsecond_el1

    adr     x2, .Lsecond_el2_vectors
    msr     vbar_el2, x2
    mov     x2, #(1 << 31)
    msr     hcr_el2, x2
    isb
    msr     cptr_el2, xzr
    mov     x2, #3
    msr     cnthctl_el2, x2
    msr     cntvoff_el2, xzr
    msr     hstr_el2, xzr
    msr     vttbr_el2, xzr
    mrs     x2, mdcr_el2
    and     x2, x2, #0x1f
    msr     mdcr_el2, x2
    mrs     x2, midr_el1
    msr     vpidr_el2, x2
    mrs     x2, mpidr_el1
    msr     vmpidr_el2, x2
    mrs     x2, id_aa64mmfr1_el1
    ubfx    x2, x2, #40, #4
    cbz     x2, 1f
    msr     S3_4_C1_C2_2, xzr       /* HCRX_EL2 */
1:  mrs     x2, id_aa64mmfr0_el1
    ubfx    x2, x2, #56, #4
    cbz     x2, 2f
    msr     S3_4_C1_C1_4, xzr
    msr     S3_4_C1_C1_5, xzr
    msr     S3_4_C1_C1_6, xzr
    msr     S3_4_C3_C1_4, xzr
    msr     S3_4_C3_C1_5, xzr
    mrs     x2, id_aa64pfr0_el1
    ubfx    x2, x2, #44, #4
    cbz     x2, 2f
    msr     S3_4_C3_C1_6, xzr
2:  mrs     x2, icc_sre_el2
    mov     x3, #9
    orr     x2, x2, x3
    msr     icc_sre_el2, x2
    isb
    msr     S3_4_C12_C11_0, xzr     /* ICH_HCR_EL2 */
    ldr     x2, =0x30d00800
    msr     sctlr_el1, x2
    mov     x2, #0x3c5
    msr     spsr_el2, x2
    adr     x2, .Lsecond_el1
    msr     elr_el2, x2
    isb
    eret

.Lsecond_el1:
    msr     daifset, #0xf
    adr     x2, .Lsecond_vectors
    msr     vbar_el1, x2
    isb
    msr     tpidr_el1, x24
    msr     spsel, #1
    mov     sp, x23
    mov     x2, #(3 << 20)
    msr     cpacr_el1, x2
    msr     cntkctl_el1, xzr
    msr     cntp_ctl_el0, xzr
    msr     cntv_ctl_el0, xzr
    isb
    LOAD    x4, __final_l1_table
    bl      .Lenable_mmu
    adr     x2, .Lvectors
    msr     vbar_el1, x2
    isb
    mov     x0, x24
    mov     x1, x22
    bl      swiftos_handoff_secondary
    b       arch_handoff_cpu_off

/* A secondary that traps outside Swift notes it and powers off. */
.Lsecond_trap2:
    mrs     x2, esr_el2
    mrs     x3, elr_el2
    b       1f
.Lsecond_trap1:
    mrs     x2, esr_el1
    mrs     x3, elr_el1
1:  stp     x2, x3, [x20, #LN_ESR]
    mov     x2, #1
    str     x2, [x20, #LN_FAILED]
    dsb     sy
    b       .Lcpu_off

/* Powers this CPU off through PSCI. */
.global arch_handoff_cpu_off
.type arch_handoff_cpu_off, %function
arch_handoff_cpu_off:
    msr     daifset, #0xf
    msr     cntp_ctl_el0, xzr
    msr     cntv_ctl_el0, xzr
    dsb     sy
    ldr     x2, =0x30d00800
    msr     sctlr_el1, x2
    isb
    tlbi    vmalle1
    dsb     sy
    isb
.Lcpu_off:
    LOAD    x9, handoff_state
    ldr     x9, [x9, #ST_PSCI]
    ldr     x0, =0x84000002
    mov     x1, xzr
    mov     x2, xzr
    mov     x3, xzr
    cmp     x9, #1
    b.eq    1f
    hvc     #0
    b       2f
1:  smc     #0
2:  wfi
    b       2b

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
    tlbi    vmalle1is
    dsb     ish
    isb
    ret

/* Switches to another root table that maps this code the same way. */
.global arch_handoff_switch
.type arch_handoff_switch, %function
arch_handoff_switch:
    dsb     ishst
    msr     ttbr0_el1, x0
    isb
    tlbi    vmalle1is
    dsb     ish
    isb
    ret

/* Cleans and invalidates [x0, x0 + x1). */
.global arch_handoff_flush
.type arch_handoff_flush, %function
arch_handoff_flush:
    add     x1, x0, x1
    mrs     x3, ctr_el0
    ubfx    x3, x3, #16, #4
    mov     x2, #4
    lsl     x2, x2, x3
    sub     x3, x2, #1
    bic     x0, x0, x3
    dsb     sy
1:  dc      civac, x0
    add     x0, x0, x2
    cmp     x0, x1
    b.lo    1b
    dsb     sy
    ret

.global arch_handoff_load
.type arch_handoff_load, %function
arch_handoff_load:
    ldar    x0, [x0]
    ret

.global arch_handoff_store
.type arch_handoff_store, %function
arch_handoff_store:
    stlr    x1, [x0]
    dsb     ish
    sev
    ret

/* Saves the GIC CPU interface in four words at x0. */
.global arch_handoff_icc_save
.type arch_handoff_icc_save, %function
arch_handoff_icc_save:
    mrs     x1, icc_pmr_el1
    mrs     x2, icc_bpr1_el1
    stp     x1, x2, [x0]
    mrs     x1, icc_ctlr_el1
    mrs     x2, icc_igrpen1_el1
    stp     x1, x2, [x0, #16]
    ret

.global arch_handoff_icc_restore
.type arch_handoff_icc_restore, %function
arch_handoff_icc_restore:
    msr     icc_igrpen1_el1, xzr
    isb
    ldp     x1, x2, [x0]
    msr     icc_pmr_el1, x1
    msr     icc_bpr1_el1, x2
    ldp     x1, x2, [x0, #16]
    msr     icc_ctlr_el1, x1
    isb
    msr     icc_igrpen1_el1, x2
    isb
    dsb     sy
    ret

.global arch_handoff_signal
.type arch_handoff_signal, %function
arch_handoff_signal:
    dsb     ishst
    msr     icc_sgi1r_el1, x0
    isb
    ret

/* Arms the virtual timer for x0, or stops it when x1 is zero. */
.global arch_handoff_vtimer
.type arch_handoff_vtimer, %function
arch_handoff_vtimer:
    cbz     x1, 1f
    msr     cntv_cval_el0, x0
1:  msr     cntv_ctl_el0, x1
    isb
    ret

/* Control and status of the physical (x0 = 0) or virtual timer. */
.global arch_handoff_timer_status
.type arch_handoff_timer_status, %function
arch_handoff_timer_status:
    isb
    cbnz    x0, 1f
    mrs     x0, cntp_ctl_el0
    ret
1:  mrs     x0, cntv_ctl_el0
    ret

/*
 * Runs EL0 code at x0 with stack x1 and argument x2. Returns when the
 * exception handler asks to stop it.
 */
.global arch_handoff_run_user
.type arch_handoff_run_user, %function
arch_handoff_run_user:
    sub     sp, sp, #160
    stp     x19, x20, [sp]
    stp     x21, x22, [sp, #16]
    stp     x23, x24, [sp, #32]
    stp     x25, x26, [sp, #48]
    stp     x27, x28, [sp, #64]
    stp     x29, x30, [sp, #80]
    stp     d8, d9, [sp, #96]
    stp     d10, d11, [sp, #112]
    stp     d12, d13, [sp, #128]
    stp     d14, d15, [sp, #144]
    LOAD    x9, handoff_state
    mov     x10, sp
    str     x10, [x9, #ST_RESUME]
    msr     elr_el1, x0
    msr     sp_el0, x1
    msr     tpidr_el0, xzr
    msr     tpidrro_el0, xzr
    mov     x9, #0x340              /* EL0t with only IRQs unmasked */
    msr     spsr_el1, x9
    msr     fpcr, xzr
    msr     fpsr, xzr
    mov     x0, x2
.irp n, 1,2,3,4,5,6,7,8,9,10,11,12,13,14,15,16,17,18,19,20,21,22,23,24,25,26,27,28,29,30
    mov     x\n, xzr
.endr
.irp n, 0,1,2,3,4,5,6,7,8,9,10,11,12,13,14,15,16,17,18,19,20,21,22,23,24,25,26,27,28,29,30,31
    movi    v\n\().16b, #0
.endr
    eret

.Lresume:
    LOAD    x9, handoff_state
    ldr     x10, [x9, #ST_RESUME]
    str     xzr, [x9, #ST_RESUME]
    mov     sp, x10
    ldp     x19, x20, [sp]
    ldp     x21, x22, [sp, #16]
    ldp     x23, x24, [sp, #32]
    ldp     x25, x26, [sp, #48]
    ldp     x27, x28, [sp, #64]
    ldp     x29, x30, [sp, #80]
    ldp     d8, d9, [sp, #96]
    ldp     d10, d11, [sp, #112]
    ldp     d12, d13, [sp, #128]
    ldp     d14, d15, [sp, #144]
    add     sp, sp, #160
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
    msr     cntv_ctl_el0, xzr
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
    ldr     x9, [x21, #ST_WDT]
    cbz     x9, 3f
    str     wzr, [x9]
    dsb     sy
3:  ldr     x9, [x21, #ST_SMP]
    cbnz    x9, .Lreset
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

/*
 * Saves the interrupted context and lets Swift decide: 0 resumes, 1 is a
 * fatal fault, 2 ends the EL0 run.
 */
.Ltrap:
    stp     x2, x3, [sp, #0x10]
    stp     x4, x5, [sp, #0x20]
    stp     x6, x7, [sp, #0x30]
    stp     x8, x9, [sp, #0x40]
    stp     x10, x11, [sp, #0x50]
    stp     x12, x13, [sp, #0x60]
    stp     x14, x15, [sp, #0x70]
    stp     x16, x17, [sp, #0x80]
    stp     x18, x19, [sp, #0x90]
    stp     x20, x21, [sp, #0xa0]
    stp     x22, x23, [sp, #0xb0]
    stp     x24, x25, [sp, #0xc0]
    stp     x26, x27, [sp, #0xd0]
    stp     x28, x29, [sp, #0xe0]
    str     x30, [sp, #0xf0]
    mrs     x1, elr_el1
    mrs     x2, spsr_el1
    stp     x1, x2, [sp, #FR_ELR]
    mrs     x1, esr_el1
    mrs     x2, far_el1
    stp     x1, x2, [sp, #FR_ESR]
    mrs     x1, sp_el0
    mrs     x2, tpidr_el0
    stp     x1, x2, [sp, #FR_SP]
    mrs     x1, fpcr
    mrs     x2, fpsr
    stp     x1, x2, [sp, #FR_FP]
    add     x1, sp, #FR_Q
    stp     q0, q1, [x1, #0]
    stp     q2, q3, [x1, #32]
    stp     q4, q5, [x1, #64]
    stp     q6, q7, [x1, #96]
    stp     q8, q9, [x1, #128]
    stp     q10, q11, [x1, #160]
    stp     q12, q13, [x1, #192]
    stp     q14, q15, [x1, #224]
    stp     q16, q17, [x1, #256]
    stp     q18, q19, [x1, #288]
    stp     q20, q21, [x1, #320]
    stp     q22, q23, [x1, #352]
    stp     q24, q25, [x1, #384]
    stp     q26, q27, [x1, #416]
    stp     q28, q29, [x1, #448]
    stp     q30, q31, [x1, #480]
    mov     x0, sp
    bl      swiftos_handoff_exception
    cmp     x0, #2
    b.eq    .Lresume
    cbnz    x0, 1f
    add     x1, sp, #FR_Q
    ldp     q0, q1, [x1, #0]
    ldp     q2, q3, [x1, #32]
    ldp     q4, q5, [x1, #64]
    ldp     q6, q7, [x1, #96]
    ldp     q8, q9, [x1, #128]
    ldp     q10, q11, [x1, #160]
    ldp     q12, q13, [x1, #192]
    ldp     q14, q15, [x1, #224]
    ldp     q16, q17, [x1, #256]
    ldp     q18, q19, [x1, #288]
    ldp     q20, q21, [x1, #320]
    ldp     q22, q23, [x1, #352]
    ldp     q24, q25, [x1, #384]
    ldp     q26, q27, [x1, #416]
    ldp     q28, q29, [x1, #448]
    ldp     q30, q31, [x1, #480]
    ldp     x1, x2, [sp, #FR_FP]
    msr     fpcr, x1
    msr     fpsr, x2
    ldp     x1, x2, [sp, #FR_SP]
    msr     sp_el0, x1
    msr     tpidr_el0, x2
    ldp     x1, x2, [sp, #FR_ELR]
    msr     elr_el1, x1
    msr     spsr_el1, x2
    ldp     x2, x3, [sp, #0x10]
    ldp     x4, x5, [sp, #0x20]
    ldp     x6, x7, [sp, #0x30]
    ldp     x8, x9, [sp, #0x40]
    ldp     x10, x11, [sp, #0x50]
    ldp     x12, x13, [sp, #0x60]
    ldp     x14, x15, [sp, #0x70]
    ldp     x16, x17, [sp, #0x80]
    ldp     x18, x19, [sp, #0x90]
    ldp     x20, x21, [sp, #0xa0]
    ldp     x22, x23, [sp, #0xb0]
    ldp     x24, x25, [sp, #0xc0]
    ldp     x26, x27, [sp, #0xd0]
    ldp     x28, x29, [sp, #0xe0]
    ldr     x30, [sp, #0xf0]
    ldp     x0, x1, [sp]
    add     sp, sp, #FR_SIZE
    eret
1:  ldp     x30, x0, [sp, #0xf0]
    ldp     x1, x2, [sp, #FR_ELR]
    msr     elr_el1, x1
    ldp     x1, x2, [sp, #FR_ESR]
    msr     esr_el1, x1
    msr     far_el1, x2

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
.if (slot >= 4) && (slot < 12)
    sub     sp, sp, #FR_SIZE
    stp     x0, x1, [sp]
    mov     x0, #slot
    str     x0, [sp, #FR_SLOT]
    b       .Ltrap
    .space  108
.else
    mov     x0, #slot
    b       .Lfault
    .space  120
.endif
.set slot, slot + 1
.endr

.align 11
.Lsecond_vectors:
.rept 16
    b       .Lsecond_trap1
    .space  124
.endr

.align 11
.Lsecond_el2_vectors:
.rept 16
    b       .Lsecond_trap2
    .space  124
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
