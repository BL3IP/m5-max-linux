// SPDX-License-Identifier: MIT
/*
 * PKCS#11 module for P-256 keys that live in the Secure Enclave of a Mac
 * (/dev/sep-key of the Aurora kernels).
 *
 * One slot. The enclave makes the keys and signs. A key file holds the name of
 * the key and the record that the enclave wrapped; the private key is never in
 * this process.
 *
 * A PIN is optional. Keys that are made after C_Login have their record sealed
 * with it, so that the file alone does not sign. While somebody is logged in,
 * the PIN and an open record are only in a page of memfd_secret(), which the
 * kernel keeps out of its own map: reading it from outside fails for root too.
 */
#define _GNU_SOURCE
#include <dirent.h>
#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <pthread.h>
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/ioctl.h>
#include <sys/mman.h>
#include <sys/random.h>
#include <sys/stat.h>
#include <sys/syscall.h>
#include <unistd.h>

#include <openssl/evp.h>
#include <p11-kit/pkcs11.h>

#include "sep-key.h"

#define ID_MAX       32
#define LABEL_MAX    64
#define SESSIONS_MAX 256
#define SIG_LEN      64		/* r || s */
#define MAGIC        "SEPP11\0\1"
#define MAGIC_SEALED "SEPP11\0\2"
#define PIN_MIN      4
#define PIN_MAX      64

/* In front of a record that is sealed with a PIN: AES-256-GCM, its key from scrypt. */
struct seal {
	uint8_t point[SEP_KEY_PUB_LEN];
	uint8_t salt[16];
	uint8_t tag[16];
};

/* A key file. Only bytes, so there is no padding and no byte order. */
struct record {
	uint8_t magic[8];
	uint8_t id_len;
	uint8_t label_len;
	uint8_t id[ID_MAX];
	uint8_t label[LABEL_MAX];
	union {					/* to the end of the file */
		uint8_t handle[SEP_KEY_HANDLE_MAX];
		struct {
			struct seal seal;
			uint8_t sealed[SEP_KEY_HANDLE_MAX];
		};
	};
};
#define RECORD_HEADER offsetof(struct record, handle)
#define SEALED_HEADER offsetof(struct record, sealed)

struct key {
	struct key *next;
	CK_ULONG serial;		/* never used twice, so an old object handle cannot name a new key */
	bool seen;
	char name[2 * ID_MAX + 1];	/* of the file: the id in hex */
	size_t size;			/* of the file */
	struct record rec;
	uint8_t point[2 + SEP_KEY_PUB_LEN];	/* DER OCTET STRING */
};

struct session {
	bool open, writable;
	CK_OBJECT_HANDLE signing;	/* 0: no signature started */
	CK_OBJECT_HANDLE *found;	/* NULL: no search started */
	CK_ULONG found_count, found_next;
};

static pthread_mutex_t lock = PTHREAD_MUTEX_INITIALIZER;
static pid_t owner;			/* the process that called C_Initialize, 0: none */
static struct session sessions[SESSIONS_MAX];
static struct key *keys;
static CK_ULONG last_serial;

/* NULL: nobody is logged in. */
static struct secret {
	size_t pin_len;
	uint8_t pin[PIN_MAX];
	uint8_t salt[16], key[32];	/* the last key that was made from the PIN, and for which file */
	struct sep_key_sign sign;
} *secret;

static void take_lock(void) { pthread_mutex_lock(&lock); }
static void drop_lock(void) { pthread_mutex_unlock(&lock); }
static void leave(int *unused) { (void)unused; drop_lock(); }

#define ENTER() \
	__attribute__((cleanup(leave))) int entered = 0; \
	(void)entered; \
	take_lock(); \
	if (!owner) \
		return CKR_CRYPTOKI_NOT_INITIALIZED

#define ENTER_SESSION(s, handle) \
	ENTER(); \
	struct session *s = find_session(handle); \
	if (!s) \
		return CKR_SESSION_HANDLE_INVALID

/* PKCS#11 has no code for "only root may do that", so say it. */
static void complain(const char *what)
{
	fprintf(stderr, "sep-pkcs11: %s: %m\n", what);
}

static struct session *find_session(CK_SESSION_HANDLE h)
{
	return h >= 1 && h <= SESSIONS_MAX && sessions[h - 1].open ? &sessions[h - 1] : NULL;
}

static void logout(void)
{
	/* The page is not copied by fork(): a child only forgets the address. */
	if (secret && owner == getpid()) {
		explicit_bzero(secret, sizeof(*secret));
		munmap(secret, sizeof(*secret));
	}
	secret = NULL;
}

static bool logged_in(void) { return secret && owner == getpid(); }

/* Closing the last session ends the login. */
static void close_session(struct session *s)
{
	free(s->found);
	*s = (struct session){ 0 };
	for (size_t i = 0; i < SESSIONS_MAX; i++)
		if (sessions[i].open)
			return;
	logout();
}

/* ---------- the enclave ---------- */

static bool sep_call(const char *what, unsigned long request, void *arg)
{
	int fd = open(SEP_KEY_DEVICE, O_RDWR | O_CLOEXEC);
	bool ok = fd >= 0 && ioctl(fd, request, arg) == 0;

	if (!ok)
		complain(what);
	if (fd >= 0)
		close(fd);
	return ok;
}

static void set_point(struct key *k, const uint8_t point[SEP_KEY_PUB_LEN])
{
	k->point[0] = 0x04;
	k->point[1] = SEP_KEY_PUB_LEN;
	memcpy(k->point + 2, point, SEP_KEY_PUB_LEN);
}

/* DER SEQUENCE { INTEGER r, INTEGER s } to the fixed length that PKCS#11 wants. */
static bool der_to_raw(const uint8_t *der, size_t len, uint8_t raw[SIG_LEN])
{
	const uint8_t *p = der + 2, *end = der + len;

	if (len < 2 || der[0] != 0x30 || der[1] != len - 2)
		return false;
	memset(raw, 0, SIG_LEN);
	for (int i = 1; i <= 2; i++) {
		size_t n;

		if (end - p < 2 || p[0] != 0x02)
			return false;
		n = p[1];
		p += 2;
		if (n == 0 || n > (size_t)(end - p))
			return false;
		if (n == 33 && p[0] == 0) {
			p++;
			n--;
		}
		if (n > 32)
			return false;
		memcpy(raw + 32 * i - n, p, n);
		p += n;
	}
	return p == end;
}

/* ---------- PIN ---------- */

static struct secret *secret_page(void)
{
	int fd = syscall(SYS_memfd_secret, O_CLOEXEC);
	struct secret *page = MAP_FAILED;

	if (fd >= 0 && ftruncate(fd, sizeof(*page)) == 0)
		page = mmap(NULL, sizeof(*page), PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0);
	if (page != MAP_FAILED && madvise(page, sizeof(*page), MADV_DONTFORK) != 0) {
		munmap(page, sizeof(*page));
		page = MAP_FAILED;
	}
	if (page == MAP_FAILED)
		complain("memfd_secret");
	if (fd >= 0)
		close(fd);	/* root could take the descriptor and map it */
	return page == MAP_FAILED ? NULL : page;
}

static bool is_sealed(const struct key *k)
{
	return !memcmp(k->rec.magic, MAGIC_SEALED, sizeof(k->rec.magic));
}

/* Seals out->handle into the record of a key, or opens it. The PIN has to be in the secret page. */
static bool seal(struct key *k, struct sep_key_sign *out, bool close_it)
{
	static const uint8_t nonce[12];		/* each salt gives a key that seals one record */
	EVP_CIPHER_CTX *c = EVP_CIPHER_CTX_new();
	struct seal *head = &k->rec.seal;
	int n;
	bool ok = c && (!memcmp(secret->salt, head->salt, sizeof(head->salt)) ||
			EVP_PBE_scrypt((char *)secret->pin, secret->pin_len, head->salt, sizeof(head->salt), 1 << 15, 8, 1,
				       64 << 20, secret->key, sizeof(secret->key)) == 1) &&
		  EVP_CipherInit_ex2(c, EVP_aes_256_gcm(), secret->key, nonce, close_it, NULL) == 1 &&
		  EVP_CipherUpdate(c, NULL, &n, (uint8_t *)&k->rec, RECORD_HEADER + sizeof(head->point)) == 1;

	if (ok && close_it)
		ok = EVP_CipherUpdate(c, k->rec.sealed, &n, out->handle, out->handle_len) == 1 &&
		     EVP_CipherFinal_ex(c, k->rec.sealed + n, &n) == 1 &&
		     EVP_CIPHER_CTX_ctrl(c, EVP_CTRL_AEAD_GET_TAG, sizeof(head->tag), head->tag) == 1;
	else if (ok)
		ok = EVP_CipherUpdate(c, out->handle, &n, k->rec.sealed, k->size - SEALED_HEADER) == 1 &&
		     EVP_CIPHER_CTX_ctrl(c, EVP_CTRL_AEAD_SET_TAG, sizeof(head->tag), head->tag) == 1 &&
		     EVP_CipherFinal_ex(c, out->handle + n, &n) == 1;
	out->handle_len = ok ? k->size - SEALED_HEADER : 0;
	EVP_CIPHER_CTX_free(c);
	memcpy(secret->salt, head->salt, sizeof(head->salt));
	return ok;
}

/* ---------- key files ---------- */

static int open_key_dir(bool create)
{
	const char *dir = secure_getenv("SEP_PKCS11_DIR"), *home = secure_getenv("HOME");
	char path[PATH_MAX];
	int n, fd;

	n = snprintf(path, sizeof(path), "%s%s", dir ? dir : home ? home : "", dir ? "" : "/.sep-pkcs11");
	if ((!dir && !home) || n < 0 || (size_t)n >= sizeof(path)) {
		errno = EINVAL;
		complain("SEP_PKCS11_DIR or HOME");
		return -1;
	}
	if (create && mkdir(path, 0700) != 0 && errno != EEXIST) {
		complain(path);
		return -1;
	}
	/* Root must not follow a link that a user put there. */
	fd = open(path, O_RDONLY | O_DIRECTORY | O_CLOEXEC | (create ? O_NOFOLLOW : 0));
	if (fd < 0 && (create || errno != ENOENT))
		complain(path);
	return fd;
}

static void set_name(struct key *k)
{
	for (size_t i = 0; i < k->rec.id_len; i++)
		sprintf(k->name + 2 * i, "%02x", k->rec.id[i]);
}

static struct key *read_key(int dir, const char *name)
{
	struct key *k = calloc(1, sizeof(*k));
	/* O_NONBLOCK: a FIFO in the folder must not hang the program. */
	int fd = openat(dir, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC);
	ssize_t n = k && fd >= 0 ? read(fd, &k->rec, sizeof(k->rec)) : -1;
	bool ok = n > (ssize_t)RECORD_HEADER &&
		  (is_sealed(k) ? n > (ssize_t)SEALED_HEADER :
				  !memcmp(k->rec.magic, MAGIC, sizeof(k->rec.magic)) &&
				  n <= (ssize_t)(RECORD_HEADER + sizeof(k->rec.handle))) &&
		  k->rec.id_len > 0 && k->rec.id_len <= ID_MAX && k->rec.label_len <= LABEL_MAX;

	/* A copy under another name would outlive C_DestroyObject. */
	if (ok) {
		set_name(k);
		ok = !strcmp(k->name, name);
	}
	if (!ok) {
		if (n >= 0)
			errno = EBADMSG;
		complain(name);
	}
	if (fd >= 0)
		close(fd);
	if (!ok) {
		free(k);
		return NULL;
	}
	k->size = n;
	return k;
}

static bool write_key(struct key *k)
{
	int dir = open_key_dir(true), fd = -1;
	struct stat st;
	bool ok;

	if (dir < 0)
		return false;
	set_name(k);
	ok = fstat(dir, &st) == 0;
	if (ok && (st.st_mode & (S_IWGRP | S_IWOTH)))
		errno = EPERM;	/* others could swap the files */
	else if (ok)
		fd = openat(dir, k->name, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0600);
	/* Only root may create keys: hand the file to the user who owns the folder. */
	ok = fd >= 0 && (geteuid() != 0 || fchown(fd, st.st_uid, st.st_gid) == 0) &&
	     write(fd, &k->rec, k->size) == (ssize_t)k->size && fsync(fd) == 0 && fsync(dir) == 0;
	if (!ok) {
		complain(k->name);
		if (fd >= 0)
			unlinkat(dir, k->name, 0);
	}
	if (fd >= 0)
		close(fd);
	close(dir);
	return ok;
}

static void add_key(struct key *k)
{
	k->serial = ++last_serial;
	k->next = keys;
	keys = k;
}

static bool same_file(const struct key *a, const struct key *b)
{
	return a->size == b->size && !memcmp(&a->rec, &b->rec, a->size);
}

/* Bring the list in line with the folder; keys that did not change keep their handles. */
static void read_keys(void)
{
	int fd = open_key_dir(false);
	DIR *dir = fd >= 0 ? fdopendir(fd) : NULL;
	struct dirent *e;

	for (struct key *k = keys; k; k = k->next)
		k->seen = false;
	while (dir && (e = readdir(dir))) {
		struct sep_key_create req = { 0 };
		struct key *k, *old = keys;

		if (e->d_name[0] == '.' || !(k = read_key(fd, e->d_name)))
			continue;
		while (old && !same_file(old, k))
			old = old->next;
		if (old) {
			old->seen = true;
			free(k);
			continue;
		}
		if (is_sealed(k)) {
			memcpy(req.public_key, k->rec.seal.point, SEP_KEY_PUB_LEN);
		} else {
			req.handle_len = k->size - RECORD_HEADER;
			memcpy(req.handle, k->rec.handle, req.handle_len);
			if (!sep_call(k->name, SEP_KEY_PUBLIC, &req)) {
				free(k);
				continue;
			}
		}
		set_point(k, req.public_key);
		k->seen = true;
		add_key(k);
	}
	if (dir)
		closedir(dir);
	else if (fd >= 0)
		close(fd);
	for (struct key **p = &keys; *p;) {
		struct key *k = *p;

		if (k->seen) {
			p = &k->next;
		} else {
			*p = k->next;
			free(k);
		}
	}
}

static struct key *sealed_key(void)
{
	struct key *k;

	read_keys();
	for (k = keys; k && !is_sealed(k); k = k->next)
		;
	return k;
}

/* ---------- objects ---------- */

/* Every key is two objects: 2 * serial is the public key, 2 * serial + 1 the private key. */
#define PUBLIC_OBJECT(k)  ((k)->serial * 2)
#define PRIVATE_OBJECT(k) ((k)->serial * 2 + 1)
#define IS_PRIVATE(h)     ((h) & 1)

static struct key *find_key(CK_OBJECT_HANDLE h)
{
	struct key *k = keys;

	while (k && k->serial != h / 2)
		k = k->next;
	return k;
}

#define UNKNOWN   ((CK_ULONG)-1)
#define SENSITIVE ((CK_ULONG)-2)
#define VALUE(x)  (*value = &(x), sizeof(x))

static const uint8_t p256[] = { 0x06, 0x08, 0x2a, 0x86, 0x48, 0xce, 0x3d, 0x03, 0x01, 0x07 };

/* Points *value to an attribute and returns its length, or UNKNOWN or SENSITIVE. */
static CK_ULONG attribute(const struct key *k, bool private, CK_ATTRIBUTE_TYPE type, const void **value)
{
	static const CK_OBJECT_CLASS public_class = CKO_PUBLIC_KEY, private_class = CKO_PRIVATE_KEY;
	static const CK_MECHANISM_TYPE generated_by = CKM_EC_KEY_PAIR_GEN;
	static const CK_KEY_TYPE ec = CKK_EC;
	static const CK_BBOOL yes = CK_TRUE, no = CK_FALSE;

	switch (type) {
	case CKA_CLASS:
		return private ? VALUE(private_class) : VALUE(public_class);
	case CKA_KEY_TYPE:
		return VALUE(ec);
	case CKA_KEY_GEN_MECHANISM:
		return VALUE(generated_by);
	case CKA_EC_PARAMS:
		return VALUE(p256);
	case CKA_ID:
		*value = k->rec.id;
		return k->rec.id_len;
	case CKA_LABEL:
		*value = k->rec.label;
		return k->rec.label_len;
	case CKA_TOKEN:
	case CKA_LOCAL:
		return VALUE(yes);
	case CKA_MODIFIABLE:
	case CKA_DERIVE:
		return VALUE(no);
	case CKA_PRIVATE:
	case CKA_DESTROYABLE:	/* the private key takes the public key with it */
		return private ? VALUE(yes) : VALUE(no);
	}
	if (private) {
		switch (type) {
		case CKA_SIGN:
		case CKA_SENSITIVE:
		case CKA_ALWAYS_SENSITIVE:
		case CKA_NEVER_EXTRACTABLE:
			return VALUE(yes);
		case CKA_EXTRACTABLE:
		case CKA_DECRYPT:
		case CKA_UNWRAP:
		case CKA_SIGN_RECOVER:
		case CKA_ALWAYS_AUTHENTICATE:
		case CKA_WRAP_WITH_TRUSTED:
			return VALUE(no);
		case CKA_VALUE:
			return SENSITIVE;
		}
	} else {
		switch (type) {
		case CKA_EC_POINT:
			return VALUE(k->point);
		case CKA_VERIFY:
			return VALUE(yes);
		case CKA_ENCRYPT:
		case CKA_WRAP:
		case CKA_VERIFY_RECOVER:
		case CKA_TRUSTED:
			return VALUE(no);
		}
	}
	return UNKNOWN;
}

static bool matches(const struct key *k, bool private, const CK_ATTRIBUTE *t, CK_ULONG count)
{
	for (; count; count--, t++) {
		const void *value;
		CK_ULONG len = attribute(k, private, t->type, &value);

		if (len == UNKNOWN || len == SENSITIVE || len != t->ulValueLen ||
		    (len && (!t->pValue || memcmp(value, t->pValue, len) != 0)))
			return false;
	}
	return true;
}

/* A name that is too long is not taken, and matches() then refuses the template. */
static void take_name(struct key *k, const CK_ATTRIBUTE *t, CK_ULONG count)
{
	for (; count; count--, t++) {
		if (!t->pValue || !t->ulValueLen)
			continue;
		if (t->type == CKA_ID && t->ulValueLen <= ID_MAX) {
			k->rec.id_len = t->ulValueLen;
			memcpy(k->rec.id, t->pValue, t->ulValueLen);
		} else if (t->type == CKA_LABEL && t->ulValueLen <= LABEL_MAX) {
			k->rec.label_len = t->ulValueLen;
			memcpy(k->rec.label, t->pValue, t->ulValueLen);
		}
	}
}

/* ---------- PKCS#11 ---------- */

static void reset(void)
{
	for (size_t i = 0; i < SESSIONS_MAX; i++)
		close_session(&sessions[i]);
	while (keys) {
		struct key *k = keys;

		keys = k->next;
		free(k);
	}
}

static CK_RV initialize(void *init_args)
{
	const CK_C_INITIALIZE_ARGS *args = init_args;
	static bool fork_safe;
	int own_locks = args ? !!args->CreateMutex + !!args->DestroyMutex + !!args->LockMutex + !!args->UnlockMutex : 0;

	if (own_locks % 4 || (args && args->pReserved))
		return CKR_ARGUMENTS_BAD;
	if (own_locks && !(args->flags & CKF_OS_LOCKING_OK))
		return CKR_CANT_LOCK;
	take_lock();
	__attribute__((cleanup(leave), unused)) int entered = 0;
	if (!fork_safe) {
		if (pthread_atfork(take_lock, drop_lock, drop_lock) != 0)
			return CKR_HOST_MEMORY;
		fork_safe = true;
	}
	/* The standard wants every child process to call this again. */
	if (owner == getpid())
		return CKR_CRYPTOKI_ALREADY_INITIALIZED;
	reset();
	owner = getpid();
	return CKR_OK;
}

static CK_RV finalize(void *reserved)
{
	ENTER();
	if (reserved)
		return CKR_ARGUMENTS_BAD;
	reset();
	owner = 0;
	return CKR_OK;
}

static void pad(unsigned char *field, size_t size, const char *text)
{
	memset(field, ' ', size);
	memcpy(field, text, strlen(text));
}
#define PAD(field, text) pad(field, sizeof(field), text)

static CK_RV get_info(CK_INFO *info)
{
	ENTER();
	if (!info)
		return CKR_ARGUMENTS_BAD;
	*info = (CK_INFO){ .cryptokiVersion = { 2, 40 }, .libraryVersion = { 1, 0 } };
	PAD(info->manufacturerID, "m5-max-linux");
	PAD(info->libraryDescription, "Secure Enclave keys");
	return CKR_OK;
}

static bool token_present(void)
{
	return access(SEP_KEY_DEVICE, R_OK | W_OK) == 0;
}

static CK_RV get_slot_list(CK_BBOOL only_with_token, CK_SLOT_ID *list, CK_ULONG *count)
{
	ENTER();
	CK_ULONG room, n;

	if (!count)
		return CKR_ARGUMENTS_BAD;
	room = *count;
	*count = n = !only_with_token || token_present();
	if (!list)
		return CKR_OK;
	if (room < n)
		return CKR_BUFFER_TOO_SMALL;
	if (n)
		list[0] = 0;
	return CKR_OK;
}

static CK_RV get_slot_info(CK_SLOT_ID slot, CK_SLOT_INFO *info)
{
	ENTER();
	if (slot != 0)
		return CKR_SLOT_ID_INVALID;
	if (!info)
		return CKR_ARGUMENTS_BAD;
	*info = (CK_SLOT_INFO){ .flags = CKF_HW_SLOT | (token_present() ? CKF_TOKEN_PRESENT : 0) };
	PAD(info->slotDescription, SEP_KEY_DEVICE);
	PAD(info->manufacturerID, "Apple");
	return CKR_OK;
}

static CK_RV get_token_info(CK_SLOT_ID slot, CK_TOKEN_INFO *info)
{
	ENTER();
	if (slot != 0)
		return CKR_SLOT_ID_INVALID;
	if (!info)
		return CKR_ARGUMENTS_BAD;
	if (!token_present())
		return CKR_TOKEN_NOT_PRESENT;
	*info = (CK_TOKEN_INFO){
		.flags = CKF_TOKEN_INITIALIZED |
			 (sealed_key() ? CKF_LOGIN_REQUIRED | CKF_USER_PIN_INITIALIZED : 0),
		.ulMinPinLen = PIN_MIN,
		.ulMaxPinLen = PIN_MAX,
		.ulMaxSessionCount = SESSIONS_MAX,
		.ulMaxRwSessionCount = SESSIONS_MAX,
		.ulTotalPublicMemory = CK_UNAVAILABLE_INFORMATION,
		.ulFreePublicMemory = CK_UNAVAILABLE_INFORMATION,
		.ulTotalPrivateMemory = CK_UNAVAILABLE_INFORMATION,
		.ulFreePrivateMemory = CK_UNAVAILABLE_INFORMATION,
	};
	for (size_t i = 0; i < SESSIONS_MAX; i++) {
		info->ulSessionCount += sessions[i].open;
		info->ulRwSessionCount += sessions[i].writable;
	}
	PAD(info->label, "Secure Enclave");
	PAD(info->manufacturerID, "Apple");
	PAD(info->model, "SEP");
	PAD(info->serialNumber, "1");	/* the real one would identify the Mac */
	PAD(info->utcTime, "");
	return CKR_OK;
}

static CK_RV get_mechanism_list(CK_SLOT_ID slot, CK_MECHANISM_TYPE *list, CK_ULONG *count)
{
	static const CK_MECHANISM_TYPE all[] = { CKM_EC_KEY_PAIR_GEN, CKM_ECDSA };
	ENTER();
	CK_ULONG room;

	if (slot != 0)
		return CKR_SLOT_ID_INVALID;
	if (!count)
		return CKR_ARGUMENTS_BAD;
	room = *count;
	*count = 2;
	if (!list)
		return CKR_OK;
	if (room < 2)
		return CKR_BUFFER_TOO_SMALL;
	memcpy(list, all, sizeof(all));
	return CKR_OK;
}

static CK_RV get_mechanism_info(CK_SLOT_ID slot, CK_MECHANISM_TYPE type, CK_MECHANISM_INFO *info)
{
	ENTER();
	if (slot != 0)
		return CKR_SLOT_ID_INVALID;
	if (!info)
		return CKR_ARGUMENTS_BAD;
	if (type != CKM_EC_KEY_PAIR_GEN && type != CKM_ECDSA)
		return CKR_MECHANISM_INVALID;
	*info = (CK_MECHANISM_INFO){
		.ulMinKeySize = 256,
		.ulMaxKeySize = 256,
		.flags = CKF_HW | CKF_EC_F_P | CKF_EC_NAMEDCURVE | CKF_EC_UNCOMPRESS |
			 (type == CKM_ECDSA ? CKF_SIGN : CKF_GENERATE_KEY_PAIR),
	};
	return CKR_OK;
}

static CK_RV open_session(CK_SLOT_ID slot, CK_FLAGS flags, void *application, CK_NOTIFY notify,
			  CK_SESSION_HANDLE *handle)
{
	(void)application;
	(void)notify;
	ENTER();
	if (slot != 0)
		return CKR_SLOT_ID_INVALID;
	if (!handle)
		return CKR_ARGUMENTS_BAD;
	if (!(flags & CKF_SERIAL_SESSION))
		return CKR_SESSION_PARALLEL_NOT_SUPPORTED;
	if (!token_present())
		return CKR_TOKEN_NOT_PRESENT;
	for (size_t i = 0; i < SESSIONS_MAX; i++) {
		if (sessions[i].open)
			continue;
		sessions[i].open = true;
		sessions[i].writable = flags & CKF_RW_SESSION;
		*handle = i + 1;
		return CKR_OK;
	}
	return CKR_SESSION_COUNT;
}

static CK_RV c_close_session(CK_SESSION_HANDLE handle)
{
	ENTER_SESSION(s, handle);
	close_session(s);
	return CKR_OK;
}

static CK_RV close_all_sessions(CK_SLOT_ID slot)
{
	ENTER();
	if (slot != 0)
		return CKR_SLOT_ID_INVALID;
	for (size_t i = 0; i < SESSIONS_MAX; i++)
		close_session(&sessions[i]);
	return CKR_OK;
}

static CK_RV get_session_info(CK_SESSION_HANDLE handle, CK_SESSION_INFO *info)
{
	ENTER_SESSION(s, handle);
	if (!info)
		return CKR_ARGUMENTS_BAD;
	*info = (CK_SESSION_INFO){
		.state = s->writable ? (logged_in() ? CKS_RW_USER_FUNCTIONS : CKS_RW_PUBLIC_SESSION) :
				       (logged_in() ? CKS_RO_USER_FUNCTIONS : CKS_RO_PUBLIC_SESSION),
		.flags = CKF_SERIAL_SESSION | (s->writable ? CKF_RW_SESSION : 0),
	};
	return CKR_OK;
}

static CK_RV login(CK_SESSION_HANDLE handle, CK_USER_TYPE user, unsigned char *pin, CK_ULONG pin_len)
{
	ENTER_SESSION(s, handle);
	struct key *k;

	(void)s;
	if (user != CKU_USER)
		return CKR_USER_TYPE_INVALID;
	if (logged_in())
		return CKR_USER_ALREADY_LOGGED_IN;
	if (!pin)
		return CKR_ARGUMENTS_BAD;
	if (pin_len < PIN_MIN || pin_len > PIN_MAX)
		return CKR_PIN_LEN_RANGE;
	k = sealed_key();
	secret = secret_page();
	if (!secret)
		return CKR_DEVICE_MEMORY;
	memcpy(secret->pin, pin, pin_len);
	secret->pin_len = pin_len;
	if (k && !seal(k, &secret->sign, false)) {
		logout();
		return CKR_PIN_INCORRECT;
	}
	explicit_bzero(&secret->sign, sizeof(secret->sign));
	return CKR_OK;
}

static CK_RV c_logout(CK_SESSION_HANDLE handle)
{
	ENTER_SESSION(s, handle);
	(void)s;
	if (!logged_in())
		return CKR_USER_NOT_LOGGED_IN;
	logout();
	return CKR_OK;
}

static CK_RV find_objects_init(CK_SESSION_HANDLE handle, CK_ATTRIBUTE *t, CK_ULONG count)
{
	ENTER_SESSION(s, handle);
	CK_ULONG n = 0;

	if (!t && count)
		return CKR_ARGUMENTS_BAD;
	if (s->found)
		return CKR_OPERATION_ACTIVE;
	read_keys();
	for (struct key *k = keys; k; k = k->next)
		n += 2;
	s->found = calloc(n + 1, sizeof(*s->found));	/* never NULL for an empty result */
	if (!s->found)
		return CKR_HOST_MEMORY;
	s->found_count = s->found_next = 0;
	for (struct key *k = keys; k; k = k->next) {
		if (matches(k, false, t, count))
			s->found[s->found_count++] = PUBLIC_OBJECT(k);
		if (matches(k, true, t, count))
			s->found[s->found_count++] = PRIVATE_OBJECT(k);
	}
	return CKR_OK;
}

static CK_RV find_objects(CK_SESSION_HANDLE handle, CK_OBJECT_HANDLE *out, CK_ULONG max, CK_ULONG *count)
{
	ENTER_SESSION(s, handle);
	if (!count || (!out && max))
		return CKR_ARGUMENTS_BAD;
	if (!s->found)
		return CKR_OPERATION_NOT_INITIALIZED;
	for (*count = 0; *count < max && s->found_next < s->found_count; ++*count)
		out[*count] = s->found[s->found_next++];
	return CKR_OK;
}

static CK_RV find_objects_final(CK_SESSION_HANDLE handle)
{
	ENTER_SESSION(s, handle);
	if (!s->found)
		return CKR_OPERATION_NOT_INITIALIZED;
	free(s->found);
	s->found = NULL;
	return CKR_OK;
}

static CK_RV get_attribute_value(CK_SESSION_HANDLE handle, CK_OBJECT_HANDLE object, CK_ATTRIBUTE *t,
				 CK_ULONG count)
{
	ENTER_SESSION(s, handle);
	const struct key *k = find_key(object);
	CK_RV rv = CKR_OK;

	(void)s;
	if (!k)
		return CKR_OBJECT_HANDLE_INVALID;
	if (!t && count)
		return CKR_ARGUMENTS_BAD;
	for (; count; count--, t++) {
		const void *value;
		CK_ULONG len = attribute(k, IS_PRIVATE(object), t->type, &value);

		if (len == UNKNOWN || len == SENSITIVE)
			rv = len == UNKNOWN ? CKR_ATTRIBUTE_TYPE_INVALID : CKR_ATTRIBUTE_SENSITIVE;
		else if (t->pValue && t->ulValueLen < len)
			rv = CKR_BUFFER_TOO_SMALL;
		else {
			if (t->pValue)
				memcpy(t->pValue, value, len);
			t->ulValueLen = len;
			continue;
		}
		t->ulValueLen = CK_UNAVAILABLE_INFORMATION;
	}
	return rv;
}

static CK_RV generate_key_pair(CK_SESSION_HANDLE handle, CK_MECHANISM *mechanism, CK_ATTRIBUTE *public,
			       CK_ULONG public_count, CK_ATTRIBUTE *private, CK_ULONG private_count,
			       CK_OBJECT_HANDLE *public_key, CK_OBJECT_HANDLE *private_key)
{
	ENTER_SESSION(s, handle);
	struct sep_key_create req = { 0 };
	CK_RV rv = CKR_TEMPLATE_INCOMPLETE;
	bool sealed = true;
	struct key *k;

	if (!mechanism || (!public && public_count) || (!private && private_count) || !public_key || !private_key)
		return CKR_ARGUMENTS_BAD;
	if (mechanism->mechanism != CKM_EC_KEY_PAIR_GEN)
		return CKR_MECHANISM_INVALID;
	if (!s->writable)
		return CKR_SESSION_READ_ONLY;
	for (CK_ULONG i = 0; i < public_count; i++)
		if (public[i].type == CKA_EC_PARAMS)
			rv = matches(NULL, false, &public[i], 1) ? CKR_OK : CKR_CURVE_NOT_SUPPORTED;
	if (rv != CKR_OK)
		return rv;
	k = calloc(1, sizeof(*k));
	if (!k)
		return CKR_HOST_MEMORY;
	memcpy(k->rec.magic, MAGIC, sizeof(k->rec.magic));
	take_name(k, public, public_count);
	take_name(k, private, private_count);
	/* Whoever asks for an extractable or a temporary key must not get another kind. */
	if (!matches(k, false, public, public_count) || !matches(k, true, private, private_count)) {
		free(k);
		return CKR_TEMPLATE_INCONSISTENT;
	}
	if (!sep_call("create a key", SEP_KEY_CREATE, &req) || req.handle_len == 0 ||
	    req.handle_len > SEP_KEY_HANDLE_MAX) {
		free(k);
		return CKR_DEVICE_ERROR;
	}
	set_point(k, req.public_key);
	if (!k->rec.id_len) {
		k->rec.id_len = 8;
		memcpy(k->rec.id, req.public_key + 1, 8);
	}
	if (logged_in()) {
		memcpy(k->rec.magic, MAGIC_SEALED, sizeof(k->rec.magic));
		memcpy(k->rec.seal.point, req.public_key, SEP_KEY_PUB_LEN);
		memcpy(secret->sign.handle, req.handle, req.handle_len);
		secret->sign.handle_len = req.handle_len;
		k->size = SEALED_HEADER + req.handle_len;
		sealed = getrandom(k->rec.seal.salt, sizeof(k->rec.seal.salt), 0) == sizeof(k->rec.seal.salt) &&
			 seal(k, &secret->sign, true);
		explicit_bzero(&secret->sign, sizeof(secret->sign));
	} else {
		memcpy(k->rec.handle, req.handle, req.handle_len);
		k->size = RECORD_HEADER + req.handle_len;
	}
	explicit_bzero(&req, sizeof(req));
	if (!sealed || !write_key(k)) {
		free(k);
		return CKR_FUNCTION_FAILED;
	}
	add_key(k);
	*public_key = PUBLIC_OBJECT(k);
	*private_key = PRIVATE_OBJECT(k);
	return CKR_OK;
}

static CK_RV destroy_object(CK_SESSION_HANDLE handle, CK_OBJECT_HANDLE object)
{
	ENTER_SESSION(s, handle);
	struct key *k;
	int dir, gone;

	read_keys();	/* another program may have replaced the file */
	k = find_key(object);
	if (!k)
		return CKR_OBJECT_HANDLE_INVALID;
	if (!s->writable)
		return CKR_SESSION_READ_ONLY;
	if (!IS_PRIVATE(object))
		return CKR_ACTION_PROHIBITED;
	dir = open_key_dir(false);
	if (dir < 0)
		return CKR_FUNCTION_FAILED;
	gone = unlinkat(dir, k->name, 0);
	if (gone != 0)
		complain(k->name);
	close(dir);
	read_keys();
	return gone == 0 ? CKR_OK : CKR_FUNCTION_FAILED;
}

static CK_RV sign_init(CK_SESSION_HANDLE handle, CK_MECHANISM *mechanism, CK_OBJECT_HANDLE key)
{
	ENTER_SESSION(s, handle);
	if (!mechanism)
		return CKR_ARGUMENTS_BAD;
	if (s->signing)
		return CKR_OPERATION_ACTIVE;
	if (mechanism->mechanism != CKM_ECDSA)
		return CKR_MECHANISM_INVALID;
	if (!find_key(key))
		return CKR_KEY_HANDLE_INVALID;
	if (!IS_PRIVATE(key))
		return CKR_KEY_FUNCTION_NOT_PERMITTED;
	if (is_sealed(find_key(key)) && !logged_in())
		return CKR_USER_NOT_LOGGED_IN;
	s->signing = key;
	return CKR_OK;
}

static CK_RV sign(CK_SESSION_HANDLE handle, unsigned char *data, CK_ULONG data_len, unsigned char *signature,
		  CK_ULONG *signature_len)
{
	ENTER_SESSION(s, handle);
	struct sep_key_sign plain = { 0 }, *req = &plain;
	struct key *k;
	bool ok;

	if (!s->signing)
		return CKR_OPERATION_NOT_INITIALIZED;
	if (signature_len && (!signature || *signature_len < SIG_LEN)) {
		*signature_len = SIG_LEN;
		return signature ? CKR_BUFFER_TOO_SMALL : CKR_OK;	/* the caller tries again */
	}
	k = find_key(s->signing);
	s->signing = 0;
	if (!signature_len || !data)
		return CKR_ARGUMENTS_BAD;
	if (!k)
		return CKR_KEY_HANDLE_INVALID;
	if (data_len != SEP_KEY_DIGEST_LEN)
		return CKR_DATA_LEN_RANGE;
	if (is_sealed(k)) {
		if (!logged_in())
			return CKR_USER_NOT_LOGGED_IN;
		req = &secret->sign;
		if (!seal(k, req, false)) {
			explicit_bzero(req, sizeof(*req));
			return CKR_PIN_INCORRECT;	/* this key was made with another one */
		}
	} else {
		req->handle_len = k->size - RECORD_HEADER;
		memcpy(req->handle, k->rec.handle, req->handle_len);
	}
	memcpy(req->digest, data, SEP_KEY_DIGEST_LEN);
	ok = sep_call(k->name, SEP_KEY_SIGN, req) && req->sig_len <= SEP_KEY_SIG_MAX &&
	     der_to_raw(req->signature, req->sig_len, signature);
	explicit_bzero(req, sizeof(*req));
	if (!ok)
		return CKR_DEVICE_ERROR;
	*signature_len = SIG_LEN;
	return CKR_OK;
}

/* ---------- not supported: one function for each parameter list ---------- */

#define NO(name, ...) static CK_RV name(__VA_ARGS__) { return CKR_FUNCTION_NOT_SUPPORTED; }
typedef CK_SESSION_HANDLE S;
typedef CK_OBJECT_HANDLE O;
typedef CK_ATTRIBUTE *A;
typedef CK_MECHANISM *M;
typedef unsigned char *B;
typedef CK_ULONG N;

NO(no_s, S)
NO(no_so, S, O)
NO(no_sm, S, M)
NO(no_smo, S, M, O)
NO(no_sbn, S, B, N)
NO(no_sbp, S, B, N *)
NO(no_sbnbn, S, B, N, B, N)
NO(no_sbnbp, S, B, N, B, N *)
NO(no_soan, S, O, A, N)
NO(no_init_token, CK_SLOT_ID, B, N, B)
NO(no_set_operation_state, S, B, N, O, O)
NO(no_create_object, S, A, N, O *)
NO(no_copy_object, S, O, A, N, O *)
NO(no_get_object_size, S, O, N *)
NO(no_generate_key, S, M, A, N, O *)
NO(no_wrap_key, S, M, O, O, B, N *)
NO(no_unwrap_key, S, M, O, B, N, A, N, O *)
NO(no_derive_key, S, M, O, A, N, O *)
NO(no_wait_for_slot_event, CK_FLAGS, CK_SLOT_ID *, void *)

static CK_FUNCTION_LIST functions = {
	.version = { 2, 40 }, .C_Initialize = initialize, .C_Finalize = finalize, .C_GetInfo = get_info,
	.C_GetFunctionList = C_GetFunctionList, .C_GetSlotList = get_slot_list, .C_GetSlotInfo = get_slot_info,
	.C_GetTokenInfo = get_token_info, .C_GetMechanismList = get_mechanism_list,
	.C_GetMechanismInfo = get_mechanism_info, .C_InitToken = no_init_token, .C_InitPIN = no_sbn,
	.C_SetPIN = no_sbnbn, .C_OpenSession = open_session, .C_CloseSession = c_close_session,
	.C_CloseAllSessions = close_all_sessions, .C_GetSessionInfo = get_session_info,
	.C_GetOperationState = no_sbp, .C_SetOperationState = no_set_operation_state, .C_Login = login,
	.C_Logout = c_logout, .C_CreateObject = no_create_object, .C_CopyObject = no_copy_object,
	.C_DestroyObject = destroy_object, .C_GetObjectSize = no_get_object_size,
	.C_GetAttributeValue = get_attribute_value, .C_SetAttributeValue = no_soan,
	.C_FindObjectsInit = find_objects_init, .C_FindObjects = find_objects,
	.C_FindObjectsFinal = find_objects_final, .C_EncryptInit = no_smo, .C_Encrypt = no_sbnbp,
	.C_EncryptUpdate = no_sbnbp, .C_EncryptFinal = no_sbp, .C_DecryptInit = no_smo, .C_Decrypt = no_sbnbp,
	.C_DecryptUpdate = no_sbnbp, .C_DecryptFinal = no_sbp, .C_DigestInit = no_sm, .C_Digest = no_sbnbp,
	.C_DigestUpdate = no_sbn, .C_DigestKey = no_so, .C_DigestFinal = no_sbp, .C_SignInit = sign_init,
	.C_Sign = sign, .C_SignUpdate = no_sbn, .C_SignFinal = no_sbp, .C_SignRecoverInit = no_smo,
	.C_SignRecover = no_sbnbp, .C_VerifyInit = no_smo, .C_Verify = no_sbnbn, .C_VerifyUpdate = no_sbn,
	.C_VerifyFinal = no_sbn, .C_VerifyRecoverInit = no_smo, .C_VerifyRecover = no_sbnbp,
	.C_DigestEncryptUpdate = no_sbnbp, .C_DecryptDigestUpdate = no_sbnbp, .C_SignEncryptUpdate = no_sbnbp,
	.C_DecryptVerifyUpdate = no_sbnbp, .C_GenerateKey = no_generate_key,
	.C_GenerateKeyPair = generate_key_pair, .C_WrapKey = no_wrap_key, .C_UnwrapKey = no_unwrap_key,
	.C_DeriveKey = no_derive_key, .C_SeedRandom = no_sbn, .C_GenerateRandom = no_sbn,
	.C_GetFunctionStatus = no_s, .C_CancelFunction = no_s, .C_WaitForSlotEvent = no_wait_for_slot_event,
};

__attribute__((visibility("default"))) CK_RV C_GetFunctionList(CK_FUNCTION_LIST **list)
{
	if (!list)
		return CKR_ARGUMENTS_BAD;
	*list = &functions;
	return CKR_OK;
}
