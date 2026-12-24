/* SPDX-License-Identifier: MIT */
/*
 * Can Apple's JPEG decoder write into a buffer that somebody else allocated?
 * Decodes one baseline JPEG twice: into the driver's own buffer, then into a
 * buffer from the DMA heap that is imported into the CAPTURE queue. Both results
 * have to be the same. Without linux#8099 the second decode ends with an error
 * on an M5 Max, and the kernel log has a DART fault.
 *
 * Build: cc -O2 -Wall -o jpeg-import jpeg-import.c
 * Run:   ffmpeg -f lavfi -i testsrc2=s=1920x1088 -frames:v 1 -pix_fmt yuvj420p in.jpg
 *        sudo ./jpeg-import 1920 1088 in.jpg out.raw
 */
#include <errno.h>
#include <fcntl.h>
#include <linux/dma-buf.h>
#include <linux/dma-heap.h>
#include <linux/videodev2.h>
#include <poll.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/ioctl.h>
#include <sys/mman.h>
#include <unistd.h>

#define DECODER		"apple-jpeg-dec"
#define JPEG_MAX	(8u << 20)
#define OUT		V4L2_BUF_TYPE_VIDEO_OUTPUT_MPLANE	/* the JPEG */
#define CAP		V4L2_BUF_TYPE_VIDEO_CAPTURE_MPLANE	/* the picture */

struct picture {
	void *data;
	size_t size;
	struct v4l2_pix_format_mplane fmt;
};

/* Print what went wrong and return the negative errno. */
static int bad(const char *what, int err)
{
	printf("   %s: errno %d (%s)\n", what, err, strerror(err));
	return -err;
}

/* The number of the video node differs from Mac to Mac, its name does not. */
static int open_decoder(char *path, size_t len)
{
	for (int i = 0; i < 256; i++) {
		char name[64] = "";
		FILE *f;

		snprintf(path, len, "/sys/class/video4linux/video%d/name", i);
		f = fopen(path, "r");
		if (!f)
			continue;
		if (!fgets(name, sizeof(name), f))
			name[0] = 0;
		fclose(f);
		name[strcspn(name, "\n")] = 0;
		snprintf(path, len, "/dev/video%d", i);
		if (!strcmp(name, DECODER))
			return open(path, O_RDWR | O_NONBLOCK | O_CLOEXEC);
	}
	errno = ENODEV;
	return -1;
}

static int heap_alloc(size_t size)
{
	struct dma_heap_allocation_data d = { .fd_flags = O_RDWR | O_CLOEXEC };
	size_t page = sysconf(_SC_PAGESIZE);
	int ret, heap = open("/dev/dma_heap/system", O_RDONLY | O_CLOEXEC);

	if (heap < 0)
		return -1;
	d.len = (size + page - 1) / page * page;
	ret = ioctl(heap, DMA_HEAP_IOCTL_ALLOC, &d);
	close(heap);
	return ret < 0 ? -1 : (int)d.fd;
}

static int queue(int fd, unsigned int type, unsigned int memory, int dmabuf,
		 size_t used, size_t size)
{
	struct v4l2_plane plane = { .bytesused = used, .length = size };
	struct v4l2_buffer b = {
		.type = type, .memory = memory, .m.planes = &plane, .length = 1,
	};

	if (memory == V4L2_MEMORY_DMABUF)
		plane.m.fd = dmabuf;
	return ioctl(fd, VIDIOC_QBUF, &b);
}

static void *map_own(int fd, unsigned int type, size_t *size)
{
	struct v4l2_plane plane = { 0 };
	struct v4l2_buffer b = {
		.type = type, .memory = V4L2_MEMORY_MMAP, .m.planes = &plane, .length = 1,
	};

	if (ioctl(fd, VIDIOC_QUERYBUF, &b) < 0)
		return MAP_FAILED;
	*size = plane.length;
	return mmap(NULL, plane.length, PROT_READ | PROT_WRITE, MAP_SHARED, fd,
		    plane.m.mem_offset);
}

/* One decode on an open decoder. import: 0 for the driver's own buffer, 1 for one from the DMA heap. */
static int decode(int fd, int import, unsigned int w, unsigned int h,
		  const void *jpeg, size_t jpeg_size, struct picture *pic)
{
	unsigned int memory = import ? V4L2_MEMORY_DMABUF : V4L2_MEMORY_MMAP;
	struct v4l2_event_subscription sub = { .type = V4L2_EVENT_SOURCE_CHANGE };
	struct v4l2_requestbuffers req = { .count = 1, .type = OUT, .memory = V4L2_MEMORY_MMAP };
	struct dma_buf_sync sync = { .flags = DMA_BUF_SYNC_START | DMA_BUF_SYNC_READ };
	struct v4l2_format f = { .type = OUT };
	struct v4l2_plane plane = { 0 };
	struct v4l2_buffer b = { .type = CAP, .memory = memory, .m.planes = &plane, .length = 1 };
	struct pollfd p = { .fd = fd, .events = POLLPRI };
	int type, buf = -1;
	size_t size;
	void *map;

	f.fmt.pix_mp.width = w;
	f.fmt.pix_mp.height = h;
	f.fmt.pix_mp.pixelformat = V4L2_PIX_FMT_JPEG;
	f.fmt.pix_mp.num_planes = 1;
	f.fmt.pix_mp.plane_fmt[0].sizeimage = JPEG_MAX;
	if (ioctl(fd, VIDIOC_S_FMT, &f) < 0)
		return bad("S_FMT for the JPEG", errno);
	if (ioctl(fd, VIDIOC_SUBSCRIBE_EVENT, &sub) < 0)
		return bad("SUBSCRIBE_EVENT", errno);

	/* Hand over the JPEG; the driver reads size and format of the picture from it. */
	if (ioctl(fd, VIDIOC_REQBUFS, &req) < 0)
		return bad("REQBUFS for the JPEG", errno);
	map = map_own(fd, OUT, &size);
	if (map == MAP_FAILED)
		return bad("mapping the JPEG buffer", errno);
	if (jpeg_size > size)
		return bad("the JPEG is larger than the driver's buffer", EFBIG);
	memcpy(map, jpeg, jpeg_size);
	munmap(map, size);
	type = OUT;
	if (ioctl(fd, VIDIOC_STREAMON, &type) < 0)
		return bad("STREAMON for the JPEG", errno);
	if (queue(fd, OUT, V4L2_MEMORY_MMAP, -1, jpeg_size, size) < 0)
		return bad("QBUF for the JPEG", errno);
	if (poll(&p, 1, 3000) != 1)
		return bad("the driver did not recognise the JPEG within 3 s", ETIMEDOUT);

	f = (struct v4l2_format){ .type = CAP };
	if (ioctl(fd, VIDIOC_G_FMT, &f) < 0)
		return bad("G_FMT for the picture", errno);
	pic->fmt = f.fmt.pix_mp;
	if (pic->fmt.num_planes != 1 || pic->fmt.width < w || pic->fmt.height < h)
		return bad("the picture has another size or layout than expected", EINVAL);
	size = pic->fmt.plane_fmt[0].sizeimage;

	/* The buffer for the picture: this is what differs between the two decodes. */
	req = (struct v4l2_requestbuffers){ .count = 1, .type = CAP, .memory = memory };
	if (ioctl(fd, VIDIOC_REQBUFS, &req) < 0)
		return bad("REQBUFS for the picture", errno);
	if (import) {
		buf = heap_alloc(size);
		if (buf < 0)
			return bad("allocating from /dev/dma_heap/system", errno);
		map = mmap(NULL, size, PROT_READ | PROT_WRITE, MAP_SHARED, buf, 0);
	} else {
		map = map_own(fd, CAP, &size);
	}
	if (map == MAP_FAILED)
		return bad("mapping the picture buffer", errno);
	type = CAP;
	if (ioctl(fd, VIDIOC_STREAMON, &type) < 0)
		return bad("STREAMON for the picture", errno);
	if (queue(fd, CAP, memory, buf, 0, size) < 0)
		return bad("QBUF for the picture", errno);

	p.events = POLLIN;
	if (poll(&p, 1, 3000) != 1)
		return bad("no picture within 3 s", ETIMEDOUT);
	if (ioctl(fd, VIDIOC_DQBUF, &b) < 0)
		return bad("DQBUF for the picture", errno);
	/* A decode that went wrong comes back with a flag instead of an errno. */
	if (b.flags & V4L2_BUF_FLAG_ERROR)
		return bad("the decoder reports an error, see the kernel log", EIO);

	if (import && ioctl(buf, DMA_BUF_IOCTL_SYNC, &sync) < 0)
		return bad("DMA_BUF_IOCTL_SYNC", errno);
	pic->size = pic->fmt.plane_fmt[0].sizeimage;
	pic->data = malloc(pic->size);
	if (!pic->data)
		return bad("malloc", errno);
	memcpy(pic->data, map, pic->size);
	munmap(map, size);
	if (buf >= 0)
		close(buf);
	return 0;
}

/* Every decode gets a freshly opened decoder, so that nothing is left from the other one. */
static int run(int import, unsigned int w, unsigned int h, const void *jpeg, size_t jpeg_size,
	       struct picture *pic)
{
	char path[64];
	int ret, fd = open_decoder(path, sizeof(path));

	printf("%s:\n", import ? "imported buffer from the DMA heap" : "the driver's own buffer");
	if (fd < 0)
		return bad(errno == ENODEV ? "no video node called " DECODER : path, errno);
	ret = decode(fd, import, w, h, jpeg, jpeg_size, pic);
	close(fd);
	if (!ret)
		printf("   %s, %ux%u %.4s, %u bytes a row, %zu bytes\n", path, pic->fmt.width,
		       pic->fmt.height, (const char *)&pic->fmt.pixelformat,
		       pic->fmt.plane_fmt[0].bytesperline, pic->size);
	return ret;
}

int main(int argc, char **argv)
{
	struct picture own = { 0 }, imported = { 0 };
	unsigned int w, h;
	size_t size, i, differ = 0;
	void *jpeg;
	FILE *f;
	int ret;

	if (argc != 5) {
		fprintf(stderr, "usage: %s WIDTH HEIGHT in.jpg out.raw\n", argv[0]);
		return 2;
	}
	w = strtoul(argv[1], NULL, 0);
	h = strtoul(argv[2], NULL, 0);
	jpeg = malloc(JPEG_MAX);
	f = fopen(argv[3], "rb");
	if (!f || !jpeg) {
		perror(argv[3]);
		return 2;
	}
	size = fread(jpeg, 1, JPEG_MAX, f);
	fclose(f);

	ret = run(0, w, h, jpeg, size, &own);
	if (ret) {
		printf("FAIL: not even the driver's own buffer works, errno %d\n", -ret);
		return 1;
	}
	ret = run(1, w, h, jpeg, size, &imported);
	if (ret) {
		printf("FAIL: the decoder can't write into an imported buffer, errno %d\n", -ret);
		return 1;
	}
	f = fopen(argv[4], "wb");
	if (!f || fwrite(imported.data, 1, imported.size, f) != imported.size || fclose(f)) {
		perror(argv[4]);
		return 2;
	}
	if (own.size != imported.size) {
		printf("FAIL: %zu and %zu bytes\n", own.size, imported.size);
		return 1;
	}
	for (i = 0; i < own.size; i++)
		differ += ((char *)own.data)[i] != ((char *)imported.data)[i];
	if (differ) {
		printf("FAIL: %zu of %zu bytes differ\n", differ, own.size);
		return 1;
	}
	printf("PASS: both pictures are the same, %zu bytes\n", own.size);
	return 0;
}
