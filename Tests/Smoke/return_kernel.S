/*
 * Stands in for live Linux in bringup_smoke.py. Prints "RETURNED EL<n>",
 * then the log and the snapshot header found in its initramfs, on QEMU's
 * PL011, and powers off.
 */
.macro PUT c
    mov     w10, #\c
    str     w10, [x9]
.endm

.text
.global _start
_start:
    b       start
    .word   0
    .quad   0
    .quad   4096
    .quad   0xa
    .quad   0, 0, 0
    .ascii  "ARMd"
    .word   0

start:
    movz    x9, #0x900, lsl #16
    cbnz    x1, bad
    adr     x11, banner
    bl      puts
    mrs     x12, CurrentEL
    lsr     x12, x12, #2
    add     w10, w12, #48
    str     w10, [x9]
    PUT     10

    ldr     w1, [x0, #8]
    rev     w1, w1
    add     x1, x0, x1              /* structure block */
    ldr     w2, [x0, #12]
    rev     w2, w2
    add     x2, x0, x2              /* strings */
next:
    ldr     w3, [x1], #4
    rev     w3, w3
    cmp     w3, #1
    b.eq    node
    cmp     w3, #3
    b.eq    prop
    cmp     w3, #2
    b.eq    next
    cmp     w3, #4
    b.eq    next
    b       bad
node:
    ldrb    w3, [x1], #1
    cbnz    w3, node
align:
    add     x1, x1, #3
    and     x1, x1, #~3
    b       next
prop:
    ldp     w4, w5, [x1], #8
    rev     w4, w4
    rev     w5, w5
    add     x5, x2, x5
    adr     x6, wanted
cmp_name:
    ldrb    w7, [x5], #1
    ldrb    w8, [x6], #1
    cmp     w7, w8
    b.ne    skip
    cbnz    w7, cmp_name
    ldp     w13, w14, [x1]
    rev     w13, w13
    rev     w14, w14
    orr     x13, x14, x13, lsl #32
    b       found
skip:
    add     x1, x1, x4
    b       align

found:
    /* The stand-in initramfs is 4 bytes, and the log follows a 132-byte
     * header. The snapshot follows the 64 KiB log and another header. */
    add     x11, x13, #136
    mov     x14, x11
    bl      puts
    add     x11, x14, #0x10000
    add     x11, x11, #132
    mov     w15, #12
1:  ldrb    w10, [x11], #1
    cbz     w10, off
    cmp     w10, #10
    mov     w16, #32
    csel    w10, w16, w10, eq
    str     w10, [x9]
    subs    w15, w15, #1
    b.ne    1b
    PUT     10
    b       off
bad:
    PUT     63
off:
    ldr     x0, =0x84000008
    mrs     x12, CurrentEL
    cmp     x12, #8
    b.eq    2f
    hvc     #0
2:  smc     #0
3:  b       3b

puts:
    ldrb    w10, [x11], #1
    cbz     w10, 1f
    str     w10, [x9]
    b       puts
1:  ret

.ltorg
banner: .asciz "RETURNED EL"
wanted: .asciz "linux,initrd-start"
