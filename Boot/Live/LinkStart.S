/* Linux AArch64 entry, system call gate, and register access for linkd. */
.text
.align 2
.global _start
_start:
    mov     x0, sp
    mov     x29, xzr
    mov     x30, xzr
    bl      link_main
    mov     x8, #94
    svc     #0

.global link_syscall
link_syscall:
    mov     x8, x0
    mov     x0, x1
    mov     x1, x2
    mov     x2, x3
    mov     x3, x4
    mov     x4, x5
    mov     x5, x6
    svc     #0
    ret

/* Device registers need single, exactly sized accesses. */
.global link_read32
link_read32:
    ldr     w0, [x0]
    dmb     oshld
    ret

.global link_write32
link_write32:
    dmb     oshst
    str     w1, [x0]
    dsb     st
    ret
