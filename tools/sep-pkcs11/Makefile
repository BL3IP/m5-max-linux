# SPDX-License-Identifier: MIT
CFLAGS ?= -O2 -g -D_FORTIFY_SOURCE=3 -fstack-protector-strong
LIBDIR ?= /usr/local/lib64
MODULE := libapple-sep-pkcs11.so
# -fexceptions: release the lock when a thread is cancelled in here
FLAGS := -std=gnu23 -Wall -Wextra -fexceptions $(shell pkg-config --cflags p11-kit-1)

$(MODULE): sep-pkcs11.c sep-key.h
	$(CC) $(CFLAGS) $(FLAGS) -fPIC -fvisibility=hidden -shared -Wl,-z,relro,-z,now -o $@ $< $(LDFLAGS) -lcrypto

# The test includes the module, so the sanitizers see both.
test-module: test-module.c sep-pkcs11.c sep-key.h
	$(CC) -O1 -g -fsanitize=address,undefined -fno-sanitize-recover=all $(FLAGS) -o $@ $< -lcrypto

# Needs the enclave, sudo and the group sep-key. Uses its own folders and deletes its keys.
check: $(MODULE) test-module
	sudo ./test-module
	./test-tools.sh ./$(MODULE)

install: $(MODULE)
	install -Dm755 $(MODULE) $(DESTDIR)$(LIBDIR)/$(MODULE)

clean:
	$(RM) $(MODULE) test-module

.PHONY: check install clean
