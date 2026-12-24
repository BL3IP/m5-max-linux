// SPDX-License-Identifier: MIT
// How much memory does a GPU client keep after one large compute job, while it goes on with small
// ones? The large jobs need private memory (a 4 or 8 KiB array per thread) and overlap, so the
// driver spreads them over its compute channels and grows the pool of each.
//
// gcc -O2 gpu-pool-idle.c -o gpu-pool-idle -lEGL -lGLESv2
// ./gpu-pool-idle [bytes per thread, 4096] [ms between small jobs, 1000] [seconds, 14]
#include <EGL/egl.h>
#include <EGL/eglext.h>
#include <GLES3/gl31.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <unistd.h>

#define BIG_JOBS 12

static double now(void)
{
	struct timespec t;

	clock_gettime(CLOCK_MONOTONIC, &t);
	return t.tv_sec + t.tv_nsec / 1e9;
}

static long avail_mb(void)
{
	char line[128];
	long kb = 0;
	FILE *f = fopen("/proc/meminfo", "r");

	while (f && fgets(line, sizeof(line), f))
		if (sscanf(line, "MemAvailable: %ld", &kb) == 1)
			break;
	if (f)
		fclose(f);
	return kb / 1024;
}

static GLuint program(int words, int rounds)
{
	char src[1024], log[1024];
	const char *s = src;
	GLint ok;
	GLuint sh = glCreateShader(GL_COMPUTE_SHADER), p = glCreateProgram();

	snprintf(src, sizeof(src),
		 "#version 310 es\n"
		 "layout(local_size_x = 64) in;\n"
		 "layout(std430, binding = 0) buffer B { uint v[]; };\n"
		 "void main() {\n"
		 "  uint a[%d], i = gl_GlobalInvocationID.x %% 65536u, x = v[i];\n"
		 "  for (uint k = 0u; k < %du; k++) a[k] = x + k;\n"
		 "  for (uint k = 0u; k < %du; k++) { x = x * 1664525u + 1013904223u;\n"
		 "    a[x %% %du] += a[(x >> 7) %% %du]; }\n"
		 "  for (uint k = 0u; k < %du; k++) x ^= a[k];\n"
		 "  v[i] = x; }\n", words, words, rounds, words, words, words);
	glShaderSource(sh, 1, &s, 0);
	glCompileShader(sh);
	glGetShaderiv(sh, GL_COMPILE_STATUS, &ok);
	if (!ok) {
		glGetShaderInfoLog(sh, sizeof(log), 0, log);
		printf("shader: %s\n", log);
		exit(1);
	}
	glAttachShader(p, sh);
	glLinkProgram(p);
	return p;
}

int main(int argc, char **argv)
{
	int bytes = argc > 1 ? atoi(argv[1]) : 4096, gap = argc > 2 ? atoi(argv[2]) : 1000;
	int seconds = argc > 3 ? atoi(argv[3]) : 14, slow = 0, jobs = 0, shown = -1;
	EGLint n, ca[] = { EGL_CONTEXT_MAJOR_VERSION, 3, EGL_CONTEXT_MINOR_VERSION, 1, EGL_NONE };
	EGLint a[] = { EGL_RENDERABLE_TYPE, EGL_OPENGL_ES3_BIT, EGL_SURFACE_TYPE, 0, EGL_NONE };
	EGLDisplay d = eglGetPlatformDisplay(EGL_PLATFORM_SURFACELESS_MESA, EGL_DEFAULT_DISPLAY, 0);
	GLuint b[BIG_JOBS], big, small;
	EGLConfig c;
	EGLContext x;
	double t0, worst = 0;
	long base;

	if (!eglInitialize(d, 0, 0) || !eglBindAPI(EGL_OPENGL_ES_API) ||
	    !eglChooseConfig(d, a, &c, 1, &n))
		return 1;
	x = eglCreateContext(d, n ? c : 0, 0, ca);
	if (!eglMakeCurrent(d, 0, 0, x))
		return 1;
	printf("%s, %d bytes per thread, a small job every %d ms\n", glGetString(GL_RENDERER),
	       bytes, gap);
	glGenBuffers(BIG_JOBS, b);
	for (int i = 0; i < BIG_JOBS; i++) {
		glBindBuffer(GL_SHADER_STORAGE_BUFFER, b[i]);
		glBufferData(GL_SHADER_STORAGE_BUFFER, 65536 * 4, calloc(65536, 4), GL_DYNAMIC_COPY);
	}
	big = program(bytes / 4, 4000);
	small = program(4, 16);

	/* A few small jobs first: what the client needs without the large one. */
	glUseProgram(small);
	glBindBufferBase(GL_SHADER_STORAGE_BUFFER, 0, b[0]);
	for (int i = 0; i < 5; i++) {
		glDispatchCompute(16, 1, 1);
		glFinish();
	}
	base = avail_mb();

	t0 = now();
	glUseProgram(big);
	for (int i = 0; i < BIG_JOBS; i++) {
		glBindBufferBase(GL_SHADER_STORAGE_BUFFER, 0, b[i]);
		glDispatchCompute(4096, 1, 1);
		glFlush();
	}
	glFinish();
	printf("   large jobs: %.0f ms, then %ld MB more than before them\n", (now() - t0) * 1e3,
	       base - avail_mb());

	glUseProgram(small);
	glBindBufferBase(GL_SHADER_STORAGE_BUFFER, 0, b[0]);
	t0 = now();
	while (now() - t0 < seconds) {
		double s, ms;

		usleep(gap * 1000);
		s = now();
		glDispatchCompute(16, 1, 1);
		glFinish();
		ms = (now() - s) * 1e3;
		jobs++;
		if (ms > 4.2) {
			slow++;
			printf("   slow small job at %.1f s: %.1f ms\n", s - t0, ms);
		}
		worst = ms > worst ? ms : worst;
		if ((int)(s - t0) != shown) {
			shown = s - t0;
			printf("   %2d s: %ld MB\n", shown, base - avail_mb());
		}
	}
	printf("   small jobs: %d, slower than 4.2 ms: %d, worst %.1f ms\n", jobs, slow, worst);
	return 0;
}
