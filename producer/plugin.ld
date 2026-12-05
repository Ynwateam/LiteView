OUTPUT_FORMAT("elf64-littleaarch64", "elf64-bigaarch64", "elf64-littleaarch64")
OUTPUT_ARCH(aarch64)
ENTRY(_start)

PHDRS
{
    code    PT_LOAD FLAGS(5); /* R | X */
    rodata  PT_LOAD FLAGS(4); /* R */
    data    PT_LOAD FLAGS(6); /* R | W */
    dynamic PT_DYNAMIC FLAGS(6);
}

SECTIONS
{
    . = 0x0;

    .text : {
        KEEP(*(.text.crt0))
        *(.text*)
        *(.plt)
        . = ALIGN(8);
    } :code = 0

    . = ALIGN(0x1000);

    .hash          : { *(.hash) } :rodata
    .gnu.hash      : { *(.gnu.hash) } :rodata
    .dynsym        : { *(.dynsym) } :rodata
    .dynstr        : { *(.dynstr) } :rodata
    .rela.plt      : { *(.rela.plt) } :rodata
    .rela.dyn      : { *(.rela.dyn) } :rodata
    .rodata        : { *(.rodata*) } :rodata
    .eh_frame_hdr  : { *(.eh_frame_hdr) } :rodata
    .eh_frame      : { *(.eh_frame) } :rodata

    . = ALIGN(0x1000);

    .dynamic       : { *(.dynamic) } :data :dynamic
    .got           : { *(.got) } :data
    .got.plt       : { *(.got.plt) } :data
    .data          : { *(.data*) } :data

    . = ALIGN(8);
    __bss_start = .;
    .bss (NOLOAD) : {
        *(.bss*)
        *(COMMON)
    } :data
    . = ALIGN(0x1000);
    __bss_end = .;

    /DISCARD/ : { *(.comment) *(.note*) *(.ARM.attributes) }
}
