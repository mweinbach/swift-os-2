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
