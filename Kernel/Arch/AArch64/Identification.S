/*
 * Read-only identification registers and SMCCC calls shared by the kernel
 * and the UEFI probe. Every accessor is valid at EL1 and EL2.
 */
.text
.align 2

.macro READ_REGISTER name, reg
.global \name
.type \name, %function
\name:
    mrs     x0, \reg
    ret
.endm

READ_REGISTER arch_id_midr, midr_el1
READ_REGISTER arch_id_mpidr, mpidr_el1
READ_REGISTER arch_id_isar0, id_aa64isar0_el1
READ_REGISTER arch_id_isar1, id_aa64isar1_el1
/* ID_AA64ISAR2_EL1 reads as zero on implementations that predate it. */
READ_REGISTER arch_id_isar2, S3_0_C0_C6_2
READ_REGISTER arch_id_pfr0, id_aa64pfr0_el1
READ_REGISTER arch_id_pfr1, id_aa64pfr1_el1
READ_REGISTER arch_id_mmfr0, id_aa64mmfr0_el1
READ_REGISTER arch_id_mmfr1, id_aa64mmfr1_el1

/*
 * Reads RNDR into *x0. Returns 1 on success. The caller must have confirmed
 * FEAT_RNG in ID_AA64ISAR0_EL1.
 */
.global arch_read_rndr
.type arch_read_rndr, %function
arch_read_rndr:
    mrs     x1, S3_3_C2_C4_0
    b.eq    1f
    str     x1, [x0]
    mov     x0, #1
    ret
1:
    mov     x0, #0
    ret

/* x0-x4 are call arguments; x5 points at four result words. */
.macro SMCCC_CALL name, insn
.global \name
.type \name, %function
\name:
    stp     x29, x30, [sp, #-32]!
    mov     x29, sp
    str     x5, [sp, #16]
    mov     x5, xzr
    mov     x6, xzr
    mov     x7, xzr
    \insn   #0
    ldr     x9, [sp, #16]
    stp     x0, x1, [x9]
    stp     x2, x3, [x9, #16]
    ldp     x29, x30, [sp], #32
    ret
.endm

SMCCC_CALL arch_smccc_hvc, hvc
SMCCC_CALL arch_smccc_smc, smc

/* x0 points at eight words that go in and come back as x0-x7. */
.global arch_smc_frame
.type arch_smc_frame, %function
arch_smc_frame:
    stp     x29, x30, [sp, #-32]!
    mov     x29, sp
    str     x0, [sp, #16]
    mov     x9, x0
    ldp     x0, x1, [x9]
    ldp     x2, x3, [x9, #16]
    ldp     x4, x5, [x9, #32]
    ldp     x6, x7, [x9, #48]
    smc     #0
    ldr     x9, [sp, #16]
    stp     x0, x1, [x9]
    stp     x2, x3, [x9, #16]
    stp     x4, x5, [x9, #32]
    stp     x6, x7, [x9, #48]
    ldp     x29, x30, [sp], #32
    ret
