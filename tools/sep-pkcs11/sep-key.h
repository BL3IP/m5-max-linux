/* SPDX-License-Identifier: GPL-2.0 WITH Linux-syscall-note OR MIT */
/*
 * The part of /dev/sep-key that this module uses, copied from
 * include/uapi/linux/apple-sep.h of github.com/aurora-silicon/linux because
 * distributions do not ship that header.
 */
#ifndef SEP_KEY_H
#define SEP_KEY_H

#include <linux/ioctl.h>
#include <linux/types.h>

#define SEP_KEY_DEVICE     "/dev/sep-key"
#define SEP_KEY_HANDLE_MAX 2048
#define SEP_KEY_PUB_LEN    65	/* uncompressed point, 04 || X || Y */
#define SEP_KEY_DIGEST_LEN 32
#define SEP_KEY_SIG_MAX    72	/* DER SEQUENCE { INTEGER r, INTEGER s } */

/* CREATE returns public_key and handle, PUBLIC takes a handle and returns public_key. */
struct sep_key_create {
	__u32 flags;		/* 0: no fingerprint, no password */
	__u32 handle_len;
	__u8  public_key[SEP_KEY_PUB_LEN];
	__u8  reserved[3];
	__u8  handle[SEP_KEY_HANDLE_MAX];
};

struct sep_key_sign {
	__u32 flags;
	__u32 handle_len;
	__u8  digest[SEP_KEY_DIGEST_LEN];
	__u32 sig_len;
	__u8  signature[SEP_KEY_SIG_MAX];
	__u8  handle[SEP_KEY_HANDLE_MAX];
};

#define SEP_KEY_CREATE _IOWR(0xB1, 0x21, struct sep_key_create)
#define SEP_KEY_SIGN   _IOWR(0xB1, 0x22, struct sep_key_sign)
#define SEP_KEY_PUBLIC _IOWR(0xB1, 0x23, struct sep_key_create)

_Static_assert(sizeof(struct sep_key_create) == 2124, "sep_key_create ABI");
_Static_assert(sizeof(struct sep_key_sign) == 2164, "sep_key_sign ABI");

#endif
