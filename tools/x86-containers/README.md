# x86-64 containers on a Mac with 16 KB pages

Fedora's `qemu-user-static-x86` runs x86 programs and containers, but the official images of Redis, Node, Go and MariaDB crash with it on Macs. This package makes them run.

```
sudo dnf install ./m5-x86-containers-1.0-1*.aarch64.rpm
podman run --rm --platform linux/amd64 docker.io/library/node:slim node -p process.arch    # x64
m5-x86 status     # is it in use?
m5-x86 test       # runs eleven official images, about 2.5 GB to fetch
sudo dnf remove m5-x86-containers
```

It needs [Aurora's kernel](https://github.com/aurora-silicon/linux), which can give single programs 4 KB pages. That is on by default in the current ones; `user4k=off` turns it off.

## What goes wrong without it

- **Pages.** x86 programs count on pages of 4 KB, the Mac's kernel uses 16 KB. QEMU then can't put every piece of a library in place: `failed to map segment from shared object`. It also can't protect a single 4 KB page, so guard pages don't guard. Node, MariaDB and Go fail because of the pages.
- **Addresses.** An x86-64 computer hands out addresses below 2^47. Under QEMU the programs get higher ones, and those that use the upper bits for themselves crash. Redis fails because of this, through its memory manager jemalloc. A virtual machine with a 4 KB kernel has this fault too.

QEMU knows both: [#2560](https://gitlab.com/qemu-project/qemu/-/issues/2560), [#3410](https://gitlab.com/qemu-project/qemu/-/issues/3410).

## What it does

It copies Fedora's QEMU and puts a [start hook](start-hook.c) of about 800 bytes in front. The hook asks the kernel for 4 KB pages, starts QEMU again and adds QEMU's own option `-B 0x800000000000`, which moves the addresses below 2^47. QEMU's code stays as it is.

- After every update of Fedora's QEMU, dnf makes the copy again. If that ever fails, Fedora's own QEMU is used, and `m5-x86 status` says so.
- The copy is registered for x86-64 and 32-bit x86 programs only. Fedora's files and arm64 containers don't change, and there is no SELinux policy and no service. 32-bit programs each log one refused `mmap_zero` request, with Fedora's QEMU alone too. They run all the same: QEMU tries the lowest address the kernel offers, SELinux refuses it, and QEMU takes another ([fedora-aurora#1197](https://github.com/aurora-silicon/fedora-aurora/issues/1197)). `sysctl vm.mmap_min_addr=65536` ends the messages.
- It works for podman with and without root, `podman build`, and x86 programs outside containers.

## Results

Official images, each doing some real work (`m5-x86 test`), on a MacBook Pro M5 Max: podman 6.2.1 without root, SELinux enforcing, QEMU 11.1.3. With this package the result was the same on two of Aurora's kernels, 7.3.0-80 and 7.3.0-95, and after a restart; Fedora's QEMU alone was tried on 7.3.0-95.

| Image | Fedora's QEMU alone | with this package |
|---|---|---|
| redis | ❌ crashes | ✅ |
| node:slim | ❌ doesn't start | ✅ |
| golang:alpine | ❌ crashes | ✅ |
| mariadb:lts | ❌ doesn't start | ✅ |
| postgres:alpine, python:slim, nginx:alpine, eclipse-temurin:21-jdk-alpine, ruby:alpine, php:cli-alpine | not retested on the M5, ✅ in a virtual machine | ✅ |
| alpine for 32-bit x86 | not retested on the M5, ✅ in a virtual machine | ✅ |

`memtest` has 33 checks. On the M5, 11 are right with Fedora's QEMU alone and 32 with this package, on both kernels. An x86 computer gets 33, and 32 when the same program runs under QEMU there: the missing one is `MAP_32BIT`, see the limits.

Speed on the same Mac with 7.3.0-95, x86-64 image with this package against the arm64 image of the same program, medians of five runs:

| | arm64 | x86-64 |
|---|---|---|
| Node: container started and one line printed | 256 ms | 622 ms |
| Node: a loop with 300 million steps | 1.1 s | 3.6 s |
| Node: make and sort 2 million JSON strings | 0.17 s | 3.7 s |
| Redis: GET requests a second | 267,738 | 118,694 |
| Redis: SET requests a second | 263,852 | 96,805 |

In the Redis test the client runs in the same container, so for x86-64 both sides are translated.

## Limits

- QEMU ignores `MAP_32BIT`, with and without this package, on x86 computers too. A program that insists on addresses below 2 GB fails.
- `/proc` has to be mounted. Without it, programs keep the 16 KB pages.
- Memory in 2 MB pages (hugetlb) isn't tested; the kernel's 4 KB mode [doesn't fully support it yet](https://github.com/aurora-silicon/linux/blob/main/Documentation/arch/arm64/user4k.rst).
- QEMU translates every instruction. Use arm64 images where they exist.

## Build it

```
mkdir -p ~/rpmbuild/SOURCES; v=1.0; git archive --prefix=m5-x86-containers-$v/ HEAD:tools/x86-containers | gzip > ~/rpmbuild/SOURCES/m5-x86-containers-$v.tar.gz
rpmbuild -bb tools/x86-containers/m5-x86-containers.spec
```

`memtest.c` checks what x86 programs expect from memory calls (`x86_64-linux-gnu-gcc -O2 -static -pthread memtest.c`). On an x86 computer all 33 checks are right.

## Other ways

| Way | Containers | Why not |
|---|---|---|
| [muvm](https://github.com/AsahiLinux/muvm) with FEX, a small virtual machine with a 4 KB kernel | no | [podman doesn't run in it](https://github.com/AsahiLinux/muvm/issues/199) |
| 4 KB virtual machine with podman and QEMU | partly | cures the pages, not the addresses: Redis still crashes |
| [Aurora's FEX](https://github.com/aurora-silicon/fex) | not as packaged | made for programs and games on the Mac itself. Its package needs libraries and a server that x86 images don't have |
| box64 | experimental | needs a static build of its own, which its authors call ["highly experimental"](https://github.com/ptitSeb/box64/blob/main/docs/COMPILE.md) |
