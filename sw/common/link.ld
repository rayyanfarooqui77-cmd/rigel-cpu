/* Rigel-1 bare-metal linker script: everything lives in DRAM at 0x80000000.
   Each hart gets a 16 KiB stack carved from the top of DRAM. */
OUTPUT_ARCH("riscv")
ENTRY(_start)

MEMORY
{
  DRAM (rwx) : ORIGIN = 0x80000000, LENGTH = 16M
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

  /DISCARD/ : { *(.comment) *(.note*) *(.eh_frame*) }
}
