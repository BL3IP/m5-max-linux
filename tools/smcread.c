// smcread: print SMC float keys on macOS (Apple silicon), for Linux/macOS comparisons.
// Build: clang -O2 -framework IOKit -o smcread smcread.c
// Usage: smcread F0Ac F1Ac TCMb PSTR      -> one line of values, NAN when a key is absent
#include <IOKit/IOKitLib.h>
#include <math.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>

enum { KERNEL_INDEX_SMC = 2, SMC_CMD_READ_BYTES = 5, SMC_CMD_READ_KEYINFO = 9 };

typedef struct { uint8_t major, minor, build, reserved; uint16_t release; } SMCVersion;
typedef struct { uint16_t version, length; uint32_t cpuPLimit, gpuPLimit, memPLimit; } SMCPLimit;
typedef struct { uint32_t dataSize, dataType; uint8_t dataAttributes; } SMCKeyInfo;
typedef struct {
	uint32_t key;
	SMCVersion vers;
	SMCPLimit pLimitData;
	SMCKeyInfo keyInfo;
	uint8_t result, status, data8;
	uint32_t data32;
	uint8_t bytes[32];
} SMCKeyData;

static uint32_t fourcc(const char *s) { return (uint32_t)s[0] << 24 | (uint32_t)s[1] << 16 | (uint32_t)s[2] << 8 | (uint32_t)s[3]; }

static int call(io_connect_t c, SMCKeyData *in, SMCKeyData *out)
{
	size_t n = sizeof(*out);
	return IOConnectCallStructMethod(c, KERNEL_INDEX_SMC, in, sizeof(*in), out, &n) == kIOReturnSuccess && out->result == 0 ? 0 : -1;
}

static double read_key(io_connect_t c, const char *name)
{
	SMCKeyData in = {0}, out = {0};
	in.key = fourcc(name);
	in.data8 = SMC_CMD_READ_KEYINFO;
	if (call(c, &in, &out))
		return NAN;
	in.keyInfo.dataSize = out.keyInfo.dataSize;
	uint32_t type = out.keyInfo.dataType;
	in.data8 = SMC_CMD_READ_BYTES;
	memset(&out, 0, sizeof(out));
	if (call(c, &in, &out))
		return NAN;
	if (type == fourcc("flt ") && in.keyInfo.dataSize == 4) {
		float f;
		memcpy(&f, out.bytes, 4);
		return f;
	}
	if (type == fourcc("ui8 "))
		return out.bytes[0];
	if (type == fourcc("ui16"))
		return (double)(out.bytes[0] << 8 | out.bytes[1]);
	return NAN;
}

int main(int argc, char **argv)
{
	io_service_t svc = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("AppleSMC"));
	io_connect_t conn;
	if (!svc || IOServiceOpen(svc, mach_task_self(), 0, &conn) != kIOReturnSuccess) {
		fprintf(stderr, "smcread: cannot open AppleSMC\n");
		return 1;
	}
	for (int i = 1; i < argc; i++)
		printf("%s%.1f", i > 1 ? "," : "", read_key(conn, argv[i]));
	printf("\n");
	IOServiceClose(conn);
	return 0;
}
