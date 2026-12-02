/* net.c - minimal IPv4 stack for the proof-of-work board.
 *
 * Handles: ARP requests for our address, ICMP echo (ping), UDP to port 5005
 * (the job protocol, unicast or broadcast for discovery) and a DHCP client.
 * Replies go straight back to the sender's MAC address, so the board never
 * needs to send ARP requests or know a gateway.
 */
#include <string.h>
#include "hal.h"
#include "net.h"
#include "protocol.h"

#define ETH_HDR 14
#define IP_HDR  20
#define UDP_HDR 8
#define MTU_FRAME 1514

#define DHCP_CLIENT_PORT 68
#define DHCP_SERVER_PORT 67
#define DHCP_MAGIC 0x63825363

static uint8_t my_mac[6];
static uint8_t my_ip[4];
static uint8_t my_mask[4];
static uint8_t cfg_ip[4];
static int     use_dhcp;
static int     link_is_up;
static uint8_t txbuf[MTU_FRAME];
static uint16_t ip_id;

/* DHCP client state */
enum { DHCP_OFF, DHCP_DISCOVER, DHCP_REQUEST, DHCP_BOUND };
static int      dhcp_state;
static uint32_t dhcp_xid;
static uint32_t dhcp_next_ms;       /* next retransmit or renewal */
static int      dhcp_tries;
static uint8_t  dhcp_offer_ip[4];
static uint8_t  dhcp_server[4];

static const uint8_t bcast_mac[6] = {0xff, 0xff, 0xff, 0xff, 0xff, 0xff};
static const uint8_t zero_ip[4] = {0, 0, 0, 0};
static const uint8_t bcast_ip[4] = {255, 255, 255, 255};

static uint16_t rd16(const uint8_t *p) { return (uint16_t)(p[0] << 8 | p[1]); }
static uint32_t rd32(const uint8_t *p) { return (uint32_t)p[0] << 24 | (uint32_t)p[1] << 16 | (uint32_t)p[2] << 8 | p[3]; }
static void wr16(uint8_t *p, uint16_t v) { p[0] = v >> 8; p[1] = v; }
static void wr32(uint8_t *p, uint32_t v) { p[0] = v >> 24; p[1] = v >> 16; p[2] = v >> 8; p[3] = v; }

/* Internet checksum over a buffer, continuing from `sum`. */
static uint32_t csum_add(uint32_t sum, const uint8_t *p, int n)
{
    for (int i = 0; i + 1 < n; i += 2) sum += rd16(p + i);
    if (n & 1) sum += (uint32_t)p[n - 1] << 8;
    return sum;
}

static uint16_t csum_fold(uint32_t sum)
{
    while (sum >> 16) sum = (sum & 0xffff) + (sum >> 16);
    return (uint16_t)~sum;
}

int net_has_ip(void) { return memcmp(my_ip, zero_ip, 4) != 0; }
void net_my_ip(uint8_t out[4]) { memcpy(out, my_ip, 4); }

/* ---------------------------------------------------------------- sending */

/* Fills Ethernet + IPv4 + UDP headers in txbuf around `len` payload bytes
 * already at txbuf + 42, then transmits. */
static void udp_tx(const uint8_t dst_mac[6], const uint8_t src_ip[4], const uint8_t dst_ip[4],
                   uint16_t sport, uint16_t dport, int len)
{
    uint8_t *e = txbuf, *ip = txbuf + ETH_HDR, *u = ip + IP_HDR;
    memcpy(e, dst_mac, 6);
    memcpy(e + 6, my_mac, 6);
    wr16(e + 12, 0x0800);

    ip[0] = 0x45; ip[1] = 0;
    wr16(ip + 2, IP_HDR + UDP_HDR + len);
    wr16(ip + 4, ip_id++);
    wr16(ip + 6, 0x4000);               /* don't fragment */
    ip[8] = 64; ip[9] = 17;
    wr16(ip + 10, 0);
    memcpy(ip + 12, src_ip, 4);
    memcpy(ip + 16, dst_ip, 4);
    wr16(ip + 10, csum_fold(csum_add(0, ip, IP_HDR)));

    wr16(u, sport);
    wr16(u + 2, dport);
    wr16(u + 4, UDP_HDR + len);
    wr16(u + 6, 0);
    uint32_t s = csum_add(0, ip + 12, 8);           /* pseudo header: addresses */
    s += 17 + UDP_HDR + len;
    s = csum_add(s, u, UDP_HDR + len);
    uint16_t c = csum_fold(s);
    wr16(u + 6, c ? c : 0xffff);

    net_tx_frame(txbuf, ETH_HDR + IP_HDR + UDP_HDR + len);
}

void net_udp_send(const peer_t *to, const uint8_t *data, int len)
{
    if (!link_is_up || len > MTU_FRAME - 42) return;
    memcpy(txbuf + 42, data, len);
    udp_tx(to->mac, my_ip, to->ip, PROTO_UDP_PORT, to->port, len);
}

static void arp_send(uint16_t op, const uint8_t *tha, const uint8_t *tpa, const uint8_t *eth_dst)
{
    uint8_t *e = txbuf, *a = txbuf + ETH_HDR;
    memcpy(e, eth_dst, 6);
    memcpy(e + 6, my_mac, 6);
    wr16(e + 12, 0x0806);
    wr16(a, 1); wr16(a + 2, 0x0800); a[4] = 6; a[5] = 4;
    wr16(a + 6, op);
    memcpy(a + 8, my_mac, 6);
    memcpy(a + 14, my_ip, 4);
    memcpy(a + 18, tha, 6);
    memcpy(a + 24, tpa, 4);
    memset(a + 28, 0, 18);              /* pad to the 60-byte minimum frame */
    net_tx_frame(txbuf, 60);
}

static void gratuitous_arp(void)
{
    static const uint8_t zmac[6] = {0};
    arp_send(1, zmac, my_ip, bcast_mac);
}

/* ---------------------------------------------------------------- DHCP */

static void dhcp_send(uint8_t msg_type)
{
    uint8_t *d = txbuf + 42;
    memset(d, 0, 240);
    d[0] = 1; d[1] = 1; d[2] = 6;               /* BOOTREQUEST, Ethernet */
    wr32(d + 4, dhcp_xid);
    wr16(d + 10, 0x8000);                       /* ask for broadcast replies */
    memcpy(d + 28, my_mac, 6);
    wr32(d + 236, DHCP_MAGIC);
    uint8_t *o = d + 240;
    *o++ = 53; *o++ = 1; *o++ = msg_type;
    *o++ = 61; *o++ = 7; *o++ = 1; memcpy(o, my_mac, 6); o += 6;     /* client id */
    *o++ = 12; *o++ = 9; memcpy(o, "basys3pow", 9); o += 9;          /* host name */
    if (msg_type == 3) {
        *o++ = 50; *o++ = 4; memcpy(o, dhcp_offer_ip, 4); o += 4;    /* requested IP */
        *o++ = 54; *o++ = 4; memcpy(o, dhcp_server, 4); o += 4;      /* server id */
    }
    *o++ = 55; *o++ = 2; *o++ = 1; *o++ = 3;    /* want: subnet mask, router */
    *o++ = 255;
    int len = (int)(o - d);
    if (len < 300) { memset(o, 0, 300 - len); len = 300; }
    udp_tx(bcast_mac, zero_ip, bcast_ip, DHCP_CLIENT_PORT, DHCP_SERVER_PORT, len);
}

static void dhcp_start(void)
{
    dhcp_xid = TIMER_CYCLES_LO ^ rd32(my_mac + 2);
    dhcp_state = DHCP_DISCOVER;
    dhcp_tries = 0;
    dhcp_next_ms = millis();                    /* send on the next poll */
}

static void dhcp_rx(const uint8_t *d, int len)
{
    if (len < 240 || d[0] != 2 || rd32(d + 4) != dhcp_xid || rd32(d + 236) != DHCP_MAGIC) return;
    if (memcmp(d + 28, my_mac, 6) != 0) return;
    uint8_t type = 0, mask[4] = {255, 255, 255, 0}, server[4] = {0};
    uint32_t lease = 3600;
    for (int i = 240; i < len && d[i] != 255;) {
        if (d[i] == 0) { i++; continue; }
        if (i + 1 >= len) break;
        uint8_t opt = d[i], ol = d[i + 1];
        const uint8_t *v = d + i + 2;
        if (i + 2 + ol > len) break;
        if (opt == 53 && ol >= 1) type = v[0];
        if (opt == 1 && ol >= 4) memcpy(mask, v, 4);
        if (opt == 54 && ol >= 4) memcpy(server, v, 4);
        if (opt == 51 && ol >= 4) lease = rd32(v);
        i += 2 + ol;
    }
    if (dhcp_state == DHCP_DISCOVER && type == 2) {             /* OFFER */
        memcpy(dhcp_offer_ip, d + 16, 4);
        memcpy(dhcp_server, server, 4);
        dhcp_state = DHCP_REQUEST;
        dhcp_tries = 0;
        dhcp_send(3);
        dhcp_next_ms = millis() + 2000;
    } else if (dhcp_state == DHCP_REQUEST && type == 5) {       /* ACK */
        memcpy(my_ip, d + 16, 4);
        memcpy(my_mask, mask, 4);
        dhcp_state = DHCP_BOUND;
        /* renew at half the lease, capped so the timer cannot overflow */
        if (lease > 86400) lease = 86400;
        dhcp_next_ms = millis() + lease * 500;
        log_printf("dhcp: address %I, lease %u s", my_ip, lease);
        gratuitous_arp();
    } else if (dhcp_state == DHCP_REQUEST && type == 6) {       /* NAK */
        log_printf("dhcp: NAK, starting over");
        dhcp_start();
    }
}

void net_poll(void)
{
    if (!link_is_up || dhcp_state == DHCP_OFF) return;
    if ((int32_t)(millis() - dhcp_next_ms) < 0) return;
    switch (dhcp_state) {
    case DHCP_DISCOVER:
        if (dhcp_tries++ == 0) log_printf("dhcp: discovering");
        dhcp_send(1);
        dhcp_next_ms = millis() + (dhcp_tries < 4 ? 1000u << dhcp_tries : 16000u);
        break;
    case DHCP_REQUEST:
        if (++dhcp_tries > 4) { dhcp_start(); break; }
        dhcp_send(3);
        dhcp_next_ms = millis() + 2000;
        break;
    case DHCP_BOUND:                            /* renew: keep the address meanwhile */
        dhcp_state = DHCP_REQUEST;
        memcpy(dhcp_offer_ip, my_ip, 4);
        dhcp_tries = 0;
        dhcp_send(3);
        dhcp_next_ms = millis() + 2000;
        break;
    }
}

/* ---------------------------------------------------------------- receiving */

static int for_us(const uint8_t *dst)
{
    if (memcmp(dst, my_ip, 4) == 0 && net_has_ip()) return 1;
    if (memcmp(dst, bcast_ip, 4) == 0) return 1;
    if (net_has_ip()) {                         /* subnet broadcast */
        for (int i = 0; i < 4; i++)
            if ((dst[i] | my_mask[i]) != 0xff || (dst[i] & my_mask[i]) != (my_ip[i] & my_mask[i]))
                return 0;
        return 1;
    }
    return 0;
}

static void arp_rx(const uint8_t *e, const uint8_t *a, int len)
{
    (void)e;
    if (len < 28 || rd16(a) != 1 || rd16(a + 2) != 0x0800 || a[4] != 6 || a[5] != 4) return;
    if (rd16(a + 6) != 1 || !net_has_ip() || memcmp(a + 24, my_ip, 4) != 0) return;
    arp_send(2, a + 8, a + 14, a + 8);
}

static void icmp_rx(const uint8_t *e, const uint8_t *ip, int ihl, int tot)
{
    const uint8_t *ic = ip + ihl;
    int n = tot - ihl;
    if (n < 8 || ic[0] != 8 || n > MTU_FRAME - ETH_HDR - IP_HDR) return;   /* echo request only */
    if (memcmp(ip + 16, my_ip, 4) != 0) return;                 /* no broadcast pings */
    if (csum_fold(csum_add(0, ic, n)) != 0) return;
    uint8_t *te = txbuf, *tip = txbuf + ETH_HDR, *tic = tip + IP_HDR;
    memcpy(te, e + 6, 6);
    memcpy(te + 6, my_mac, 6);
    wr16(te + 12, 0x0800);
    tip[0] = 0x45; tip[1] = 0;
    wr16(tip + 2, IP_HDR + n);
    wr16(tip + 4, ip_id++);
    wr16(tip + 6, 0);
    tip[8] = 64; tip[9] = 1;
    wr16(tip + 10, 0);
    memcpy(tip + 12, my_ip, 4);
    memcpy(tip + 16, ip + 12, 4);
    wr16(tip + 10, csum_fold(csum_add(0, tip, IP_HDR)));
    memcpy(tic, ic, n);
    tic[0] = 0;                                 /* echo reply */
    wr16(tic + 2, 0);
    wr16(tic + 2, csum_fold(csum_add(0, tic, n)));
    net_tx_frame(txbuf, ETH_HDR + IP_HDR + n);
}

static void udp_rx(const uint8_t *e, const uint8_t *ip, int ihl, int tot)
{
    const uint8_t *u = ip + ihl;
    int n = tot - ihl;
    if (n < UDP_HDR) return;
    int ulen = rd16(u + 4);
    if (ulen < UDP_HDR || ulen > n) return;
    if (rd16(u + 6) != 0) {                     /* checksum present: verify */
        uint32_t s = csum_add(0, ip + 12, 8);
        s += 17 + ulen;
        if (csum_fold(csum_add(s, u, ulen)) != 0) return;
    }
    uint16_t dport = rd16(u + 2);
    if (dport == DHCP_CLIENT_PORT && use_dhcp) {
        dhcp_rx(u + UDP_HDR, ulen - UDP_HDR);
    } else if (dport == PROTO_UDP_PORT && net_has_ip()) {
        peer_t from;
        from.kind = PEER_UDP;
        memcpy(from.mac, e + 6, 6);
        memcpy(from.ip, ip + 12, 4);
        from.port = rd16(u);
        proto_datagram(u + UDP_HDR, ulen - UDP_HDR, &from);
    }
}

void net_rx_frame(const uint8_t *e, int len)
{
    if (len < ETH_HDR) return;
    uint16_t type = rd16(e + 12);
    const uint8_t *p = e + ETH_HDR;
    int n = len - ETH_HDR;
    if (type == 0x0806) {
        arp_rx(e, p, n);
    } else if (type == 0x0800) {
        if (n < IP_HDR || (p[0] >> 4) != 4) return;
        int ihl = (p[0] & 15) * 4;
        int tot = rd16(p + 2);
        if (ihl < IP_HDR || tot < ihl || tot > n) return;
        if (rd16(p + 6) & 0x3fff) return;       /* fragments are not supported */
        if (csum_fold(csum_add(0, p, ihl)) != 0) return;
        if (!for_us(p + 16) && !(use_dhcp && dhcp_state != DHCP_BOUND && p[9] == 17)) return;
        if (p[9] == 1) icmp_rx(e, p, ihl, tot);
        else if (p[9] == 17) udp_rx(e, p, ihl, tot);
    }
}

/* ---------------------------------------------------------------- link */

void net_init(const uint8_t mac[6], const uint8_t static_ip[4], const uint8_t netmask[4])
{
    memcpy(my_mac, mac, 6);
    memcpy(cfg_ip, static_ip, 4);
    memcpy(my_mask, netmask, 4);
    use_dhcp = memcmp(static_ip, zero_ip, 4) == 0;
    memset(my_ip, 0, 4);
    dhcp_state = DHCP_OFF;
    link_is_up = 0;
}

void net_link_up(void)
{
    link_is_up = 1;
    if (use_dhcp) {
        if (dhcp_state == DHCP_BOUND) {         /* reconnected: confirm the address */
            dhcp_next_ms = millis();
        } else {
            memset(my_ip, 0, 4);
            dhcp_start();
        }
    } else {
        memcpy(my_ip, cfg_ip, 4);
        log_printf("net: static address %I", my_ip);
        gratuitous_arp();
    }
}

void net_link_down(void)
{
    link_is_up = 0;
}
