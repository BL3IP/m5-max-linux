// SPDX-License-Identifier: MIT
/*
 * One process, N OpenGL ES contexts, each drawing into its own picture, as a Qt Quick program
 * with one context per window does. The contexts open one after the other while the earlier ones
 * draw. Counts contexts whose picture is wrong at the end.
 *
 *   cc -O2 -o glctx glctx.c -lEGL -lGLESv2
 *   ./glctx 24 200 2>err; sort err | uniq -c
 */
#include <EGL/egl.h>
#include <EGL/eglext.h>
#include <GLES2/gl2.h>
#include <stdio.h>
#include <stdlib.h>
#include <unistd.h>

#define SIZE 1024

static const char *vs = "attribute vec2 p; void main() { gl_Position = vec4(p, 0.0, 1.0); }";
static const char *fs = "precision highp float; uniform vec4 c; void main() { float a = 0.0;"
			"for (int i = 0; i < 64; i++) a += sin(gl_FragCoord.x * float(i)) * 1e-9;"
			"gl_FragColor = c + vec4(a); }";

static GLuint shader(GLenum type, const char *src)
{
	GLuint s = glCreateShader(type);

	glShaderSource(s, 1, &src, NULL);
	glCompileShader(s);
	return s;
}

static void draw(EGLDisplay dpy, EGLContext *ctx, GLint *color, int n, float red)
{
	for (int i = 0; i < n; i++) {
		if (ctx[i] == EGL_NO_CONTEXT)
			continue;
		eglMakeCurrent(dpy, EGL_NO_SURFACE, EGL_NO_SURFACE, ctx[i]);
		glUniform4f(color[i], red, (i & 15) / 15.0f, 0.5f, 1.0f);
		glDrawArrays(GL_TRIANGLES, 0, 3);
		glFlush();
	}
}

int main(int argc, char **argv)
{
	int n = argc > 1 ? atoi(argv[1]) : 16, rounds = argc > 2 ? atoi(argv[2]) : 100;
	static const float quad[] = { -1, -1, 3, -1, -1, 3 };
	static const EGLint attr[] = { EGL_CONTEXT_CLIENT_VERSION, 2, EGL_NONE };
	EGLContext *ctx = calloc(n, sizeof(*ctx));
	GLint *color = calloc(n, sizeof(*color));
	EGLDisplay dpy;
	int bad = 0, failed = 0;

	if (!ctx || !color)
		return 2;
	dpy = eglGetPlatformDisplay(EGL_PLATFORM_SURFACELESS_MESA, EGL_DEFAULT_DISPLAY, NULL);
	if (!eglInitialize(dpy, NULL, NULL) || !eglBindAPI(EGL_OPENGL_ES_API))
		return 2;

	for (int i = 0; i < n; i++) {
		GLuint tex, fbo, prog;

		ctx[i] = eglCreateContext(dpy, EGL_NO_CONFIG_KHR, EGL_NO_CONTEXT, attr);
		if (ctx[i] == EGL_NO_CONTEXT ||
		    !eglMakeCurrent(dpy, EGL_NO_SURFACE, EGL_NO_SURFACE, ctx[i])) {
			printf("context %d: EGL error %#x\n", i, eglGetError());
			ctx[i] = EGL_NO_CONTEXT;
			failed++;
			continue;
		}
		if (i == 0)
			printf("%s, pid %d\n", glGetString(GL_RENDERER), getpid());
		glGenTextures(1, &tex);
		glBindTexture(GL_TEXTURE_2D, tex);
		glTexImage2D(GL_TEXTURE_2D, 0, GL_RGBA, SIZE, SIZE, 0, GL_RGBA, GL_UNSIGNED_BYTE, NULL);
		glGenFramebuffers(1, &fbo);
		glBindFramebuffer(GL_FRAMEBUFFER, fbo);
		glFramebufferTexture2D(GL_FRAMEBUFFER, GL_COLOR_ATTACHMENT0, GL_TEXTURE_2D, tex, 0);
		glViewport(0, 0, SIZE, SIZE);
		prog = glCreateProgram();
		glAttachShader(prog, shader(GL_VERTEX_SHADER, vs));
		glAttachShader(prog, shader(GL_FRAGMENT_SHADER, fs));
		glBindAttribLocation(prog, 0, "p");
		glLinkProgram(prog);
		glUseProgram(prog);
		color[i] = glGetUniformLocation(prog, "c");
		glEnableVertexAttribArray(0);
		glVertexAttribPointer(0, 2, GL_FLOAT, GL_FALSE, 0, quad);
		/* Let the open contexts draw and rest a few times before the next one comes. */
		for (int r = 0; r < 4; r++) {
			draw(dpy, ctx, color, i + 1, 0.0f);
			draw(dpy, ctx, color, i + 1, 0.0f);
			usleep(20000);
		}
	}

	/* The last round leaves a colour that no earlier round used. */
	for (int r = 1; r <= rounds; r++)
		draw(dpy, ctx, color, n, r == rounds ? 1.0f : 0.0f);

	for (int i = 0; i < n; i++) {
		unsigned char px[4] = { 0 };

		if (ctx[i] == EGL_NO_CONTEXT)
			continue;
		eglMakeCurrent(dpy, EGL_NO_SURFACE, EGL_NO_SURFACE, ctx[i]);
		glReadPixels(SIZE / 2, SIZE / 2, 1, 1, GL_RGBA, GL_UNSIGNED_BYTE, px);
		if (px[0] < 250 || abs(px[1] - (i & 15) * 17) > 2) {
			printf("context %d: wrong picture %d %d %d %d\n", i, px[0], px[1], px[2], px[3]);
			bad++;
		}
	}
	printf("%d contexts, %d rounds: %d not created, %d wrong\n", n, rounds, failed, bad);
	return failed || bad;
}
