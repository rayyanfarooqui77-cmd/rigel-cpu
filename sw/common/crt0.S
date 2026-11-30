/* Rigel-1 startup code. All 48 harts start here at 0x80000000.
   Every hart clears its own share of .bss (in parallel), then all harts
   meet at a boot barrier and call main(). When hart 0 returns from main,
   its return value is written to the EXIT register (0 = pass). Other harts
   park in WFI. */

    .section .text.init, "ax"
    .globl _start
_start:
    csrr    a0, mhartid
    la      t0, rg_trap_entry
    csrw    mtvec, t0
    la      sp, __stack_top
    slli    t1, a0, 14              /* 16 KiB stack per hart */
    sub     sp, sp, t1

    li      t2, 0x10000010          /* SYSCTRL NUM_HARTS */
    ld      t2, 0(t2)
    la      t3, __bss_start
    la      t4, __bss_end
    sub     t5, t4, t3              /* .bss bytes (multiple of 64) */
    srli    t5, t5, 6               /* lines */
    add     t5, t5, t2
    addi    t5, t5, -1
    divu    t5, t5, t2              /* lines per hart, rounded up */
    slli    t5, t5, 6               /* bytes per hart */
    mul     t6, t5, a0
    add     t6, t3, t6              /* my first byte */
    add     t1, t6, t5              /* my end */
    bleu    t1, t4, 1f
    mv      t1, t4
1:  bgeu    t6, t1, 2f
    sd      zero, 0(t6)
    addi    t6, t6, 8
    j       1b
2:  fence   rw, rw
    la      t0, rg_boot_count       /* boot barrier */
    li      t1, 1
    amoadd.w zero, t1, (t0)
3:  lw      t1, 0(t0)
    bltu    t1, t2, 3b
    fence   rw, rw

    csrr    a0, mhartid
    call    main
    csrr    t0, mhartid
    bnez    t0, 6f
    li      t1, 0x10000000
    sd      a0, 0(t1)               /* EXIT <- main() return value */
6:  wfi
    j       6b

/* Trap entry: save all registers, call rg_trap_handler(cause, epc, tval,
   frame) which returns the PC to resume at, restore, mret. */
    .section .text
    .align  4
    .globl  rg_trap_entry
rg_trap_entry:
    addi    sp, sp, -256
    sd      x1,   8(sp)
    sd      x3,  24(sp)
    sd      x4,  32(sp)
    sd      x5,  40(sp)
    sd      x6,  48(sp)
    sd      x7,  56(sp)
    sd      x8,  64(sp)
    sd      x9,  72(sp)
    sd      x10, 80(sp)
    sd      x11, 88(sp)
    sd      x12, 96(sp)
    sd      x13, 104(sp)
    sd      x14, 112(sp)
    sd      x15, 120(sp)
    sd      x16, 128(sp)
    sd      x17, 136(sp)
    sd      x18, 144(sp)
    sd      x19, 152(sp)
    sd      x20, 160(sp)
    sd      x21, 168(sp)
    sd      x22, 176(sp)
    sd      x23, 184(sp)
    sd      x24, 192(sp)
    sd      x25, 200(sp)
    sd      x26, 208(sp)
    sd      x27, 216(sp)
    sd      x28, 224(sp)
    sd      x29, 232(sp)
    sd      x30, 240(sp)
    sd      x31, 248(sp)
    csrr    a0, mcause
    csrr    a1, mepc
    csrr    a2, mtval
    mv      a3, sp
    call    rg_trap_handler
    csrw    mepc, a0
    ld      x1,   8(sp)
    ld      x3,  24(sp)
    ld      x4,  32(sp)
    ld      x5,  40(sp)
    ld      x6,  48(sp)
    ld      x7,  56(sp)
    ld      x8,  64(sp)
    ld      x9,  72(sp)
    ld      x10, 80(sp)
    ld      x11, 88(sp)
    ld      x12, 96(sp)
    ld      x13, 104(sp)
    ld      x14, 112(sp)
    ld      x15, 120(sp)
    ld      x16, 128(sp)
    ld      x17, 136(sp)
    ld      x18, 144(sp)
    ld      x19, 152(sp)
    ld      x20, 160(sp)
    ld      x21, 168(sp)
    ld      x22, 176(sp)
    ld      x23, 184(sp)
    ld      x24, 192(sp)
    ld      x25, 200(sp)
    ld      x26, 208(sp)
    ld      x27, 216(sp)
    ld      x28, 224(sp)
    ld      x29, 232(sp)
    ld      x30, 240(sp)
    ld      x31, 248(sp)
    addi    sp, sp, 256
    mret

    .section .data
    .align  6
    .globl  rg_boot_count
rg_boot_count:
    .word   0
    .align  6
