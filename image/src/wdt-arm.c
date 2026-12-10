/*
 * wdt-arm: open a watchdog device, optionally set its timeout, write one
 * non-magic byte and close it again WITHOUT the magic 'V'.  The hardware
 * watchdog is left running and unpetted, so it resets the SoC after
 * <timeout> seconds unless another kernel/driver takes it over.
 *
 *   wdt-arm [device] [timeout_seconds]
 */
#include <fcntl.h>
#include <linux/watchdog.h>
#include <stdio.h>
#include <stdlib.h>
#include <sys/ioctl.h>
#include <unistd.h>

int main(int argc, char **argv)
{
	const char *dev = argc > 1 ? argv[1] : "/dev/watchdog0";
	int t = argc > 2 ? atoi(argv[2]) : 0;
	int cur = -1;
	int fd = open(dev, O_WRONLY | O_CLOEXEC);

	if (fd < 0) {
		perror(dev);
		return 1;
	}
	if (t > 0 && ioctl(fd, WDIOC_SETTIMEOUT, &t) < 0)
		perror("WDIOC_SETTIMEOUT (continuing with current timeout)");
	ioctl(fd, WDIOC_GETTIMEOUT, &cur);
	if (write(fd, "x", 1) != 1) {
		perror("write");
		return 1;
	}
	close(fd);
	printf("wdt-arm: %s left armed, timeout=%d s, closed without magic\n", dev, cur);
	return 0;
}
