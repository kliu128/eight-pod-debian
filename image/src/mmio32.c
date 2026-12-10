/*
 * mmio32 ADDR [VALUE]
 *
 * Read (and with VALUE, first write) one 32-bit register through /dev/mem.
 * Prints the value read as 0x%08x.  Used by eight-return.sh to check that the
 * MediaTek watchdog is still armed after its driver was unbound, and to pet it.
 * Needs the region to be free (driver unbound) or iomem=relaxed.
 */
#include <errno.h>
#include <fcntl.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <unistd.h>

int main(int argc, char **argv)
{
	unsigned long addr, page, off;
	volatile uint8_t *m;
	int fd;

	if (argc < 2) {
		fprintf(stderr, "usage: mmio32 ADDR [VALUE]\n");
		return 2;
	}
	addr = strtoul(argv[1], NULL, 0);
	page = addr & ~0xfffUL;
	off = addr & 0xffcUL;
	fd = open("/dev/mem", (argc > 2 ? O_RDWR : O_RDONLY) | O_SYNC | O_CLOEXEC);
	if (fd < 0) {
		fprintf(stderr, "mmio32: /dev/mem: %s\n", strerror(errno));
		return 1;
	}
	m = mmap(NULL, 0x1000, argc > 2 ? PROT_READ | PROT_WRITE : PROT_READ, MAP_SHARED, fd, page);
	if (m == MAP_FAILED) {
		fprintf(stderr, "mmio32: mmap 0x%lx: %s\n", page, strerror(errno));
		return 1;
	}
	if (argc > 2)
		*(volatile uint32_t *)(m + off) = (uint32_t)strtoul(argv[2], NULL, 0);
	printf("0x%08x\n", *(volatile uint32_t *)(m + off));
	return 0;
}
