// SPDX-License-Identifier: MIT
/* kms-frame-times /dev/dri/cardN: shows plain frames on the built-in panel at eight rates and measures when
 * they appear, with VRR_ENABLED off and on. Run it as root without a desktop (systemctl stop gdm).
 * Build: gcc -O2 kms-frame-times.c -o kms-frame-times $(pkg-config --cflags --libs libdrm) -lm */
#include <errno.h>
#include <fcntl.h>
#include <math.h>
#include <poll.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <time.h>
#include <unistd.h>
#include <drm_fourcc.h>
#include <xf86drm.h>
#include <xf86drmMode.h>
static int fd;
static double flip;
static int done;
static double now(void)
{
	struct timespec t;
	clock_gettime(CLOCK_MONOTONIC, &t);
	return t.tv_sec * 1e3 + t.tv_nsec / 1e6;
}
static void ev(int f, unsigned s, unsigned sec, unsigned us, void *d)
{
	flip = sec * 1e3 + us / 1e3;
	done = 1;
}
static uint32_t prop(uint32_t o, uint32_t type, const char *n, uint64_t *v)
{
	drmModeObjectProperties *p = drmModeObjectGetProperties(fd, o, type);
	uint32_t r = 0;
	for (uint32_t i = 0; p && i < p->count_props; i++) {
		drmModePropertyRes *q = drmModeGetProperty(fd, p->props[i]);
		if (!strcmp(q->name, n)) {
			r = q->prop_id;
			if (v)
				*v = p->prop_values[i];
		}
		drmModeFreeProperty(q);
	}
	return r;
}
int main(int c, char **v)
{
	fd = open(v[1], O_RDWR | O_CLOEXEC);
	if (fd < 0 || drmSetMaster(fd))
		return perror("master"), 1;
	drmSetClientCap(fd, DRM_CLIENT_CAP_UNIVERSAL_PLANES, 1);
	drmSetClientCap(fd, DRM_CLIENT_CAP_ATOMIC, 1);
	drmModeRes *r = drmModeGetResources(fd);
	drmModeConnector *k = 0;
	for (int i = 0; i < r->count_connectors; i++) {
		k = drmModeGetConnector(fd, r->connectors[i]);
		if (k->connector_type == DRM_MODE_CONNECTOR_eDP && k->connection == DRM_MODE_CONNECTED)
			break;
		k = 0;
	}
	if (!k)
		return puts("no panel"), 1;
	drmModeModeInfo *m = 0;
	for (int i = 0; i < k->count_modes; i++) {
		if (!m || k->modes[i].vrefresh > m->vrefresh)
			m = &k->modes[i];
	}
	printf("   mode %s@%d\n", m->name, m->vrefresh);
	drmModeEncoder *e = drmModeGetEncoder(fd, k->encoders[0]);
	int ci = ffs(e->possible_crtcs) - 1;
	uint32_t crtc = r->crtcs[ci], pl = 0;
	drmModePlaneRes *pr = drmModeGetPlaneResources(fd);
	for (uint32_t i = 0; i < pr->count_planes && !pl; i++) {
		drmModePlane *p = drmModeGetPlane(fd, pr->planes[i]);
		uint64_t t = 9;
		prop(p->plane_id, DRM_MODE_OBJECT_PLANE, "type", &t);
		if (p->possible_crtcs & 1 << ci && t == DRM_PLANE_TYPE_PRIMARY)
			pl = p->plane_id;
	}
	uint32_t fb[2], *px[2];
	size_t sz = 0;
	for (int i = 0; i < 2; i++) {
		uint32_t h, pitch;
		uint64_t s;
		if (drmModeCreateDumbBuffer(fd, m->hdisplay, m->vdisplay, 32, 0, &h, &pitch, &s))
			return perror("dumb"), 1;
		sz = s;
		uint32_t hs[4] = {h}, ps[4] = {pitch}, of[4] = {0};
		if (drmModeAddFB2(fd, m->hdisplay, m->vdisplay, DRM_FORMAT_XRGB8888, hs, ps, of, &fb[i], 0))
			return perror("fb"), 1;
		uint64_t o;
		drmModeMapDumbBuffer(fd, h, &o);
		px[i] = mmap(0, s, PROT_READ | PROT_WRITE, MAP_SHARED, fd, o);
		memset(px[i], 0x40 + i, s);
	}
	uint32_t blob;
	drmModeCreatePropertyBlob(fd, m, sizeof *m, &blob);
	uint32_t C = DRM_MODE_OBJECT_CRTC, P = DRM_MODE_OBJECT_PLANE, vp = prop(crtc, C, "VRR_ENABLED", 0),
		 fp = prop(pl, P, "FB_ID", 0);
	if (!vp)
		return puts("no VRR_ENABLED"), 1;
	drmModeAtomicReq *a = drmModeAtomicAlloc();
	drmModeAtomicAddProperty(a, k->connector_id,
				 prop(k->connector_id, DRM_MODE_OBJECT_CONNECTOR, "CRTC_ID", 0), crtc);
	drmModeAtomicAddProperty(a, crtc, prop(crtc, C, "MODE_ID", 0), blob);
	drmModeAtomicAddProperty(a, crtc, prop(crtc, C, "ACTIVE", 0), 1);
	drmModeAtomicAddProperty(a, crtc, vp, 0);
	struct {
		const char *n;
		uint64_t v;
	} s[] = {{"FB_ID", fb[0]},
		 {"CRTC_ID", crtc},
		 {"SRC_X", 0},
		 {"SRC_Y", 0},
		 {"SRC_W", (uint64_t)m->hdisplay << 16},
		 {"SRC_H", (uint64_t)m->vdisplay << 16},
		 {"CRTC_X", 0},
		 {"CRTC_Y", 0},
		 {"CRTC_W", m->hdisplay},
		 {"CRTC_H", m->vdisplay}};
	for (int i = 0; i < 10; i++)
		drmModeAtomicAddProperty(a, pl, prop(pl, P, s[i].n, 0), s[i].v);
	if (drmModeAtomicCommit(fd, a, DRM_MODE_ATOMIC_ALLOW_MODESET, 0))
		return perror("modeset"), 1;
	sleep(1);
	drmEventContext x = {.version = 2, .page_flip_handler = ev};
	double hz[] = {120, 111, 90, 75, 57, 48, 37, 30};
	int cur = 0;
	for (int vrr = 0; vrr < 2; vrr++) {
		drmModeAtomicSetCursor(a, 0);
		drmModeAtomicAddProperty(a, crtc, vp, vrr);
		drmModeAtomicAddProperty(a, pl, fp, fb[cur]);
		int rc = drmModeAtomicCommit(fd, a, DRM_MODE_ATOMIC_ALLOW_MODESET, 0);
		printf("   VRR %s: %s\n", vrr ? "on" : "off", rc ? strerror(errno) : "accepted");
		usleep(500000);
		for (int h = 0; h < 8; h++) {
			double T = 1e3 / hz[h], next = now() + T, last = 0, sum = 0, sq = 0, lo = 1e9, hi = 0;
			int n = 0, bad = 0;
			for (int i = 0; i < 2 * hz[h]; i++) {
				while (now() < next)
					usleep(50);
				next += T;
				cur ^= 1;
				drmModeAtomicSetCursor(a, 0);
				drmModeAtomicAddProperty(a, pl, fp, fb[cur]);
				done = 0;
				if (drmModeAtomicCommit(
					fd, a, DRM_MODE_ATOMIC_NONBLOCK | DRM_MODE_PAGE_FLIP_EVENT, 0)) {
					bad++;
					continue;
				}
				struct pollfd pf = {fd, POLLIN};
				while (!done && poll(&pf, 1, 500) > 0)
					drmHandleEvent(fd, &x);
				if (!done) {
					bad++;
					continue;
				}
				if (last && i > 10) {
					double g = flip - last;
					sum += g;
					sq += g * g;
					n++;
					if (g < lo)
						lo = g;
					if (g > hi)
						hi = g;
				}
				last = flip;
			}
			double av = sum / n;
			printf("     %3.0f frames/s asked (%5.2f ms): shown every %5.2f ms, spread %4.2f, "
			       "%5.2f to %5.2f; %d errors\n",
			       hz[h], T, av, sqrt(fmax(0, sq / n - av * av)), lo, hi, bad);
		}
	}
	drmModeAtomicSetCursor(a, 0);
	drmModeAtomicAddProperty(a, crtc, vp, 0);
	drmModeAtomicCommit(fd, a, DRM_MODE_ATOMIC_ALLOW_MODESET, 0);
	return 0;
}
