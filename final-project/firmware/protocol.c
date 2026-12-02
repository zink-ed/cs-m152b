/* protocol.c - job protocol in firmware. Same rules as rtl/frame_ctrl.v:
 *
 *   frame = SYNC TYPE LEN PAYLOAD[LEN] CHK   (CHK = XOR of TYPE, LEN, PAYLOAD)
 *   host -> board SYNC 0xA5, board -> host SYNC 0x5A, fields big endian
 *
 * Over UDP each datagram carries exactly one frame. The RESULT of a job goes to
 * whoever submitted it (UART or a UDP address); everything else is a reply to
 * the sender.
 */
#include <stdarg.h>
#include <string.h>
#include "hal.h"
#include "protocol.h"
#include "net.h"
#include "wifi.h"

#define SYNC_HOST  0xA5
#define SYNC_BOARD 0x5A
#define T_SUBMIT 0x01
#define T_CANCEL 0x02
#define T_INFO   0x03
#define T_GET    0x04
#define T_CORES  0x05
#define T_ACK    0x81
#define T_RESULT 0x82
#define T_INFO_R 0x83
#define T_STATUS 0x84
#define T_LOG    0x85
#define T_ERROR  0x8F
#define ACK_OK 0
#define ACK_DUP 1
#define ACK_BUSY 2
#define ERR_CHK 1
#define ERR_TYPE 2
#define ERR_LEN 3
#define PROTO_VERSION 1
#define FLAG_FIRMWARE 0x02
#define FLAG_WIFI     0x04

/* ---------------------------------------------------------------- job state */

static uint32_t cur_job;
static int      have_result;
static peer_t   owner;                  /* where the RESULT goes */
static struct {
    uint32_t job;
    uint8_t  status;
    uint32_t nonce;
    uint32_t hashes_hi, hashes_lo, cycles_hi, cycles_lo;
} res;

static inline int eng_busy(void) { return (ENG_STATUS >> 3) & 1; }

static void put32(uint8_t *p, uint32_t v)
{
    p[0] = v >> 24; p[1] = v >> 16; p[2] = v >> 8; p[3] = v;
}

static uint32_t get32(const uint8_t *p)
{
    return ((uint32_t)p[0] << 24) | ((uint32_t)p[1] << 16) | ((uint32_t)p[2] << 8) | p[3];
}

/* ---------------------------------------------------------------- output */

#ifdef HOST_TEST
void host_uart_putc(uint8_t c);
static void uart_putc(uint8_t c) { host_uart_putc(c); }
#else
static void uart_putc(uint8_t c)
{
    while (!(UART_STATUS & UART_TX_READY))
        ;
    UART_DATA = c;
}
#endif

static void send_frame(const peer_t *to, uint8_t type, const uint8_t *payload, uint8_t len)
{
    uint8_t f[4 + 255];
    uint8_t chk = type ^ len;
    f[0] = SYNC_BOARD;
    f[1] = type;
    f[2] = len;
    for (int i = 0; i < len; i++) {
        f[3 + i] = payload[i];
        chk ^= payload[i];
    }
    f[3 + len] = chk;
    if (to->kind == PEER_UART) {
        for (int i = 0; i < len + 4; i++) uart_putc(f[i]);
    } else if (to->kind == PEER_UDP) {
        net_udp_send(to, f, len + 4);
    }
}

static void send_ack(const peer_t *to, uint32_t job, uint8_t code)
{
    uint8_t p[5];
    put32(p, job);
    p[4] = code;
    send_frame(to, T_ACK, p, 5);
}

static void send_result(const peer_t *to)
{
    uint8_t p[25];
    put32(p, res.job);
    p[4] = res.status;
    put32(p + 5, res.nonce);
    put32(p + 9, res.hashes_hi);
    put32(p + 13, res.hashes_lo);
    put32(p + 17, res.cycles_hi);
    put32(p + 21, res.cycles_lo);
    send_frame(to, T_RESULT, p, 25);
}

static void send_status(const peer_t *to)
{
    uint8_t p[5];
    put32(p, cur_job);
    p[4] = eng_busy();
    send_frame(to, T_STATUS, p, 5);
}

static void send_info(const peer_t *to)
{
    uint8_t p[10];
    p[0] = PROTO_VERSION;
    p[1] = ENG_NUM_CORES;
    p[2] = ENG_ACTIVE_EFF;
    p[3] = ENG_CLK_HZ / 1000000;
    p[4] = FLAG_FIRMWARE | (wifi_linked() ? FLAG_WIFI : 0);
    p[5] = 64;
    net_my_ip(p + 6);                   /* 0.0.0.0 until the board has an address */
    send_frame(to, T_INFO_R, p, 10);
}

static void send_error(const peer_t *to, uint8_t code)
{
    send_frame(to, T_ERROR, &code, 1);
}

/* ---------------------------------------------------------------- commands */

static void handle(uint8_t type, const uint8_t *p, uint8_t len, const peer_t *from)
{
    switch (type) {
    case T_SUBMIT: {
        if (len != 64) { send_error(from, ERR_LEN); return; }
        uint32_t job = get32(p);
        if (job == cur_job && (eng_busy() || have_result)) {
            send_ack(from, job, ACK_DUP);       /* retransmission */
            owner = *from;                      /* the result goes to the latest sender */
            if (!eng_busy()) send_result(from);
            return;
        }
        if (eng_busy()) { send_ack(from, job, ACK_BUSY); return; }
        ENG_DIFFICULTY  = p[4];
        ENG_NONCE_START = get32(p + 5);
        ENG_NONCE_END   = get32(p + 9);
        for (int i = 0; i < 13; i++) {
            uint8_t w[4] = {0, 0, 0, 0};
            for (int k = 0; k < 4 && 13 + 4 * i + k < 64; k++) w[k] = p[13 + 4 * i + k];
            ENG_CHALLENGE(i) = get32(w);
        }
        cur_job = job;
        have_result = 0;
        owner = *from;
        ENG_CTRL = 1;                           /* start; also clears ENG_DONE */
        send_ack(from, job, ACK_OK);
        break;
    }
    case T_CANCEL:
        if (len != 0) { send_error(from, ERR_LEN); return; }
        if (eng_busy()) { owner = *from; ENG_CTRL = 2; }   /* RESULT(aborted) follows */
        else send_status(from);
        break;
    case T_INFO:
        if (len != 0) { send_error(from, ERR_LEN); return; }
        send_info(from);
        break;
    case T_GET:
        if (len != 0) { send_error(from, ERR_LEN); return; }
        if (!eng_busy() && have_result) send_result(from);
        else send_status(from);
        break;
    case T_CORES:
        if (len != 1) { send_error(from, ERR_LEN); return; }
        ENG_ACTIVE = p[0];
        send_info(from);
        break;
    default:
        send_error(from, ERR_TYPE);
    }
}

/* Validates one complete frame and dispatches it. */
static void frame_in(const uint8_t *f, int n, const peer_t *from)
{
    if (n < 4 || f[0] != SYNC_HOST || f[2] != n - 4) {
        send_error(from, ERR_LEN);
        board_pulse(BOARD_FRAME_BAD);
        return;
    }
    uint8_t chk = 0;
    for (int i = 1; i < n - 1; i++) chk ^= f[i];
    if (chk != f[n - 1]) {
        send_error(from, ERR_CHK);
        board_pulse(BOARD_FRAME_BAD);
        return;
    }
    board_pulse(BOARD_FRAME_OK);
    handle(f[1], f + 3, f[2], from);
}

void proto_datagram(const uint8_t *buf, int len, const peer_t *from)
{
    frame_in(buf, len, from);
}

/* ---------------------------------------------------------------- UART stream */

static uint8_t  ubuf[4 + 255];
static int      ulen;                   /* bytes collected, 0 = waiting for sync */
static uint32_t ulast_ms;
static const peer_t uart_peer = { PEER_UART, {0}, {0}, 0 };

void proto_uart_byte(uint8_t b)
{
    ulast_ms = millis();
    if (ulen == 0 && b != SYNC_HOST) return;
    ubuf[ulen++] = b;
    if (ulen >= 3 && ulen == ubuf[2] + 4) {
        frame_in(ubuf, ulen, &uart_peer);
        ulen = 0;
    }
}

void proto_uart_tick(void)
{
    if (ulen && millis() - ulast_ms > 10) ulen = 0;
}

/* ---------------------------------------------------------------- engine */

void proto_poll(void)
{
    if (!ENG_DONE) return;
    ENG_DONE = 1;                           /* clear */
    uint32_t st = ENG_STATUS & 7;
    res.job       = cur_job;
    res.status    = st == ENG_ST_FOUND ? 1 : st == ENG_ST_EXHAUSTED ? 2 : 3;
    res.nonce     = ENG_RESULT;
    res.hashes_lo = ENG_HASHES_LO;
    res.hashes_hi = ENG_HASHES_HI;
    res.cycles_lo = ENG_CYCLES_LO;
    res.cycles_hi = ENG_CYCLES_HI;
    have_result = 1;
    send_result(&owner);
}

void proto_init(void)
{
    cur_job = 0;
    have_result = 0;
    owner.kind = PEER_NONE;
    ulen = 0;
}

/* ---------------------------------------------------------------- logging */

static int fmt_num(char *o, uint32_t v, int base, int width, char pad, int neg)
{
    char t[12];
    int n = 0, k = 0;
    do { t[n++] = "0123456789abcdef"[v % base]; v /= base; } while (v);
    if (neg) t[n++] = '-';
    while (n < width) t[n++] = pad;
    while (n) o[k++] = t[--n];
    return k;
}

void log_printf(const char *fmt, ...)
{
    char o[200];
    int n = 0;
    va_list ap;
    va_start(ap, fmt);
    for (; *fmt && n < (int)sizeof(o) - 12; fmt++) {
        if (*fmt != '%') { o[n++] = *fmt; continue; }
        char pad = ' ';
        int width = 0;
        fmt++;
        if (*fmt == '0') { pad = '0'; fmt++; }
        while (*fmt >= '0' && *fmt <= '9') width = width * 10 + (*fmt++ - '0');
        switch (*fmt) {
        case 'd': { int v = va_arg(ap, int); n += fmt_num(o + n, v < 0 ? -v : v, 10, width, pad, v < 0); break; }
        case 'u': n += fmt_num(o + n, va_arg(ap, uint32_t), 10, width, pad, 0); break;
        case 'x': n += fmt_num(o + n, va_arg(ap, uint32_t), 16, width, pad, 0); break;
        case 'c': o[n++] = (char)va_arg(ap, int); break;
        case 's': {
            const char *s = va_arg(ap, const char *);
            while (*s && n < (int)sizeof(o) - 1) o[n++] = *s++;
            break;
        }
        case 'I': {                             /* IPv4 address from a byte pointer */
            const uint8_t *ip = va_arg(ap, const uint8_t *);
            for (int i = 0; i < 4; i++) {
                n += fmt_num(o + n, ip[i], 10, 0, ' ', 0);
                if (i < 3) o[n++] = '.';
            }
            break;
        }
        default: o[n++] = *fmt;
        }
    }
    va_end(ap);
    send_frame(&uart_peer, T_LOG, (const uint8_t *)o, (uint8_t)n);
}
