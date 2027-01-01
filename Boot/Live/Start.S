/* Linux AArch64 entry and system call gate for the capture helper. */
.text
.align 2
.global _start
_start:
    mov     x0, sp
    mov     x29, xzr
    mov     x30, xzr
    bl      helper_main
    mov     x8, #93
    svc     #0

.global helper_syscall
helper_syscall:
    mov     x8, x0
    mov     x0, x1
    mov     x1, x2
    mov     x2, x3
    mov     x3, x4
    mov     x4, x5
    mov     x5, x6
    svc     #0
    ret

.global helper_memory
helper_memory:
    adrp    x0, helper_arena
    add     x0, x0, :lo12:helper_arena
    ret

.section .bss
.align 4
.global helper_arena
helper_arena:
    .skip 131072
