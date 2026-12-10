/*
 * uart-xon BASE SECONDS [XON_BYTE]      release one UART, wait at most SECONDS
 * uart-xon --watch BASE [BASE...]       stay running, release any of them when it gets held
 * uart-xon --status BASE [BASE...]      print the hold state and flow control registers
 * uart-xon --feature-sel BASE 0|1       select the old (0) or new (1) register map
 *
 * A MediaTek UART can end up with its transmitter held by a latched "XOFF received" state:
 * bytes written to it stay in the FIFO for ever (LSR reads 0, debug register 0x80 has bit 3
 * set, and MCR bit 7 reads 1 while EFR bit 4 is set). Seen on the pod hub's sensor UART
 * (11004000) under Linux 6.12: the port was opened while the MCU was sending, and nothing
 * in the driver ever clears the state again. Clearing FIFOs, break, loopback or toggling
 * the flow control bits does not release it. Receiving the XON character with receive-side
 * software flow control enabled does.
 *
 * So: enable that compare with XON1 = XON_BYTE (default 0x7e, the frame delimiter both pod
 * MCUs send all the time), wait until the hold is gone, and turn the compare off again.
 * The compare stays armed until the byte arrives (an MCU may send one banner and then wait).
 *
 * Only the "new map" registers are used (FEATURE_SEL 0x9c, EFR 0x98, XON1 0xa0, XOFF1 0xa8).
 * LCR is never written: a port in use must never see LCR = 0xBF from outside the driver,
 * its interrupt handler would read the wrong registers and never drain the receiver.
 * The new map is selected only around each burst of accesses (a few microseconds per
 * millisecond) and the driver's map is put back, because while the new map is selected the
 * driver's own divisor and EFR accesses, which go through LCR, land on other registers.
 * UART_XON_KEEP_MAP=1 in the environment keeps it selected for the whole wait instead (how
 * the first release on the hub was done).
 *
 * Needs iomem=relaxed (the region belongs to the serial driver). Exit status of the first
 * form: 0 = released (or was not held), 1 = still held, 2 = usage or /dev/mem error.
 */
#include <fcntl.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <time.h>
#include <unistd.h>

#define REG(r, o) ((r)[(o) / 4])
#define R_IER 0x04
#define R_LCR 0x0c
#define R_MCR 0x10
#define R_DEBUG8 0x80	/* bit 3: transmitter held by a received XOFF */
#define R_EFR 0x98
#define R_FEATURE_SEL 0x9c
#define R_XON1 0xa0
#define R_XON2 0xa4
#define R_XOFF1 0xa8
#define R_XOFF2 0xac
#define EFR_ARMED 0x12	/* enhanced functions + receiver compares XON1/XOFF1 */

struct port {
	unsigned long base;
	volatile uint32_t *r;
	int working;		/* a release is in progress */
	int told;		/* "still waiting" was logged */
	uint32_t fs;		/* the register map the driver works with */
	double t0;
	unsigned arms;
};

static double now(void)
{
	struct timespec t;

	clock_gettime(CLOCK_MONOTONIC, &t);
	return t.tv_sec + t.tv_nsec / 1e9;
}

/* a closed port has its clocks gated: every register reads 0 */
static int active(volatile uint32_t *r)
{
	return REG(r, R_LCR) != 0 || REG(r, R_IER) != 0;
}

static int held(volatile uint32_t *r)
{
	return active(r) && (REG(r, R_DEBUG8) & 0x08);
}

/*
 * One step of the release. Returns 1 while the port needs another step soon, 0 when there
 * is nothing to do (not held, or just released: then p->working went from 1 to 0).
 */
static int step(struct port *p, unsigned xon, int keep)
{
	volatile uint32_t *r = p->r;

	if (!active(r))
		return p->working;
	if (!p->working) {
		if (!held(r))
			return 0;
		usleep(20000);			/* not just a glitch while the port is set up */
		if (!held(r))
			return 0;
		p->working = 1;
		p->told = 0;
		p->arms = 0;
		p->t0 = now();
		p->fs = REG(r, R_FEATURE_SEL) & 1;
	}
	REG(r, R_FEATURE_SEL) = 1;
	if ((REG(r, R_EFR) & 0xff) != EFR_ARMED) {	/* the driver clears it in set_termios */
		REG(r, R_XON1) = xon;
		REG(r, R_XOFF1) = 0xff;
		REG(r, R_EFR) = EFR_ARMED;
		p->arms++;
	}
	if (!(REG(r, R_MCR) & 0x80) && (REG(r, R_EFR) & 0xff) == EFR_ARMED) {
		/* compare off first, then make sure no XOFF1 byte slipped in before that */
		REG(r, R_EFR) = 0;
		if (!(REG(r, R_DEBUG8) & 0x08)) {
			REG(r, R_XON1) = 0;
			REG(r, R_XOFF1) = 0;
			REG(r, R_FEATURE_SEL) = p->fs;
			p->working = 0;
			return 0;
		}
	}
	if (!keep)
		REG(r, R_FEATURE_SEL) = p->fs;
	return 1;
}

/* give up: compare off, the driver's register map back */
static void disarm(struct port *p)
{
	volatile uint32_t *r = p->r;

	if (!p->working || !active(r))
		return;
	REG(r, R_FEATURE_SEL) = 1;
	REG(r, R_EFR) = 0;
	REG(r, R_XON1) = 0;
	REG(r, R_XOFF1) = 0;
	REG(r, R_FEATURE_SEL) = p->fs;
	p->working = 0;
}

/* one line of state, read without disturbing the port (no LCR write, no LSR/IIR/MSR read) */
static void status(unsigned long base, volatile uint32_t *r)
{
	uint32_t fs, efr, x[4], mcr;

	if (!active(r)) {
		printf("0x%lx: closed (clocks gated)\n", base);
		return;
	}
	fs = REG(r, R_FEATURE_SEL) & 1;
	REG(r, R_FEATURE_SEL) = 1;
	efr = REG(r, R_EFR) & 0xff;
	x[0] = REG(r, R_XON1) & 0xff;
	x[1] = REG(r, R_XON2) & 0xff;
	x[2] = REG(r, R_XOFF1) & 0xff;
	x[3] = REG(r, R_XOFF2) & 0xff;
	mcr = REG(r, R_MCR) & 0xff;
	REG(r, R_FEATURE_SEL) = fs;
	printf("0x%lx: %s debug8=0x%02x feature_sel=%u efr=0x%02x xon1/2=%02x/%02x xoff1/2=%02x/%02x mcr=0x%02x\n",
	       base, (REG(r, R_DEBUG8) & 0x08) ? "HELD" : "ok", REG(r, R_DEBUG8) & 0xff, fs, efr,
	       x[0], x[1], x[2], x[3], mcr);
}

static volatile uint32_t *map(int fd, unsigned long base)
{
	void *m = mmap(NULL, 0x1000, PROT_READ | PROT_WRITE, MAP_SHARED, fd, base);

	if (m == MAP_FAILED) {
		perror("uart-xon: mmap");
		exit(2);
	}
	return m;
}

int main(int argc, char **argv)
{
	struct port p[8];
	unsigned xon = 0x7e;
	int fd, i, n = 0, busy, keep = getenv("UART_XON_KEEP_MAP") != NULL;

	setvbuf(stdout, NULL, _IOLBF, 0);
	if (argc < 3) {
		fprintf(stderr, "usage: uart-xon BASE SECONDS [XON_BYTE] | --watch BASE... | --status BASE... | --feature-sel BASE 0|1\n");
		return 2;
	}
	fd = open("/dev/mem", O_RDWR | O_SYNC);
	if (fd < 0) {
		perror("uart-xon: /dev/mem");
		return 2;
	}
	memset(p, 0, sizeof(p));
	if (!strcmp(argv[1], "--status")) {
		for (i = 2; i < argc; i++)
			status(strtoul(argv[i], NULL, 0), map(fd, strtoul(argv[i], NULL, 0)));
		return 0;
	}
	if (!strcmp(argv[1], "--feature-sel")) {	/* the port must be open */
		if (argc < 4)
			return 2;
		p[0].r = map(fd, strtoul(argv[2], NULL, 0));
		if (!active(p[0].r)) {
			printf("uart-xon: 0x%lx is closed, nothing written\n", strtoul(argv[2], NULL, 0));
			return 1;
		}
		REG(p[0].r, R_FEATURE_SEL) = strtoul(argv[3], NULL, 0) & 1;
		return 0;
	}
	if (strcmp(argv[1], "--watch")) {
		double t0 = now(), secs = atof(argv[2]);

		p[0].base = strtoul(argv[1], NULL, 0);
		p[0].r = map(fd, p[0].base);
		if (argc > 3)
			xon = strtoul(argv[3], NULL, 0);
		if (active(p[0].r) && !held(p[0].r)) {
			printf("uart-xon: 0x%lx is not held\n", p[0].base);
			return 0;
		}
		while (now() - t0 < secs) {
			busy = step(&p[0], xon, keep);
			if (!busy && active(p[0].r) && !held(p[0].r))
				break;
			usleep(busy ? 200 : 2000);
		}
		disarm(&p[0]);
		busy = !active(p[0].r) || held(p[0].r);
		printf("uart-xon: 0x%lx %s after %.3f s (armed %u times%s)\n", p[0].base,
		       busy ? "still held (or closed)" : "released", now() - t0, p[0].arms,
		       keep ? ", new map kept selected" : "");
		return busy;
	}
	for (i = 2; i < argc && n < 8; i++, n++) {
		p[n].base = strtoul(argv[i], NULL, 0);
		p[n].r = map(fd, p[n].base);
	}
	printf("uart-xon: watching %d UART(s) for a held transmitter%s\n", n,
	       keep ? " (new map kept selected while releasing)" : "");
	for (;;) {
		int waiting = 0;

		busy = 0;
		for (i = 0; i < n; i++) {
			int was = p[i].working;

			if (step(&p[i], xon, keep)) {
				if (active(p[i].r))
					busy = 1;
				else
					waiting = 1;		/* closed in the middle: go on when it is opened again */
				if (!was) {
					printf("uart-xon: 0x%lx transmitter is held by XOFF, waiting for an XON byte\n", p[i].base);
				} else if (!p[i].told && now() - p[i].t0 > 10) {
					p[i].told = 1;
					printf("uart-xon: 0x%lx still held after 10 s (nothing received with an XON byte), still waiting\n", p[i].base);
				}
			} else if (p[i].arms) {
				printf("uart-xon: 0x%lx released after %.3f s (armed %u times)\n", p[i].base,
				       now() - p[i].t0, p[i].arms);
				p[i].arms = 0;
			}
		}
		usleep(busy ? 1000 : waiting ? 50000 : 500000);
	}
}
