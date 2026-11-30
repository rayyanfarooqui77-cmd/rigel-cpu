/* Rigel-1.1 FPGA linker script: 128 KiB of block-RAM main memory at
   0x80000000. Each hart gets a 16 KiB stack carved from the top, so with the
   default 2-core FPGA build (4 harts) the program, data and .bss must fit in
   the lower 64 KiB. */
OUTPUT_ARCH("riscv")
ENTRY(_start)

MEMORY
{
  DRAM (rwx) : ORIGIN = 0x80000000, LENGTH = 128K
}

SECTIONS
{
  .text : {
    KEEP(*(.text.init))
    *(.text .text.*)
  } > DRAM

  .rodata : ALIGN(8) {
    *(.rodata .rodata.* .srodata .srodata.*)
  } > DRAM

  .data : ALIGN(64) {
    *(.data .data.* .sdata .sdata.*)
  } > DRAM

  .bss (NOLOAD) : ALIGN(64) {
    __bss_start = .;
    *(.bss .bss.* .sbss .sbss.* COMMON)
    . = ALIGN(64);
    __bss_end = .;
  } > DRAM

  . = ALIGN(64);
  __heap_start = .;
  __stack_top = ORIGIN(DRAM) + LENGTH(DRAM);
  ASSERT(__heap_start <= __stack_top - 0x10000, "program too large for the FPGA build")

  /DISCARD/ : { *(.comment) *(.note*) *(.eh_frame*) }
}
