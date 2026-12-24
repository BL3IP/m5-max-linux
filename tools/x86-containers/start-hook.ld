ENTRY(start)
SECTIONS
{
	. = 0;
	.all : { *(.start) *(.text .text.*) *(.rodata .rodata.*) }
	/DISCARD/ : { *(.comment) *(.note*) *(.eh_frame*) }
	ASSERT(SIZEOF(.got) == 0, "the hook must not need relocations")
	.got : { *(.got .got.*) }
	.data : { *(.data .data.* .bss .bss.*) }
	ASSERT(SIZEOF(.data) == 0, "the hook must not have data")
}
