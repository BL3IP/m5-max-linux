/* Minimal PID 1 for M5 bring-up, built with the kernel's nolibc.
 * Mounts proc/sys/devtmpfs, prints system info to the console, then idles.
 */
static void put(const char *s)
{
	write(1, s, strlen(s));
}

static void cat(const char *path)
{
	char buf[4096];
	ssize_t n;
	int fd = open(path, O_RDONLY);

	put("\n===== ");
	put(path);
	put(" =====\n");
	if (fd < 0) {
		put("(cannot open)\n");
		return;
	}
	while ((n = read(fd, buf, sizeof(buf))) > 0)
		write(1, buf, n);
	close(fd);
}

int main(void)
{
	mkdir("/proc", 0755);
	mkdir("/sys", 0755);
	mkdir("/dev", 0755);
	mount("proc", "/proc", "proc", 0, 0);
	mount("sysfs", "/sys", "sysfs", 0, 0);
	mount("devtmpfs", "/dev", "devtmpfs", 0, 0);

	put("\n\n*** M5BRINGUP: userspace init reached on Apple M5 Max (J714c) ***\n");
	cat("/proc/version");
	cat("/proc/cpuinfo");
	cat("/proc/meminfo");
	cat("/proc/interrupts");
	cat("/proc/iomem");
	put("\n*** M5BRINGUP: init done, idling ***\n");

	for (;;)
		sleep(3600);
	return 0;
}
