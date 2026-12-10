/*
 * gpio-pulse CHIP LINE LOW_MS [MTK_GPIO_BASE]
 *
 * Drive a GPIO line low for LOW_MS milliseconds, then high, and leave it high.
 *
 * 1. Preferred: the GPIO character device (v2 uAPI).  After the pulse the
 *    process forks; the child keeps the line requested (and therefore driven
 *    high) until it is killed - across a kexec it is simply never released.
 * 2. Fallback, when the line is owned by a kernel driver or the chardev fails,
 *    and MTK_GPIO_BASE is given: poke the MediaTek GPIO registers through
 *    /dev/mem.  Layout (mt8365, drivers/pinctrl/mediatek/pinctrl-mt8365.c):
 *    DIN at 0x000, DOUT at 0x0A0, DIR at 0x140 (1 = output); one 16-byte
 *    block per 32 pins, +4 = SET, +8 = CLR.
 *
 * Used to hard-reset the MT7663 WiFi/BT chip (GPIO126, high = running) right
 * before kexec'ing back into the stock kernel.
 */
#include <errno.h>
#include <fcntl.h>
#include <linux/gpio.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/ioctl.h>
#include <sys/mman.h>
#include <unistd.h>

static int via_cdev(const char *chip, unsigned int line, int low_ms)
{
	struct gpio_v2_line_request req;
	struct gpio_v2_line_values v;
	pid_t pid;
	int cfd = open(chip, O_RDWR | O_CLOEXEC);

	if (cfd < 0) {
		fprintf(stderr, "gpio-pulse: %s: %s\n", chip, strerror(errno));
		return -1;
	}
	memset(&req, 0, sizeof(req));
	req.offsets[0] = line;
	req.num_lines = 1;
	strcpy(req.consumer, "eight-return");
	req.config.flags = GPIO_V2_LINE_FLAG_OUTPUT;
	req.config.num_attrs = 1;
	req.config.attrs[0].attr.id = GPIO_V2_LINE_ATTR_ID_OUTPUT_VALUES;
	req.config.attrs[0].attr.values = 0;
	req.config.attrs[0].mask = 1;
	if (ioctl(cfd, GPIO_V2_GET_LINE_IOCTL, &req) < 0) {
		fprintf(stderr, "gpio-pulse: request line %u on %s: %s\n", line, chip, strerror(errno));
		close(cfd);
		return -1;
	}
	close(cfd);
	usleep(low_ms * 1000);
	v.bits = 1;
	v.mask = 1;
	if (ioctl(req.fd, GPIO_V2_LINE_SET_VALUES_IOCTL, &v) < 0) {
		fprintf(stderr, "gpio-pulse: set line high: %s\n", strerror(errno));
		close(req.fd);
		return -1;
	}
	fflush(NULL);
	pid = fork();
	if (pid < 0) {
		/* Cannot fork: stay in the foreground holding the line. */
		fprintf(stderr, "gpio-pulse: fork failed, holding the line in the foreground\n");
		for (;;)
			pause();
	}
	if (pid == 0) {
		int nul = open("/dev/null", O_RDWR);

		setsid();
		if (nul >= 0) {
			dup2(nul, 0);
			dup2(nul, 1);
			dup2(nul, 2);
		}
		for (;;)
			pause();
	}
	printf("gpio-pulse: %s line %u low %d ms, now high and held by pid %d (chardev)\n",
	       chip, line, low_ms, (int)pid);
	return 0;
}

#define MTK_DIN 0x000
#define MTK_DOUT 0x0A0
#define MTK_DIR 0x140
#define MTK_MODE 0x1E0 /* 10 pins per 16-byte block, 3 bits per pin, 0 = GPIO */

/*
 * Read the pin back through /dev/mem and, if it is not a GPIO output driving
 * high, force it.  Returns 0 when the pin ends up high, 1 when it had to be
 * forced, -1 when /dev/mem is not usable (IO_STRICT_DEVMEM without
 * iomem=relaxed) or the pin still is not high.
 */
static int devmem_verify(unsigned long base, unsigned int pin)
{
	unsigned int port = (pin >> 5) * 0x10;
	unsigned int mreg = MTK_MODE + (pin / 10) * 0x10, msh = (pin % 10) * 3;
	uint32_t bit = 1u << (pin & 31);
	uint32_t dir, dout, din, mode;
	volatile uint8_t *m;
	int forced = 0;
	int fd = open("/dev/mem", O_RDWR | O_SYNC | O_CLOEXEC);

	if (fd < 0) {
		fprintf(stderr, "gpio-pulse: verify: /dev/mem: %s\n", strerror(errno));
		return -1;
	}
	m = mmap(NULL, 0x1000, PROT_READ | PROT_WRITE, MAP_SHARED, fd, base);
	if (m == MAP_FAILED) {
		fprintf(stderr, "gpio-pulse: verify: mmap 0x%lx: %s\n", base, strerror(errno));
		close(fd);
		return -1;
	}
#define VREG(off) (*(volatile uint32_t *)(m + (off)))
	dir = VREG(MTK_DIR + port);
	dout = VREG(MTK_DOUT + port);
	mode = (VREG(mreg) >> msh) & 7;
	if (mode != 0 || !(dir & bit) || !(dout & bit)) {
		forced = 1;
		VREG(mreg + 8) = 7u << msh;       /* MODE clear: GPIO */
		VREG(MTK_DOUT + port + 4) = bit;  /* DOUT set: high */
		VREG(MTK_DIR + port + 4) = bit;   /* DIR set: output */
		usleep(2000);
	}
	dir = VREG(MTK_DIR + port);
	dout = VREG(MTK_DOUT + port);
	din = VREG(MTK_DIN + port);
	mode = (VREG(mreg) >> msh) & 7;
	printf("gpio-pulse: verify pin %u via /dev/mem: mode=%u dir=%d dout=%d din=%d%s\n", pin, mode,
	       !!(dir & bit), !!(dout & bit), !!(din & bit), forced ? " (FORCED high)" : "");
	munmap((void *)m, 0x1000);
	close(fd);
	if (mode != 0 || !(dir & bit) || !(dout & bit))
		return -1;
	return forced;
}

static int via_devmem(unsigned long base, unsigned int pin, int low_ms)
{
	unsigned int port = (pin >> 5) * 0x10;
	uint32_t bit = 1u << (pin & 31);
	uint32_t dir, dout, din;
	volatile uint8_t *m;
	int fd = open("/dev/mem", O_RDWR | O_SYNC | O_CLOEXEC);

	if (fd < 0) {
		fprintf(stderr, "gpio-pulse: /dev/mem: %s\n", strerror(errno));
		return -1;
	}
	m = mmap(NULL, 0x1000, PROT_READ | PROT_WRITE, MAP_SHARED, fd, base);
	if (m == MAP_FAILED) {
		fprintf(stderr, "gpio-pulse: mmap 0x%lx: %s\n", base, strerror(errno));
		close(fd);
		return -1;
	}
#define REG(off) (*(volatile uint32_t *)(m + (off)))
	REG(MTK_DOUT + port + 8) = bit; /* DOUT clear: low */
	REG(MTK_DIR + port + 4) = bit;  /* DIR set: output */
	usleep(low_ms * 1000);
	REG(MTK_DOUT + port + 4) = bit; /* DOUT set: high */
	usleep(2000);
	dir = REG(MTK_DIR + port);
	dout = REG(MTK_DOUT + port);
	din = REG(MTK_DIN + port);
	printf("gpio-pulse: pin %u low %d ms, now high via /dev/mem 0x%lx (dir=%d dout=%d din=%d)\n",
	       pin, low_ms, base, !!(dir & bit), !!(dout & bit), !!(din & bit));
	munmap((void *)m, 0x1000);
	close(fd);
	return ((dout & bit) && (dir & bit)) ? 0 : -1;
}

int main(int argc, char **argv)
{
	unsigned int line;
	int low_ms;

	if (argc < 4) {
		fprintf(stderr, "usage: gpio-pulse CHIP LINE LOW_MS [MTK_GPIO_BASE]\n");
		return 2;
	}
	line = strtoul(argv[2], NULL, 0);
	low_ms = atoi(argv[3]);
	if (via_cdev(argv[1], line, low_ms) == 0) {
		/* belt and braces: the registers must say "GPIO, output, high" */
		if (argc > 4)
			devmem_verify(strtoul(argv[4], NULL, 0), line);
		return 0;
	}
	if (argc > 4) {
		fprintf(stderr, "gpio-pulse: falling back to /dev/mem\n");
		if (via_devmem(strtoul(argv[4], NULL, 0), line, low_ms) == 0) {
			devmem_verify(strtoul(argv[4], NULL, 0), line);
			return 0;
		}
	}
	return 1;
}
