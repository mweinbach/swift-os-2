.text
.align 2

.global probe_current_el
probe_current_el:
    mrs     x0, CurrentEL
    lsr     x0, x0, #2
    ret

.global probe_counter_frequency
probe_counter_frequency:
    mrs     x0, cntfrq_el0
    ret

/* HCR_EL2 when running at EL2, otherwise zero. */
.global probe_hcr
probe_hcr:
    mrs     x0, CurrentEL
    cmp     x0, #8
    b.ne    1f
    mrs     x0, hcr_el2
    ret
1:
    mov     x0, xzr
    ret

/* Runs probe_main(x0, x1) on the stack whose top is x2. */
.global probe_on_stack
probe_on_stack:
    stp     x29, x30, [sp, #-16]!
    mov     x29, sp
    mov     sp, x2
    bl      probe_main
    mov     sp, x29
    ldp     x29, x30, [sp], #16
    ret

/* Reads register x0 from the table below. Unimplemented ID registers read
 * as zero. The trailing control registers come from the current EL. */
.global probe_register
probe_register:
    cmp     x0, #30
    b.hs    9f
    adr     x1, 1f
    add     x1, x1, x0, lsl #3
    br      x1
1:
    mrs     x0, midr_el1
    ret
    mrs     x0, mpidr_el1
    ret
    mrs     x0, revidr_el1
    ret
    mrs     x0, ctr_el0
    ret
    mrs     x0, dczid_el0
    ret
    mrs     x0, clidr_el1
    ret
    mrs     x0, aidr_el1
    ret
    mrs     x0, cntfrq_el0
    ret
    mrs     x0, S3_0_C0_C4_0
    ret
    mrs     x0, S3_0_C0_C4_1
    ret
    mrs     x0, S3_0_C0_C4_2
    ret
    mrs     x0, S3_0_C0_C4_4
    ret
    mrs     x0, S3_0_C0_C4_5
    ret
    mrs     x0, S3_0_C0_C4_7
    ret
    mrs     x0, S3_0_C0_C5_0
    ret
    mrs     x0, S3_0_C0_C5_1
    ret
    mrs     x0, S3_0_C0_C5_2
    ret
    mrs     x0, S3_0_C0_C6_0
    ret
    mrs     x0, S3_0_C0_C6_1
    ret
    mrs     x0, S3_0_C0_C6_2
    ret
    mrs     x0, S3_0_C0_C6_3
    ret
    mrs     x0, S3_0_C0_C7_0
    ret
    mrs     x0, S3_0_C0_C7_1
    ret
    mrs     x0, S3_0_C0_C7_2
    ret
    mrs     x0, S3_0_C0_C7_3
    ret
    mrs     x0, S3_0_C0_C7_4
    ret
    b       .Lsctlr
    nop
    b       .Lttbr0
    nop
    b       .Ltcr
    nop
    b       .Lmair
    nop
9:
    mov     x0, xzr
    ret
.Lsctlr:
    mrs     x1, CurrentEL
    cmp     x1, #8
    b.eq    1f
    mrs     x0, S3_0_c1_c0_0
    ret
1:  mrs     x0, S3_4_c1_c0_0
    ret
.Lttbr0:
    mrs     x1, CurrentEL
    cmp     x1, #8
    b.eq    1f
    mrs     x0, S3_0_c2_c0_0
    ret
1:  mrs     x0, S3_4_c2_c0_0
    ret
.Ltcr:
    mrs     x1, CurrentEL
    cmp     x1, #8
    b.eq    1f
    mrs     x0, S3_0_c2_c0_2
    ret
1:  mrs     x0, S3_4_c2_c0_2
    ret
.Lmair:
    mrs     x1, CurrentEL
    cmp     x1, #8
    b.eq    1f
    mrs     x0, S3_0_c10_c2_0
    ret
1:  mrs     x0, S3_4_c10_c2_0
    ret

/* CCSIDR_EL1 for cache selector x0. Restores CSSELR_EL1 afterwards. */
.global probe_cache
probe_cache:
    mrs     x1, csselr_el1
    msr     csselr_el1, x0
    isb
    mrs     x0, ccsidr_el1
    msr     csselr_el1, x1
    isb
    ret
