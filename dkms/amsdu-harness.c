// SPDX-License-Identifier: ISC
/*
 * Runs mt76's A-MSDU collection (mt76_rx_release_burst and the functions it uses, taken as they
 * are from a mac80211.c by test-amsdu-logic.sh) on short sequences of frames, outside the kernel.
 * Prints the order in which frames were handed on and compares it with what is expected.
 */
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

typedef uint8_t u8;
typedef uint16_t u16;
typedef uint32_t u32;
typedef uint16_t __le16;

#define IEEE80211_QOS_CTL_TID_MASK 0x000f
#define RX_FLAG_DECRYPTED (1u << 1)
#define RX_FLAG_IV_STRIPPED (1u << 4)
#define RX_FLAG_8023 (1u << 30)

struct sk_buff;
struct skb_shared_info { struct sk_buff *frag_list; };
struct sk_buff {
	struct sk_buff *next;
	char cb[48];
	struct skb_shared_info sh;
	unsigned char *data;
	unsigned int len;
	unsigned char buf[32];
	char name[8];
	bool freed;
};
#define skb_shinfo(skb) (&(skb)->sh)
struct sk_buff_head { struct sk_buff *list[32]; int n; };
static void __skb_queue_tail(struct sk_buff_head *h, struct sk_buff *skb) { h->list[h->n++] = skb; }

struct mt76_wcid { int unused; };
struct mt76_rx_status {
	union { struct mt76_wcid *wcid; u16 wcid_idx; };
	u32 reorder_time;
	u32 flag;
	u8 phy_idx:2;
	u8 aggr:1;
	u8 qos_ctl;
	u16 seqno;
	u8 amsdu:1, first_amsdu:1, last_amsdu:1;
};
enum mt76_rxq_id { MT_RXQ_MAIN, MT_RXQ_MCU, __MT_RXQ_MAX };
struct mt76_dev { struct sk_buff_head rx_skb[__MT_RXQ_MAX]; };
struct mt76_phy {
	struct mt76_dev *dev;
	struct { struct sk_buff *head; struct sk_buff **tail; u16 seqno; } rx_amsdu[__MT_RXQ_MAX];
};
static const unsigned char rfc1042_header[6] = { 0xaa, 0xaa, 0x03, 0x00, 0x00, 0x00 };
static bool ether_addr_equal(const u8 *a, const u8 *b) { return !memcmp(a, b, 6); }
static unsigned int ieee80211_get_hdrlen_from_skb(const struct sk_buff *skb) { (void)skb; return 24; }
static void dev_kfree_skb(struct sk_buff *skb) { skb->freed = true; }
/* frame control as the test frames carry it: byte 0 is type and subtype (this runs little-endian) */
struct ieee80211_hdr { __le16 frame_control; };
static void *mt76_skb_get_hdr(struct sk_buff *skb) { return skb->data; }
static bool ieee80211_is_beacon(__le16 fc) { return (fc & 0xfc) == 0x80; }
static bool ieee80211_is_probe_resp(__le16 fc) { return (fc & 0xfc) == 0x50; }

#include "amsdu-extracted.inc"

static struct mt76_wcid ap, other;

/*
 * kind: F first subframe, M middle, L last, P plain data frame of a flow (header translated);
 * frames with an 802.11 header: B beacon, R probe response, D deauthentication, C control
 * (BlockAckReq), G group-addressed data (header translated, not aggregated)
 */
static struct sk_buff *frame(const char *name, char kind, struct mt76_wcid *wcid, int tid, int seqno)
{
	struct sk_buff *skb = calloc(1, sizeof(*skb));
	struct mt76_rx_status *st = (struct mt76_rx_status *)skb->cb;

	snprintf(skb->name, sizeof(skb->name), "%s", name);
	skb->data = skb->buf;
	skb->len = 64;
	if (strchr("BRDC", kind)) {
		skb->buf[0] = kind == 'B' ? 0x80 : kind == 'R' ? 0x50 : kind == 'D' ? 0xc0 : 0x84;
		return skb;
	}
	st->flag = RX_FLAG_8023;
	if (kind == 'G')
		return skb;
	st->wcid = wcid;
	st->aggr = 1;
	st->qos_ctl = tid;
	st->seqno = seqno;
	st->amsdu = kind != 'P';
	st->first_amsdu = kind == 'F';
	st->last_amsdu = kind == 'L';
	return skb;
}

static int failed;

static void run(const char *what, struct sk_buff **in, int n, const char *expect)
{
	struct mt76_dev dev = { 0 };
	struct mt76_phy phy = { .dev = &dev };
	char got[256] = "";
	int i;

	for (i = 0; i < n; i++)
		mt76_rx_release_burst(&phy, MT_RXQ_MAIN, in[i]);
	for (i = 0; i < dev.rx_skb[MT_RXQ_MAIN].n; i++) {
		struct sk_buff *skb = dev.rx_skb[MT_RXQ_MAIN].list[i], *f;

		snprintf(got + strlen(got), sizeof(got) - strlen(got), "%s%s", i ? " " : "", skb->name);
		for (f = skb_shinfo(skb)->frag_list; f; f = f->next)
			snprintf(got + strlen(got), sizeof(got) - strlen(got), "+%s", f->name);
	}
	if (phy.rx_amsdu[MT_RXQ_MAIN].head)
		snprintf(got + strlen(got), sizeof(got) - strlen(got), " (kept: %s)", phy.rx_amsdu[MT_RXQ_MAIN].head->name);
	for (i = 0; i < n; i++)
		if (in[i]->freed)
			snprintf(got + strlen(got), sizeof(got) - strlen(got), " (freed: %s)", in[i]->name);
	printf("%s %-58s %s\n", strcmp(got, expect) ? "FAIL" : "ok  ", what, got);
	if (strcmp(got, expect)) {
		printf("     expected: %s\n", expect);
		failed++;
	}
}

#define RUN(what, expect, ...) do { struct sk_buff *in[] = { __VA_ARGS__ }; run(what, in, sizeof(in) / sizeof(in[0]), expect); } while (0)

int main(void)
{
	RUN("plain frames", "p1 p2", frame("p1", 'P', &ap, 0, 1), frame("p2", 'P', &ap, 0, 2));
	RUN("A-MSDU of two", "a1+a2", frame("a1", 'F', &ap, 0, 5), frame("a2", 'L', &ap, 0, 5));
	RUN("A-MSDU of four", "a1+a2+a3+a4", frame("a1", 'F', &ap, 0, 5), frame("a2", 'M', &ap, 0, 5),
	    frame("a3", 'M', &ap, 0, 5), frame("a4", 'L', &ap, 0, 5));
	RUN("beacon between the two subframes", "bcn a1+a2",
	    frame("a1", 'F', &ap, 0, 5), frame("bcn", 'B', NULL, 0, 0), frame("a2", 'L', &ap, 0, 5));
	RUN("probe response between the two subframes", "prb a1+a2",
	    frame("a1", 'F', &ap, 0, 5), frame("prb", 'R', NULL, 0, 0), frame("a2", 'L', &ap, 0, 5));
	RUN("two beacons inside an A-MSDU of four", "b1 b2 a1+a2+a3+a4",
	    frame("a1", 'F', &ap, 0, 5), frame("b1", 'B', NULL, 0, 0), frame("a2", 'M', &ap, 0, 5),
	    frame("b2", 'B', NULL, 0, 0), frame("a3", 'M', &ap, 0, 5), frame("a4", 'L', &ap, 0, 5));
	RUN("four beacons between the two subframes", "b1 b2 b3 b4 a1+a2",
	    frame("a1", 'F', &ap, 0, 5), frame("b1", 'B', NULL, 0, 0), frame("b2", 'B', NULL, 0, 0),
	    frame("b3", 'B', NULL, 0, 0), frame("b4", 'B', NULL, 0, 0), frame("a2", 'L', &ap, 0, 5));
	RUN("the fifth beacon ends the A-MSDU", "b1 b2 b3 b4 a1 b5 a2",
	    frame("a1", 'F', &ap, 0, 5), frame("b1", 'B', NULL, 0, 0), frame("b2", 'B', NULL, 0, 0),
	    frame("b3", 'B', NULL, 0, 0), frame("b4", 'B', NULL, 0, 0), frame("b5", 'B', NULL, 0, 0),
	    frame("a2", 'L', &ap, 0, 5));
	RUN("the count starts again with the next A-MSDU", "b1 b2 b3 a1+a2 b4 b5 b6 c1+c2",
	    frame("a1", 'F', &ap, 0, 5), frame("b1", 'B', NULL, 0, 0), frame("b2", 'B', NULL, 0, 0),
	    frame("b3", 'B', NULL, 0, 0), frame("a2", 'L', &ap, 0, 5),
	    frame("c1", 'F', &ap, 0, 6), frame("b4", 'B', NULL, 0, 0), frame("b5", 'B', NULL, 0, 0),
	    frame("b6", 'B', NULL, 0, 0), frame("c2", 'L', &ap, 0, 6));
	RUN("deauthentication between the subframes ends it", "a1 dea a2",
	    frame("a1", 'F', &ap, 0, 5), frame("dea", 'D', NULL, 0, 0), frame("a2", 'L', &ap, 0, 5));
	RUN("BlockAckReq between the subframes ends it", "a1 bar a2",
	    frame("a1", 'F', &ap, 0, 5), frame("bar", 'C', NULL, 0, 0), frame("a2", 'L', &ap, 0, 5));
	RUN("group-addressed data between the subframes ends it", "a1 grp a2",
	    frame("a1", 'F', &ap, 0, 5), frame("grp", 'G', NULL, 0, 0), frame("a2", 'L', &ap, 0, 5));
	RUN("frame of another TID between the subframes ends it", "a1 y a2",
	    frame("a1", 'F', &ap, 0, 5), frame("y", 'P', &ap, 7, 9), frame("a2", 'L', &ap, 0, 5));
	RUN("frame of another station between the subframes ends it", "a1 z a2",
	    frame("a1", 'F', &ap, 0, 5), frame("z", 'P', &other, 0, 5), frame("a2", 'L', &ap, 0, 5));
	RUN("last subframe missing, the flow goes on", "a1 p6",
	    frame("a1", 'F', &ap, 0, 5), frame("p6", 'P', &ap, 0, 6));
	RUN("last subframe missing, next A-MSDU starts", "a1 c1+c2",
	    frame("a1", 'F', &ap, 0, 5), frame("c1", 'F', &ap, 0, 6), frame("c2", 'L', &ap, 0, 6));
	RUN("last subframe missing, beacon, next A-MSDU", "bcn a1 c1+c2",
	    frame("a1", 'F', &ap, 0, 5), frame("bcn", 'B', NULL, 0, 0), frame("c1", 'F', &ap, 0, 6), frame("c2", 'L', &ap, 0, 6));
	RUN("first subframe missing", "a2", frame("a2", 'L', &ap, 0, 5));
	RUN("beacon while nothing is being collected", "p1 bcn a1+a2",
	    frame("p1", 'P', &ap, 0, 4), frame("bcn", 'B', NULL, 0, 0), frame("a1", 'F', &ap, 0, 5), frame("a2", 'L', &ap, 0, 5));
	RUN("A-MSDU still open at the end", "bcn (kept: a1)", frame("a1", 'F', &ap, 0, 5), frame("bcn", 'B', NULL, 0, 0));
	printf("%s\n", failed ? "FAILED" : "all sequences as expected");
	return failed != 0;
}
