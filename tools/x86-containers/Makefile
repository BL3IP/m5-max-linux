CC ?= gcc
OBJCOPY ?= objcopy
# below 2^47 for x86-64; 32-bit programs have their own 4 GB already
base-x86_64 = 0x800000000000
base-i386 =

all: start-hook-x86_64 start-hook-i386

start-hook-%: start-hook.c start-hook.ld
	$(CC) -Wall -Wextra -Werror -Os -std=gnu11 -ffreestanding -fno-stack-protector -fno-builtin -fpie -mbranch-protection=standard -mgeneral-regs-only \
		-DGUEST_BASE='"$(base-$*)"' -nostdlib -static -Wl,--build-id=none,-T,start-hook.ld -o $@.elf start-hook.c
	$(OBJCOPY) -O binary -j .all $@.elf $@
	rm $@.elf
clean:
	rm -f start-hook-x86_64 start-hook-i386
