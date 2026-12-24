// SPDX-License-Identifier: MIT
/*
 * Calls the module as a program would, wrong inputs included, and checks the
 * signatures with OpenSSL. Needs root and the enclave; the keys live in a
 * temporary folder and are deleted at the end.
 */
#include "sep-pkcs11.c"

#include <sys/wait.h>
#include <time.h>

#include <openssl/bn.h>
#include <openssl/core_names.h>
#include <openssl/ecdsa.h>
#include <openssl/evp.h>

#define THREADS 4
#define SPEED_SIGNATURES 200

static CK_FUNCTION_LIST *f;
static int passed, failed;

#define CHECK(ok) check(ok, #ok, __LINE__)
#define IS(call, code) is(call, code, #call, #code, __LINE__)

static void check(int ok, const char *what, int line)
{
	__atomic_fetch_add(ok ? &passed : &failed, 1, __ATOMIC_RELAXED);
	if (!ok)
		printf("FAIL line %d: %s\n", line, what);
}

static void is(CK_RV got, CK_RV want, const char *call, const char *code, int line)
{
	check(got == want, call, line);
	if (got != want)
		printf("     got 0x%lx, want %s\n", got, code);
}

static unsigned char p384[] = { 0x06, 0x05, 0x2b, 0x81, 0x04, 0x00, 0x22 };
static CK_BBOOL yes = CK_TRUE, no = CK_FALSE;
static CK_MECHANISM generate = { .mechanism = CKM_EC_KEY_PAIR_GEN }, ecdsa = { .mechanism = CKM_ECDSA };
static char dir[] = "/tmp/sep-pkcs11-test-XXXXXX";

static CK_RV make_key(CK_SESSION_HANDLE s, const char *id, CK_OBJECT_HANDLE *pub, CK_OBJECT_HANDLE *priv)
{
	CK_ATTRIBUTE pt[] = { { CKA_EC_PARAMS, (void *)p256, sizeof(p256) }, { CKA_TOKEN, &yes, 1 } };
	CK_ATTRIBUTE vt[] = { { CKA_ID, (void *)id, strlen(id) }, { CKA_LABEL, "test", 4 }, { CKA_SIGN, &yes, 1 } };

	return f->C_GenerateKeyPair(s, &generate, pt, 2, vt, 3, pub, priv);
}

/* Is r || s a signature of digest by the key of this public object? Checked by OpenSSL. */
static int verify(CK_SESSION_HANDLE s, CK_OBJECT_HANDLE pub, unsigned char digest[32], unsigned char sig[64])
{
	unsigned char point[67], *der = NULL;
	CK_ATTRIBUTE t = { CKA_EC_POINT, point, sizeof(point) };
	OSSL_PARAM params[] = {
		OSSL_PARAM_utf8_string(OSSL_PKEY_PARAM_GROUP_NAME, "P-256", 5),
		OSSL_PARAM_octet_string(OSSL_PKEY_PARAM_PUB_KEY, point + 2, 65),
		OSSL_PARAM_END,
	};
	EVP_PKEY_CTX *c = EVP_PKEY_CTX_new_from_name(NULL, "EC", NULL);
	ECDSA_SIG *es = ECDSA_SIG_new();
	EVP_PKEY *key = NULL;
	int len, ok;

	ECDSA_SIG_set0(es, BN_bin2bn(sig, 32, NULL), BN_bin2bn(sig + 32, 32, NULL));
	len = i2d_ECDSA_SIG(es, &der);
	ok = f->C_GetAttributeValue(s, pub, &t, 1) == CKR_OK && t.ulValueLen == 67 &&
	     EVP_PKEY_fromdata_init(c) == 1 && EVP_PKEY_fromdata(c, &key, EVP_PKEY_PUBLIC_KEY, params) == 1;
	EVP_PKEY_CTX_free(c);
	c = ok ? EVP_PKEY_CTX_new(key, NULL) : NULL;
	ok = c && EVP_PKEY_verify_init(c) == 1 && EVP_PKEY_verify(c, der, len, digest, 32) == 1;
	EVP_PKEY_CTX_free(c);
	EVP_PKEY_free(key);
	ECDSA_SIG_free(es);
	OPENSSL_free(der);
	return ok;
}

static CK_ULONG count_objects(CK_SESSION_HANDLE s, CK_ATTRIBUTE *t, CK_ULONG n)
{
	CK_OBJECT_HANDLE found[100];
	CK_ULONG count = 0;

	IS(f->C_FindObjectsInit(s, t, n), CKR_OK);
	IS(f->C_FindObjects(s, found, 100, &count), CKR_OK);
	IS(f->C_FindObjectsFinal(s), CKR_OK);
	return count;
}

/* Real signatures have a short r or s only now and then, so test that with fixed ones. */
static void test_der(void)
{
	struct { const char *der; size_t len; uint8_t r_end, s_end; bool ok; } t[] = {
		{ "\x30\x06\x02\x01\x05\x02\x01\x07", 8, 5, 7, true },
		{ "\x30\x07\x02\x02\x00\x85\x02\x01\x07", 9, 0x85, 7, true },
		{ "\x30\x06\x02\x01\x05\x02\x01\x07\x00", 9, 0, 0, false },	/* one byte too many */
		{ "\x30\x07\x02\x01\x05\x02\x01\x07\x00", 9, 0, 0, false },
		{ "\x30\x05\x02\x01\x05\x02\x01", 7, 0, 0, false },		/* s is missing */
		{ "\x30\x06\x02\x01\x05\x02\x02\x07", 8, 0, 0, false },	/* s is cut off */
		{ "\x30\x05\x02\x00\x02\x01\x07", 7, 0, 0, false },		/* r has no bytes */
		{ "\x30\x06\x03\x01\x05\x02\x01\x07", 8, 0, 0, false },	/* not an integer */
		{ "\x30", 1, 0, 0, false },
		{ "", 0, 0, 0, false },
	};
	uint8_t raw[SIG_LEN], zero[31] = { 0 }, der[72] = { 0x30, 70, 0x02, 33, 0x00 };

	for (size_t i = 0; i < sizeof(t) / sizeof(*t); i++) {
		CHECK(der_to_raw((const uint8_t *)t[i].der, t[i].len, raw) == t[i].ok);
		CHECK(!t[i].ok || (raw[31] == t[i].r_end && raw[63] == t[i].s_end &&
				   !memcmp(raw, zero, 31) && !memcmp(raw + 32, zero, 31)));
	}
	memset(der + 5, 0xaa, 32);
	memcpy(der + 37, "\x02\x21\x00", 3);
	memset(der + 40, 0xbb, 32);
	CHECK(der_to_raw(der, 72, raw) && raw[0] == 0xaa && raw[31] == 0xaa && raw[32] == 0xbb && raw[63] == 0xbb);
	der[4] = 1;	/* 33 bytes that do not start with 0 */
	CHECK(!der_to_raw(der, 72, raw));
}

static void test_before_init(void)
{
	CK_ULONG n;
	CK_SESSION_HANDLE s;
	CK_C_INITIALIZE_ARGS own_locks = { (CK_CREATEMUTEX)1, (CK_DESTROYMUTEX)1, (CK_LOCKMUTEX)1, (CK_UNLOCKMUTEX)1, 0, NULL };
	CK_C_INITIALIZE_ARGS one_lock = { .CreateMutex = (CK_CREATEMUTEX)1, .flags = CKF_OS_LOCKING_OK };

	IS(C_GetFunctionList(NULL), CKR_ARGUMENTS_BAD);
	IS(f->C_GetSlotList(CK_TRUE, NULL, &n), CKR_CRYPTOKI_NOT_INITIALIZED);
	IS(f->C_OpenSession(0, CKF_SERIAL_SESSION, NULL, NULL, &s), CKR_CRYPTOKI_NOT_INITIALIZED);
	IS(f->C_Sign(1, NULL, 0, NULL, NULL), CKR_CRYPTOKI_NOT_INITIALIZED);
	IS(f->C_Finalize(NULL), CKR_CRYPTOKI_NOT_INITIALIZED);
	IS(f->C_Initialize(&own_locks), CKR_CANT_LOCK);
	IS(f->C_Initialize(&one_lock), CKR_ARGUMENTS_BAD);
	IS(f->C_Initialize(NULL), CKR_OK);
	IS(f->C_Initialize(NULL), CKR_CRYPTOKI_ALREADY_INITIALIZED);
	IS(f->C_Finalize(&n), CKR_ARGUMENTS_BAD);
}

static void test_slot(void)
{
	CK_SLOT_ID slots[1];
	CK_MECHANISM_TYPE types[2];
	CK_MECHANISM_INFO mi;
	CK_SLOT_INFO si;
	CK_TOKEN_INFO ti;
	CK_INFO info;
	CK_ULONG n = 0;

	IS(f->C_GetInfo(&info), CKR_OK);
	IS(f->C_GetInfo(NULL), CKR_ARGUMENTS_BAD);
	IS(f->C_GetSlotList(CK_TRUE, NULL, NULL), CKR_ARGUMENTS_BAD);
	IS(f->C_GetSlotList(CK_TRUE, slots, &n), CKR_BUFFER_TOO_SMALL);
	IS(f->C_GetSlotList(CK_TRUE, slots, &n), CKR_OK);
	CHECK(n == 1 && slots[0] == 0);
	IS(f->C_GetSlotInfo(0, &si), CKR_OK);
	IS(f->C_GetSlotInfo(0, NULL), CKR_ARGUMENTS_BAD);
	IS(f->C_GetSlotInfo(1, &si), CKR_SLOT_ID_INVALID);
	IS(f->C_GetTokenInfo(0, &ti), CKR_OK);
	CHECK(ti.flags == CKF_TOKEN_INITIALIZED);
	IS(f->C_GetTokenInfo(0, NULL), CKR_ARGUMENTS_BAD);
	IS(f->C_GetTokenInfo(~0UL, &ti), CKR_SLOT_ID_INVALID);
	n = 1;
	IS(f->C_GetMechanismList(0, types, &n), CKR_BUFFER_TOO_SMALL);
	IS(f->C_GetMechanismList(0, types, &n), CKR_OK);
	IS(f->C_GetMechanismList(0, types, NULL), CKR_ARGUMENTS_BAD);
	IS(f->C_GetMechanismList(7, types, &n), CKR_SLOT_ID_INVALID);
	IS(f->C_GetMechanismInfo(0, CKM_ECDSA, &mi), CKR_OK);
	CHECK(mi.ulMinKeySize == 256 && mi.ulMaxKeySize == 256);
	IS(f->C_GetMechanismInfo(0, CKM_RSA_PKCS, &mi), CKR_MECHANISM_INVALID);
	IS(f->C_GetMechanismInfo(0, CKM_ECDSA, NULL), CKR_ARGUMENTS_BAD);
}

static void test_sessions(void)
{
	CK_SESSION_HANDLE s, all[300];
	CK_SESSION_INFO info;
	int n = 0;

	IS(f->C_OpenSession(0, 0, NULL, NULL, &s), CKR_SESSION_PARALLEL_NOT_SUPPORTED);
	IS(f->C_OpenSession(0, CKF_SERIAL_SESSION, NULL, NULL, NULL), CKR_ARGUMENTS_BAD);
	IS(f->C_OpenSession(1, CKF_SERIAL_SESSION, NULL, NULL, &s), CKR_SLOT_ID_INVALID);
	IS(f->C_GetSessionInfo(0, &info), CKR_SESSION_HANDLE_INVALID);
	IS(f->C_GetSessionInfo(1, &info), CKR_SESSION_HANDLE_INVALID);
	IS(f->C_CloseSession(257), CKR_SESSION_HANDLE_INVALID);
	IS(f->C_CloseSession(~0UL), CKR_SESSION_HANDLE_INVALID);
	while (n < 300 && f->C_OpenSession(0, CKF_SERIAL_SESSION, NULL, NULL, &all[n]) == CKR_OK)
		n++;
	CHECK(n == 256);
	IS(f->C_OpenSession(0, CKF_SERIAL_SESSION, NULL, NULL, &s), CKR_SESSION_COUNT);
	IS(f->C_CloseAllSessions(1), CKR_SLOT_ID_INVALID);
	IS(f->C_CloseAllSessions(0), CKR_OK);
	IS(f->C_CloseSession(all[0]), CKR_SESSION_HANDLE_INVALID);
	IS(f->C_OpenSession(0, CKF_SERIAL_SESSION | CKF_RW_SESSION, NULL, NULL, &s), CKR_OK);
	IS(f->C_GetSessionInfo(s, NULL), CKR_ARGUMENTS_BAD);
	IS(f->C_GetSessionInfo(s, &info), CKR_OK);
	CHECK(info.state == CKS_RW_PUBLIC_SESSION);
	IS(f->C_VerifyInit(s, &ecdsa, 1), CKR_FUNCTION_NOT_SUPPORTED);
	IS(f->C_GenerateRandom(s, (unsigned char *)all, 8), CKR_FUNCTION_NOT_SUPPORTED);
	IS(f->C_CloseSession(s), CKR_OK);
}

/* Every request here must be refused before the enclave makes a key. */
static void test_bad_generate(CK_SESSION_HANDLE rw, CK_SESSION_HANDLE ro)
{
	unsigned char big[100] = { 1 };
	CK_ATTRIBUTE curve = { CKA_EC_PARAMS, (void *)p256, sizeof(p256) };
	CK_ATTRIBUTE bad_public[] = {
		{ CKA_EC_PARAMS, p384, sizeof(p384) },
		{ CKA_EC_PARAMS, NULL, sizeof(p256) },
		{ CKA_EC_PARAMS, (void *)p256, ~0UL },
	};
	CK_ATTRIBUTE bad_private[] = {
		{ CKA_EXTRACTABLE, &yes, 1 }, { CKA_SENSITIVE, &no, 1 }, { CKA_TOKEN, &no, 1 },
		{ CKA_DECRYPT, &yes, 1 },     { CKA_ID, big, 33 },	 { CKA_LABEL, big, 65 },
		{ CKA_LABEL, NULL, 5 },	      { CKA_VALUE, big, 32 },	 { 0xdeadbeef, big, 1 },
		{ CKA_SIGN, &yes, ~0UL },
	};
	CK_OBJECT_HANDLE a, b;

	IS(make_key(ro, "a", &a, &b), CKR_SESSION_READ_ONLY);
	IS(make_key(99, "a", &a, &b), CKR_SESSION_HANDLE_INVALID);
	IS(f->C_GenerateKeyPair(rw, NULL, &curve, 1, NULL, 0, &a, &b), CKR_ARGUMENTS_BAD);
	IS(f->C_GenerateKeyPair(rw, &ecdsa, &curve, 1, NULL, 0, &a, &b), CKR_MECHANISM_INVALID);
	IS(f->C_GenerateKeyPair(rw, &generate, NULL, 1, NULL, 0, &a, &b), CKR_ARGUMENTS_BAD);
	IS(f->C_GenerateKeyPair(rw, &generate, &curve, 1, NULL, 1, &a, &b), CKR_ARGUMENTS_BAD);
	IS(f->C_GenerateKeyPair(rw, &generate, &curve, 1, NULL, 0, NULL, &b), CKR_ARGUMENTS_BAD);
	IS(f->C_GenerateKeyPair(rw, &generate, NULL, 0, NULL, 0, &a, &b), CKR_TEMPLATE_INCOMPLETE);
	for (size_t i = 0; i < sizeof(bad_public) / sizeof(*bad_public); i++)
		IS(f->C_GenerateKeyPair(rw, &generate, &bad_public[i], 1, NULL, 0, &a, &b), CKR_CURVE_NOT_SUPPORTED);
	for (size_t i = 0; i < sizeof(bad_private) / sizeof(*bad_private); i++)
		IS(f->C_GenerateKeyPair(rw, &generate, &curve, 1, &bad_private[i], 1, &a, &b), CKR_TEMPLATE_INCONSISTENT);
	CHECK(count_objects(rw, NULL, 0) == 0);
}

static void test_attributes(CK_SESSION_HANDLE s, CK_OBJECT_HANDLE pub, CK_OBJECT_HANDLE priv)
{
	unsigned char buffer[200], odd[1 + sizeof(CK_ULONG)];
	CK_BBOOL b = 9;
	CK_ATTRIBUTE value = { CKA_VALUE, buffer, sizeof(buffer) }, extractable = { CKA_EXTRACTABLE, &b, 1 };
	CK_ATTRIBUTE unaligned = { CKA_KEY_TYPE, odd + 1, sizeof(CK_ULONG) };
	CK_ATTRIBUTE three[] = { { CKA_LABEL, buffer, 3 }, { CKA_MODULUS, buffer, 200 }, { CKA_LABEL, NULL, 0 } };
	CK_KEY_TYPE type;

	IS(f->C_GetAttributeValue(s, priv, &value, 1), CKR_ATTRIBUTE_SENSITIVE);
	CHECK(value.ulValueLen == CK_UNAVAILABLE_INFORMATION);
	value.ulValueLen = sizeof(buffer);
	IS(f->C_GetAttributeValue(s, pub, &value, 1), CKR_ATTRIBUTE_TYPE_INVALID);
	IS(f->C_GetAttributeValue(s, priv, &extractable, 1), CKR_OK);
	CHECK(b == CK_FALSE);
	printf("CKA_VALUE of the private key: 0x%lx (CKR_ATTRIBUTE_SENSITIVE), CKA_EXTRACTABLE: %d\n",
	       f->C_GetAttributeValue(s, priv, &value, 1), b);
	IS(f->C_GetAttributeValue(s, priv, &unaligned, 1), CKR_OK);
	memcpy(&type, odd + 1, sizeof(type));
	CHECK(type == CKK_EC);
	CHECK(f->C_GetAttributeValue(s, priv, three, 1) == CKR_BUFFER_TOO_SMALL);
	three[0].ulValueLen = 200;
	IS(f->C_GetAttributeValue(s, priv, three, 3), CKR_ATTRIBUTE_TYPE_INVALID);
	CHECK(three[0].ulValueLen == 4 && !memcmp(buffer, "test", 4) && three[2].ulValueLen == 4);
	IS(f->C_GetAttributeValue(s, 0, &value, 1), CKR_OBJECT_HANDLE_INVALID);
	IS(f->C_GetAttributeValue(s, ~0UL, &value, 1), CKR_OBJECT_HANDLE_INVALID);
	IS(f->C_GetAttributeValue(s, priv, NULL, 1), CKR_ARGUMENTS_BAD);
}

static void test_find(CK_SESSION_HANDLE s, CK_SESSION_HANDLE other)
{
	CK_OBJECT_CLASS class = CKO_PRIVATE_KEY;
	CK_ATTRIBUTE both[] = { { CKA_CLASS, &class, sizeof(class) }, { CKA_ID, "a", 1 } };
	CK_ATTRIBUTE none = { CKA_ID, "zz", 2 }, null = { CKA_ID, NULL, 1 };
	CK_OBJECT_HANDLE h[4];
	CK_ULONG n = 0;

	IS(f->C_FindObjects(s, h, 4, &n), CKR_OPERATION_NOT_INITIALIZED);
	IS(f->C_FindObjectsFinal(s), CKR_OPERATION_NOT_INITIALIZED);
	IS(f->C_FindObjectsInit(s, NULL, 1), CKR_ARGUMENTS_BAD);
	CHECK(count_objects(s, NULL, 0) == 4);	/* two key pairs */
	CHECK(count_objects(s, both, 2) == 1);
	CHECK(count_objects(s, &none, 1) == 0);
	CHECK(count_objects(s, &null, 1) == 0);
	IS(f->C_FindObjectsInit(s, NULL, 0), CKR_OK);
	IS(f->C_FindObjectsInit(s, NULL, 0), CKR_OPERATION_ACTIVE);
	IS(f->C_FindObjects(s, NULL, 1, &n), CKR_ARGUMENTS_BAD);
	IS(f->C_FindObjects(s, h, 1, NULL), CKR_ARGUMENTS_BAD);
	IS(f->C_FindObjects(s, h, 3, &n), CKR_OK);
	CHECK(n == 3);
	CHECK(count_objects(other, NULL, 0) == 4);	/* another session does not disturb this one */
	IS(f->C_FindObjects(s, h, 3, &n), CKR_OK);
	CHECK(n == 1);
	IS(f->C_FindObjects(s, h, 3, &n), CKR_OK);
	CHECK(n == 0);
	IS(f->C_CloseSession(other), CKR_OK);	/* no leak: a search may still be open at the end */
}

static void test_sign(CK_SESSION_HANDLE s, CK_OBJECT_HANDLE pub, CK_OBJECT_HANDLE priv, CK_OBJECT_HANDLE pub2,
		      CK_OBJECT_HANDLE priv2)
{
	CK_MECHANISM wrong = { .mechanism = CKM_ECDSA_SHA256 };
	unsigned char digest[33] = "0123456789abcdef0123456789abcdef", sig[64], sig2[64];
	CK_SESSION_HANDLE other;
	CK_ULONG n = 64;

	IS(f->C_Sign(s, digest, 32, sig, &n), CKR_OPERATION_NOT_INITIALIZED);
	IS(f->C_SignInit(s, NULL, priv), CKR_ARGUMENTS_BAD);
	IS(f->C_SignInit(s, &wrong, priv), CKR_MECHANISM_INVALID);
	IS(f->C_SignInit(s, &ecdsa, 0), CKR_KEY_HANDLE_INVALID);
	IS(f->C_SignInit(s, &ecdsa, priv + 1000), CKR_KEY_HANDLE_INVALID);
	IS(f->C_SignInit(s, &ecdsa, pub), CKR_KEY_FUNCTION_NOT_PERMITTED);
	IS(f->C_SignInit(12345, &ecdsa, priv), CKR_SESSION_HANDLE_INVALID);
	for (CK_ULONG len = 0; len <= 33; len += len == 0 ? 31 : 2) {	/* 0, 31, 33 */
		IS(f->C_SignInit(s, &ecdsa, priv), CKR_OK);
		IS(f->C_Sign(s, digest, len, sig, &n), CKR_DATA_LEN_RANGE);
		IS(f->C_Sign(s, digest, 32, sig, &n), CKR_OPERATION_NOT_INITIALIZED);
	}
	IS(f->C_SignInit(s, &ecdsa, priv), CKR_OK);
	IS(f->C_Sign(s, NULL, 32, sig, &n), CKR_ARGUMENTS_BAD);
	IS(f->C_SignInit(s, &ecdsa, priv), CKR_OK);
	IS(f->C_Sign(s, digest, 32, sig, NULL), CKR_ARGUMENTS_BAD);

	IS(f->C_SignInit(s, &ecdsa, priv), CKR_OK);
	IS(f->C_SignInit(s, &ecdsa, priv), CKR_OPERATION_ACTIVE);
	n = 0;
	IS(f->C_Sign(s, digest, 32, NULL, &n), CKR_OK);
	CHECK(n == 64);
	n = 63;
	IS(f->C_Sign(s, digest, 32, sig, &n), CKR_BUFFER_TOO_SMALL);
	CHECK(n == 64);

	/* A second session signs with another key while the first one is still open. */
	IS(f->C_OpenSession(0, CKF_SERIAL_SESSION, NULL, NULL, &other), CKR_OK);
	IS(f->C_SignInit(other, &ecdsa, priv2), CKR_OK);
	IS(f->C_Sign(other, digest, 32, sig2, &n), CKR_OK);
	IS(f->C_Sign(s, digest, 32, sig, &n), CKR_OK);
	CHECK(verify(s, pub, digest, sig));
	CHECK(verify(s, pub2, digest, sig2));
	CHECK(!verify(s, pub, digest, sig2));
	digest[0] ^= 1;
	CHECK(!verify(s, pub, digest, sig));
	IS(f->C_CloseSession(other), CKR_OK);
}

struct job { CK_OBJECT_HANDLE pub, priv; };

static void *sign_thread(void *arg)
{
	struct job *j = arg;
	unsigned char digest[32] = { 7 }, sig[64];
	CK_SESSION_HANDLE s;
	CK_ULONG n = 64;

	IS(f->C_OpenSession(0, CKF_SERIAL_SESSION, NULL, NULL, &s), CKR_OK);
	for (int i = 0; i < 10; i++) {
		digest[1] = i;
		IS(f->C_SignInit(s, &ecdsa, j->priv), CKR_OK);
		IS(f->C_Sign(s, digest, 32, sig, &n), CKR_OK);
		CHECK(verify(s, j->pub, digest, sig));
	}
	CHECK(count_objects(s, NULL, 0) == 4);
	IS(f->C_CloseSession(s), CKR_OK);
	return NULL;
}

static void test_threads_and_fork(CK_SESSION_HANDLE s, struct job j)
{
	unsigned char digest[32] = { 1 }, sig[64];
	pthread_t t[THREADS];
	CK_ULONG n = 64;
	int status;

	fflush(stdout);
	for (int i = 0; i < THREADS; i++)
		pthread_create(&t[i], NULL, sign_thread, &j);
	/* A child must not inherit the lock from a thread that is signing. */
	for (int i = 0; i < 10; i++) {
		pid_t child = fork();

		if (child == 0) {
			CK_INFO info;

			alarm(10);
			_exit(f->C_GetInfo(&info) != CKR_OK || f->C_Initialize(NULL) != CKR_OK);
		}
		CHECK(waitpid(child, &status, 0) == child && status == 0);
	}
	for (int i = 0; i < THREADS; i++)
		pthread_join(t[i], NULL);

	if (fork() == 0) {
		int before = failed;

		IS(f->C_SignInit(s, &ecdsa, j.priv), CKR_OK);
		IS(f->C_Sign(s, digest, 32, sig, &n), CKR_OK);
		IS(f->C_Initialize(NULL), CKR_OK);
		IS(f->C_GetSessionInfo(s, NULL), CKR_SESSION_HANDLE_INVALID);
		IS(f->C_Finalize(NULL), CKR_OK);
		fflush(stdout);
		_exit(failed != before);
	}
	wait(&status);
	CHECK(status == 0);
	IS(f->C_GetSessionInfo(s, NULL), CKR_ARGUMENTS_BAD);	/* the parent still has its session */
}

static void path_to(char out[300], const char *name)
{
	snprintf(out, 300, "%s/%s", dir, name);
}

/* Damaged and foreign files in the key folder. */
static void test_files(CK_SESSION_HANDLE s)
{
	unsigned char file[4096], digest[32] = { 1 }, sig[64];
	char good[300], bad[300];
	struct stat st;
	CK_ATTRIBUTE id = { CKA_ID, "a", 1 };
	CK_OBJECT_CLASS class = CKO_PRIVATE_KEY;
	CK_ATTRIBUTE damaged[] = { { CKA_CLASS, &class, sizeof(class) }, { CKA_LABEL, "damaged", 7 } };
	CK_OBJECT_HANDLE h;
	CK_ULONG n = 64;
	size_t len;
	FILE *fp;

	path_to(good, "61");
	path_to(bad, "63");
	CHECK(stat(good, &st) == 0 && (st.st_mode & 0777) == 0600);
	fp = fopen(good, "r");
	len = fread(file, 1, sizeof(file), fp);
	fclose(fp);
	CHECK(len == (size_t)st.st_size && len > RECORD_HEADER);

	file[offsetof(struct record, id)] = 'c';
	fp = fopen(bad, "w");
	fwrite(file, 1, len, fp);
	fclose(fp);
	CHECK(count_objects(s, NULL, 0) == 6);

	/* Every shorter length, and a file longer than any record. */
	for (size_t cut = 0; cut < len; cut += cut < 120 ? 1 : 40) {
		fp = fopen(bad, "w");
		fwrite(file, 1, cut, fp);
		fclose(fp);
		CHECK(count_objects(s, NULL, 0) == 4);
	}
	fp = fopen(bad, "w");
	fwrite(file, 1, sizeof(file), fp);
	fclose(fp);
	CHECK(count_objects(s, NULL, 0) == 4);
	unlink(bad);
	CHECK(mkfifo(bad, 0600) == 0 && count_objects(s, NULL, 0) == 4 && unlink(bad) == 0);
	CHECK(mkdir(bad, 0700) == 0 && count_objects(s, NULL, 0) == 4 && rmdir(bad) == 0);
	CHECK(symlink(good, bad) == 0 && count_objects(s, NULL, 0) == 4 && unlink(bad) == 0);

	/* One changed bit in the wrapped private key: the enclave must refuse to sign. */
	file[offsetof(struct record, label_len)] = 7;
	memcpy(file + offsetof(struct record, label), "damaged", 7);
	file[len - 1] ^= 1;
	fp = fopen(bad, "w");
	fwrite(file, 1, len, fp);
	fclose(fp);
	IS(f->C_FindObjectsInit(s, damaged, 2), CKR_OK);
	IS(f->C_FindObjects(s, &h, 1, &n), CKR_OK);
	IS(f->C_FindObjectsFinal(s), CKR_OK);
	CHECK(n == 1);
	n = 64;
	IS(f->C_SignInit(s, &ecdsa, h), CKR_OK);
	IS(f->C_Sign(s, digest, 32, sig, &n), CKR_DEVICE_ERROR);
	unlink(bad);
	CHECK(count_objects(s, &id, 1) == 2);
}

static void test_destroy(CK_SESSION_HANDLE rw, CK_SESSION_HANDLE ro, CK_OBJECT_HANDLE pub, CK_OBJECT_HANDLE priv)
{
	unsigned char digest[32] = { 1 }, sig[64];
	char file[300], copy[300];
	CK_ULONG n = 64;
	CK_OBJECT_HANDLE a, b;

	path_to(file, "61");
	path_to(copy, "61.bak");
	CHECK(link(file, copy) == 0);	/* must not keep the key alive */
	IS(f->C_DestroyObject(ro, priv), CKR_SESSION_READ_ONLY);
	IS(f->C_DestroyObject(rw, 0), CKR_OBJECT_HANDLE_INVALID);
	IS(f->C_DestroyObject(rw, pub), CKR_ACTION_PROHIBITED);
	IS(f->C_SignInit(ro, &ecdsa, priv), CKR_OK);
	IS(f->C_DestroyObject(rw, priv), CKR_OK);
	IS(f->C_Sign(ro, digest, 32, sig, &n), CKR_KEY_HANDLE_INVALID);
	IS(f->C_DestroyObject(rw, priv), CKR_OBJECT_HANDLE_INVALID);
	CHECK(count_objects(rw, NULL, 0) == 2);
	CHECK(unlink(copy) == 0);
	/* A new key with the old name gets a new handle. */
	IS(make_key(rw, "a", &a, &b), CKR_OK);
	CHECK(b != priv);
	IS(f->C_SignInit(rw, &ecdsa, priv), CKR_KEY_HANDLE_INVALID);
	IS(f->C_DestroyObject(rw, b), CKR_OK);
}

/* The default folder, and folders that must not get a key. */
static void test_folders(CK_SESSION_HANDLE s)
{
	char home[300], link[300];
	CK_OBJECT_HANDLE a, b;
	struct stat st;

	path_to(home, ".sep-pkcs11");
	path_to(link, "link");
	setenv("HOME", dir, 1);
	unsetenv("SEP_PKCS11_DIR");
	CHECK(count_objects(s, NULL, 0) == 0);
	IS(make_key(s, "h", &a, &b), CKR_OK);
	CHECK(stat(home, &st) == 0 && (st.st_mode & 0777) == 0700);
	IS(f->C_DestroyObject(s, b), CKR_OK);
	CHECK(chmod(home, 0770) == 0);
	IS(make_key(s, "h", &a, &b), CKR_FUNCTION_FAILED);
	CHECK(chmod(home, 0700) == 0 && symlink(home, link) == 0 && setenv("SEP_PKCS11_DIR", link, 1) == 0);
	IS(make_key(s, "h", &a, &b), CKR_FUNCTION_FAILED);
	CHECK(unlink(link) == 0 && rmdir(home) == 0 && setenv("SEP_PKCS11_DIR", dir, 1) == 0);
}

/* A key that is sealed with a PIN, and the page that holds the PIN. */
static void test_pin(CK_SESSION_HANDLE rw, CK_SESSION_HANDLE ro)
{
	unsigned char pin[] = "a made-up PIN", digest[32] = { 7 }, sig[64], long_pin[65] = { 'x' };
	const CK_ULONG len = sizeof(pin) - 1;
	CK_OBJECT_HANDLE pub, priv;
	CK_SESSION_INFO info;
	CK_TOKEN_INFO ti;
	CK_ULONG n = 64;
	char file[300];
	int status, fd;
	uint8_t c;

	IS(f->C_Logout(rw), CKR_USER_NOT_LOGGED_IN);
	IS(f->C_Login(0, CKU_USER, pin, len), CKR_SESSION_HANDLE_INVALID);
	IS(f->C_Login(rw, CKU_SO, pin, len), CKR_USER_TYPE_INVALID);
	IS(f->C_Login(rw, CKU_USER, NULL, len), CKR_ARGUMENTS_BAD);
	IS(f->C_Login(rw, CKU_USER, pin, 3), CKR_PIN_LEN_RANGE);
	IS(f->C_Login(rw, CKU_USER, long_pin, 65), CKR_PIN_LEN_RANGE);
	IS(f->C_Login(rw, CKU_USER, pin, len), CKR_OK);
	IS(f->C_Login(ro, CKU_USER, pin, len), CKR_USER_ALREADY_LOGGED_IN);
	IS(f->C_GetSessionInfo(rw, &info), CKR_OK);
	CHECK(info.state == CKS_RW_USER_FUNCTIONS);
	IS(make_key(rw, "p", &pub, &priv), CKR_OK);
	IS(f->C_GetTokenInfo(0, &ti), CKR_OK);
	CHECK(ti.flags == (CKF_TOKEN_INITIALIZED | CKF_LOGIN_REQUIRED | CKF_USER_PIN_INITIALIZED));
	IS(f->C_SignInit(ro, &ecdsa, priv), CKR_OK);
	IS(f->C_Sign(ro, digest, 32, sig, &n), CKR_OK);
	CHECK(verify(ro, pub, digest, sig));

	/* A child process does not get the page, and what it does leaves ours alone. */
	if (fork() == 0) {
		CK_SESSION_HANDLE s;
		bool ok = f->C_SignInit(rw, &ecdsa, priv) == CKR_USER_NOT_LOGGED_IN && f->C_Initialize(NULL) == CKR_OK &&
			  f->C_OpenSession(0, CKF_SERIAL_SESSION, NULL, NULL, &s) == CKR_OK &&
			  f->C_Logout(s) == CKR_USER_NOT_LOGGED_IN && f->C_Login(s, CKU_USER, pin, len) == CKR_OK &&
			  f->C_Finalize(NULL) == CKR_OK;
		_exit(!ok);
	}
	CHECK(wait(&status) > 0 && status == 0);
	IS(f->C_SignInit(rw, &ecdsa, priv), CKR_OK);
	IS(f->C_Sign(rw, digest, 32, sig, &n), CKR_OK);

	/* Logged out between the two calls. */
	IS(f->C_SignInit(rw, &ecdsa, priv), CKR_OK);
	IS(f->C_Logout(ro), CKR_OK);
	CHECK(!secret);
	IS(f->C_Sign(rw, digest, 32, sig, &n), CKR_USER_NOT_LOGGED_IN);
	IS(f->C_SignInit(rw, &ecdsa, priv), CKR_USER_NOT_LOGGED_IN);
	pin[0] ^= 1;
	IS(f->C_Login(rw, CKU_USER, pin, len), CKR_PIN_INCORRECT);
	CHECK(!secret);
	pin[0] ^= 1;

	/* Every part of the file is protected. */
	path_to(file, "70");
	for (off_t at = 9; at < 460; at += 23) {
		if (at == 9)
			at = offsetof(struct record, label);
		fd = open(file, O_RDWR);
		CHECK(pread(fd, &c, 1, at) == 1 && (c ^= 1, pwrite(fd, &c, 1, at) == 1));
		IS(f->C_Login(rw, CKU_USER, pin, len), CKR_PIN_INCORRECT);
		CHECK((c ^= 1, pwrite(fd, &c, 1, at) == 1) && close(fd) == 0);
	}
	IS(f->C_Login(rw, CKU_USER, pin, len), CKR_OK);
	IS(f->C_FindObjectsInit(rw, NULL, 0), CKR_OK);
	IS(f->C_FindObjectsFinal(rw), CKR_OK);
	CHECK(unlink(file) == 0);
	IS(f->C_Logout(rw), CKR_OK);
}

/* The last session takes the login with it. */
static void test_last_session(CK_SESSION_HANDLE *rw)
{
	IS(f->C_Login(*rw, CKU_USER, (unsigned char *)"1234", 4), CKR_OK);
	CHECK(secret != NULL);
	IS(f->C_CloseAllSessions(0), CKR_OK);
	CHECK(!secret);
	IS(f->C_OpenSession(0, CKF_SERIAL_SESSION | CKF_RW_SESSION, NULL, NULL, rw), CKR_OK);
}

static void speed(CK_SESSION_HANDLE s, CK_OBJECT_HANDLE priv)
{
	unsigned char digest[32] = { 1 }, sig[64];
	struct timespec a, b;
	CK_ULONG n = 64;
	double t;

	clock_gettime(CLOCK_MONOTONIC, &a);
	for (int i = 0; i < SPEED_SIGNATURES; i++) {
		digest[0] = i;
		f->C_SignInit(s, &ecdsa, priv);
		IS(f->C_Sign(s, digest, 32, sig, &n), CKR_OK);
	}
	clock_gettime(CLOCK_MONOTONIC, &b);
	t = b.tv_sec - a.tv_sec + (b.tv_nsec - a.tv_nsec) / 1e9;
	printf("%d signatures in %.2f s: %.0f per second\n", SPEED_SIGNATURES, t, SPEED_SIGNATURES / t);
}

int main(void)
{
	CK_SESSION_HANDLE rw, ro;
	CK_OBJECT_HANDLE pub, priv, pub2, priv2, x, y;

	if (!mkdtemp(dir) || setenv("SEP_PKCS11_DIR", dir, 1) != 0 || C_GetFunctionList(&f) != CKR_OK)
		return 2;
	test_der();
	test_before_init();
	test_slot();
	test_sessions();
	IS(f->C_OpenSession(0, CKF_SERIAL_SESSION | CKF_RW_SESSION, NULL, NULL, &rw), CKR_OK);
	IS(f->C_OpenSession(0, CKF_SERIAL_SESSION, NULL, NULL, &ro), CKR_OK);
	test_bad_generate(rw, ro);
	test_folders(rw);
	IS(make_key(rw, "a", &pub, &priv), CKR_OK);
	IS(make_key(rw, "b", &pub2, &priv2), CKR_OK);
	IS(make_key(rw, "a", &x, &y), CKR_FUNCTION_FAILED);	/* the name is taken */
	if (!failed) {
		test_attributes(rw, pub, priv);
		test_sign(rw, pub, priv, pub2, priv2);
		test_threads_and_fork(rw, (struct job){ pub, priv });
		test_files(rw);
		speed(rw, priv);
		test_find(rw, ro);
		IS(f->C_OpenSession(0, CKF_SERIAL_SESSION, NULL, NULL, &ro), CKR_OK);
		IS(f->C_FindObjectsFinal(rw), CKR_OK);
		test_destroy(rw, ro, pub, priv);
		test_pin(rw, ro);
		test_last_session(&rw);
	}
	f->C_DestroyObject(rw, priv);
	f->C_DestroyObject(rw, priv2);
	IS(f->C_FindObjectsInit(rw, NULL, 0), CKR_OK);
	IS(f->C_Finalize(NULL), CKR_OK);
	IS(f->C_CloseSession(rw), CKR_CRYPTOKI_NOT_INITIALIZED);
	CHECK(rmdir(dir) == 0);
	printf("%d checks passed, %d failed\n", passed, failed);
	return failed != 0;
}
