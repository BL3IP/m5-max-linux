// SPDX-License-Identifier: MIT
/* gpu-wake GAP_MS FRAMES: draws one tiny frame every GAP_MS and reports each one that takes more than
 * half a frame at 120 Hz, split into CPU work and waiting. Found the stutter of linux#7993.
 * Build: gcc -O2 gpu-wake.c -o gpu-wake -lEGL -lGLESv2 -lgbm */
#include <EGL/egl.h>
#include <EGL/eglext.h>
#include <GLES2/gl2.h>
#include <fcntl.h>
struct gbm_device;
struct gbm_device *gbm_create_device(int);
#include <stdio.h>
#include <stdlib.h>
#include <time.h>
#include <unistd.h>
static double at(int c)
{
	struct timespec t;
	clock_gettime(c, &t);
	return t.tv_sec * 1e3 + t.tv_nsec / 1e6;
}
int main(int argc, char **argv)
{
	int fd = open("/dev/dri/renderD128", O_RDWR);
	struct gbm_device *g = gbm_create_device(fd);
	EGLDisplay d = eglGetPlatformDisplay(EGL_PLATFORM_GBM_KHR, g, 0);
	eglInitialize(d, 0, 0);
	eglBindAPI(EGL_OPENGL_ES_API);
	EGLint a[] = {EGL_RENDERABLE_TYPE, EGL_OPENGL_ES2_BIT, EGL_SURFACE_TYPE, 0, EGL_NONE}, n,
	       ca[] = {EGL_CONTEXT_CLIENT_VERSION, 2, EGL_NONE};
	EGLConfig c;
	eglChooseConfig(d, a, &c, 1, &n);
	EGLContext x = eglCreateContext(d, c, 0, ca);
	if (!eglMakeCurrent(d, 0, 0, x))
		return 1;
	GLuint t, f;
	glGenTextures(1, &t);
	glBindTexture(GL_TEXTURE_2D, t);
	glTexImage2D(GL_TEXTURE_2D, 0, GL_RGBA, 256, 256, 0, GL_RGBA, GL_UNSIGNED_BYTE, 0);
	glGenFramebuffers(1, &f);
	glBindFramebuffer(GL_FRAMEBUFFER, f);
	glFramebufferTexture2D(GL_FRAMEBUFFER, GL_COLOR_ATTACHMENT0, GL_TEXTURE_2D, t, 0);
	int gap = atoi(argv[1]), m = atoi(argv[2]), slow = 0;
	double t0 = at(CLOCK_MONOTONIC), last = 0, sw = 0, sc = 0, nw = 0, nc = 0;
	for (int i = 0; i < m; i++) {
		usleep(gap * 1000);
		double s = at(CLOCK_MONOTONIC), u = at(CLOCK_THREAD_CPUTIME_ID);
		glClearColor(i & 1, 0, 1, 1);
		glClear(GL_COLOR_BUFFER_BIT);
		glFlush();
		double q = at(CLOCK_MONOTONIC), v = at(CLOCK_THREAD_CPUTIME_ID);
		glFinish();
		double e = at(CLOCK_MONOTONIC), w = at(CLOCK_THREAD_CPUTIME_ID) - u;
		if (e - s > 4.2) {
			slow++;
			sw += e - s;
			sc += w;
			printf("     frame %3d at %6.2f s (%5.2f s after the last slow one): %5.2f ms, "
			       "submit %5.2f (CPU %5.2f), wait %5.2f\n",
			       i, (s - t0) / 1e3, (s - last) / 1e3 * !!last, e - s, q - s, v - u, e - q);
			last = s;
		} else {
			nw += e - s;
			nc += w;
		}
	}
	printf("   gap %d ms: %d of %d slow; others on average %.2f ms with %.2f ms of CPU\n", gap, slow, m,
	       nw / (m - slow), nc / (m - slow));
}
