// ramlog: keep a file in the reserved (no-map) RAM log regions of the Eight Pod RAM test image.
//   ramlog write <file> [seq [mask]]   copy <file> into every region (32-byte header + data), verify;
//                                     mask (hex) limits it to some regions, bit 0 = first region
//   ramlog info                 show what each region holds
// The regions are declared in the board device tree (eightram@...); a region is only touched if
// /proc/iomem lists it as "reserved", so System RAM is never written. Content survives a SoC
// reset and is read back from a stock-kernel kexec visit (device/ram.py dump).
#define _GNU_SOURCE
#include <ctype.h>
#include <fcntl.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <strings.h>
#include <sys/mman.h>
#include <unistd.h>

static const uint64_t regions[] = { 0x58000000ULL, 0x70000000ULL, 0x90000000ULL, 0xb0000000ULL,
				    0xd0000000ULL, 0xe8000000ULL, 0x110000000ULL, 0x130000000ULL };
#define NREG (sizeof(regions) / sizeof(regions[0]))
#define SIZE 0x200000UL
#define HDR 32

static uint32_t crc32(const uint8_t *p, size_t n)
{
	uint32_t c = 0xffffffffu;
	while (n--) {
		c ^= *p++;
		for (int k = 0; k < 8; k++)
			c = (c >> 1) ^ (0xedb88320u & -(c & 1));
	}
	return ~c;
}

// 1 if a top-level /proc/iomem entry named "reserved" covers [a, a+SIZE)
static int is_reserved(uint64_t a)
{
	FILE *f = fopen("/proc/iomem", "r");
	char line[256];
	int ok = 0;
	if (!f)
		return 0;
	while (fgets(line, sizeof line, f)) {
		unsigned long long lo, hi;
		char name[128];
		if (line[0] == ' ')
			continue;
		if (sscanf(line, "%llx-%llx : %127[^\n]", &lo, &hi, name) != 3)
			continue;
		if (lo <= a && a + SIZE - 1 <= hi)
			ok = strcasecmp(name, "reserved") == 0;
	}
	fclose(f);
	return ok;
}

int main(int argc, char **argv)
{
	if (argc >= 2 && !strcmp(argv[1], "info")) {
		int fd = open("/dev/mem", O_RDONLY | O_SYNC);
		if (fd < 0) { perror("/dev/mem"); return 1; }
		for (unsigned r = 0; r < NREG; r++) {
			if (!is_reserved(regions[r])) { printf("0x%09llx not reserved\n", (unsigned long long)regions[r]); continue; }
			volatile uint32_t *m = mmap(NULL, SIZE, PROT_READ, MAP_SHARED, fd, (off_t)regions[r]);
			if (m == MAP_FAILED) { printf("0x%09llx mmap failed\n", (unsigned long long)regions[r]); continue; }
			uint32_t h[HDR / 4];
			for (int i = 0; i < HDR / 4; i++) h[i] = m[i];
			if (memcmp(h, "EIGHTRAM", 8)) printf("0x%09llx empty\n", (unsigned long long)regions[r]);
			else printf("0x%09llx seq %u, %u bytes\n", (unsigned long long)regions[r], h[2], h[3]);
			munmap((void *)m, SIZE);
		}
		return 0;
	}
	if (argc < 3 || strcmp(argv[1], "write")) {
		fprintf(stderr, "usage: ramlog write <file> [seq [hexmask]] | ramlog info\n");
		return 2;
	}
	static uint32_t buf[SIZE / 4];
	uint8_t *b = (uint8_t *)buf;
	FILE *f = fopen(argv[2], "rb");
	if (!f) { perror(argv[2]); return 1; }
	size_t n = fread(b + HDR, 1, SIZE - HDR, f);
	fclose(f);
	uint32_t seq = argc > 3 ? (uint32_t)strtoul(argv[3], NULL, 0) : 0;
	unsigned long mask = argc > 4 ? strtoul(argv[4], NULL, 16) : ~0UL;
	memcpy(b, "EIGHTRAM", 8);
	buf[2] = seq;
	buf[3] = (uint32_t)n;
	buf[4] = crc32(b + HDR, n);
	size_t words = (HDR + n + 3) / 4;
	int fd = open("/dev/mem", O_RDWR | O_SYNC);
	if (fd < 0) { perror("/dev/mem"); return 1; }
	int good = 0;
	for (unsigned r = 0; r < NREG; r++) {
		if (!(mask >> r & 1) || !is_reserved(regions[r]))
			continue;
		volatile uint32_t *m = mmap(NULL, SIZE, PROT_READ | PROT_WRITE, MAP_SHARED, fd, (off_t)regions[r]);
		if (m == MAP_FAILED)
			continue;
		// data first, header last: a reset in the middle leaves the old header on the old data's CRC
		for (size_t i = HDR / 4; i < words; i++) m[i] = buf[i];
		for (size_t i = 0; i < HDR / 4; i++) m[i] = buf[i];
		int same = 1;
		for (size_t i = 0; i < words; i++) if (m[i] != buf[i]) { same = 0; break; }
		good += same;
		munmap((void *)m, SIZE);
	}
	printf("ramlog: seq %u, %zu bytes stored in %d of %u regions\n", seq, n, good, (unsigned)NREG);
	return good ? 0 : 1;
}
