/* wifi.c - glue between the Microchip MRF24WG Universal Driver and this SoC.
 *
 * Two parts:
 *   1. The driver's hardware stubs (SPI, GPIO, timer, external interrupt) for
 *      the PicoRV32 SoC registers in hal.h.
 *   2. A small connection manager: configure the module after reset, join the
 *      access point from config.h, reconnect after losses, and move Ethernet
 *      frames between the driver and net.c.
 *
 * Interrupts: the SoC has no interrupt controller, so the MRF24WG INT line is
 * polled. The driver only waits for interrupts in loops that call
 * WF_TimerRead(), so WF_TimerRead() also dispatches the handler. The emulation
 * follows Digilent's MicroBlaze stub (utility/fpga/wf_eint_stub.c), which is
 * what this driver version was used with:
 *   - a falling edge on INT makes the interrupt pending;
 *   - a pending interrupt runs WF_EintHandler() once, if enabled and INT is
 *     still low; the dispatch does NOT disable the interrupt (the handler and
 *     the driver decide that themselves);
 *   - WF_EintEnable() makes the interrupt pending if INT is already low, so an
 *     edge missed while disabled is not lost; a high line clears it.
 * Treating INT as a level instead (run the handler whenever it is low) makes
 * raw moves complete early on a stale INT2 and leaves the interrupt disabled
 * after InterruptCheck(), which shows up as driver errors 60, 50 and 57.
 */
#include <string.h>
#include "hal.h"
#include "config.h"
#include "net.h"
#include "protocol.h"
#include "wifi.h"
#include "mrf24wg/ud_inc/shared/wf_universal_driver.h"

/* ================================================================ driver stubs */

static int eint_enabled;
static int eint_pending;
static int eint_last = 1;               /* INT level at the previous poll */
static int in_eint;

static inline int int_low(void) { return !(GPIO_IN & GPIO_INT_N); }

static void eint_dispatch(void)
{
    int low = int_low();
    if (low && eint_last) eint_pending = 1;     /* falling edge */
    eint_last = !low;
    if (eint_enabled && eint_pending && !in_eint) {
        eint_pending = 0;
        if (low) {
            in_eint = 1;
            WF_EintHandler();
            in_eint = 0;
            eint_last = !int_low();
        }
    }
}

void WF_GpioInit(void)
{
    /* hibernate high (asleep), reset low (in reset), chip select high */
    GPIO_OUT = GPIO_CS_N | GPIO_HIBERNATE;
}

void WF_GpioSetReset(uint8_t level)
{
    if (level) GPIO_OUT |= GPIO_RESET_N;
    else       GPIO_OUT &= ~GPIO_RESET_N;
}

void WF_GpioSetHibernate(uint8_t level)
{
    if (level) GPIO_OUT |= GPIO_HIBERNATE;
    else       GPIO_OUT &= ~GPIO_HIBERNATE;
}

void WF_IOSetChipSelect(uint8_t level)
{
    if (level) GPIO_OUT |= GPIO_CS_N;
    else       GPIO_OUT &= ~GPIO_CS_N;
}

void WF_SpiInit(void)
{
    SPI_CLKDIV = 4;                     /* 100 MHz / (2 * 5) = 10 MHz, mode 3 */
    GPIO_OUT |= GPIO_CS_N;
}

void WF_SpiEnableChipSelect(void)  { GPIO_OUT &= ~GPIO_CS_N; }
void WF_SpiDisableChipSelect(void) { GPIO_OUT |= GPIO_CS_N; }

/* Clocks max(txLength, rxLength) bytes. Bytes past txLength are sent as 0xFF;
 * the first rxLength received bytes are stored (same as the PIC32 stub).
 * WriteWFArray() passes a NULL rx buffer; RAM starts at address 0 here, so
 * storing through it would overwrite the reset code. */
void WF_SpiTxRx(const uint8_t *p_txBuf, uint16_t txLength, uint8_t *p_rxBuf, uint16_t rxLength)
{
    uint16_t n = txLength > rxLength ? txLength : rxLength;
    for (uint16_t i = 0; i < n; i++) {
        SPI_DATA = i < txLength ? p_txBuf[i] : 0xFF;
        while (SPI_STATUS & 1)
            ;
        uint8_t b = (uint8_t)SPI_DATA;
        if (p_rxBuf && i < rxLength) p_rxBuf[i] = b;
    }
}

void WF_EintInit(void)        { eint_enabled = 0; eint_pending = 0; eint_last = !int_low(); }
void WF_EintEnable(void)      { eint_pending = int_low(); eint_enabled = 1; }
void WF_EintDisable(void)     { eint_enabled = 0; }
bool WF_isEintDisabled(void)  { return !eint_enabled; }
bool WF_isEintPending(void)   { return eint_pending; }

void WF_TimerInit(void) {}

uint32_t SYSGetMilliSecond(void) { return TIMER_MS; }

uint32_t WF_TimerRead(void)
{
    eint_dispatch();
    return TIMER_MS;
}

uint64_t WF_TimerReadr(void)
{
    uint32_t lo = TIMER_CYCLES_LO;      /* latches the high word */
    return ((uint64_t)TIMER_CYCLES_HI << 32) | lo;
}

/* ================================================================ connection manager */

enum { W_OFF, W_RESETTING, W_CONNECTING, W_CONNECTED, W_RETRY_WAIT, W_ABSENT };

static int      state = W_OFF;
static uint32_t retry_at;
static uint8_t  mac[6];

/* events recorded by the driver callback, handled in wifi_poll() */
static volatile int ev_init = -1;       /* eventData of WF_EVENT_INITIALIZATION */
static volatile int ev_connected, ev_failed, ev_lost_temp, ev_lost_perm, ev_back;
static volatile int ev_wrong_chip;      /* raw move timed out during init, see WF_ProcessEvent */
static volatile uint32_t ev_error;

/* one received frame, copied out of the module and handled in wifi_poll() */
static uint8_t  rxbuf[1536];
static int      rx_len;

void WF_ProcessEvent(uint8_t eventType, uint32_t eventData)
{
    switch (eventType) {
    case WF_EVENT_INITIALIZATION:              ev_init = (int)eventData; break;
    case WF_EVENT_CONNECTION_SUCCESSFUL:       ev_connected = 1; break;
    case WF_EVENT_CONNECTION_FAILED:           ev_failed = 1; ev_error = eventData; break;
    case WF_EVENT_CONNECTION_TEMPORARILY_LOST: ev_lost_temp = 1; break;
    case WF_EVENT_CONNECTION_PERMANENTLY_LOST: ev_lost_perm = 1; break;
    case WF_EVENT_CONNECTION_REESTABLISHED:    ev_back = 1; break;
    case WF_EVENT_ERROR:
        /* The first raw move on RAW4 (scratch mount in RawInit) never completes
         * on an MRF24WB0MA: that chip has no RAW4/RAW5 and does not answer the
         * MRF24WG management messages, so every later step fails too. Report it
         * once instead of a screen of driver errors. */
        if (state == W_RESETTING && eventData == UD_ERROR_RAW_INTERRUPT_TIMEOUT)
            ev_wrong_chip = 1;
        if (!ev_wrong_chip)
            log_printf("wifi: driver error %u", eventData);
        break;
    case WF_EVENT_MRF24WG_MODULE_ASSERT:
        log_printf("wifi: module assert 0x%x", eventData);
        break;
    default:
        break;
    }
}

void WF_ProcessRxPacket(void)
{
    uint16_t len = WF_RxPacketLengthGet();
    if (len > 0 && len <= sizeof(rxbuf) && rx_len == 0) {
        WF_RxPacketCopy(rxbuf, len);
        rx_len = len;
    }
    WF_RxPacketDeallocate();
}

void net_tx_frame(const uint8_t *frame, int len)
{
    if (state != W_CONNECTED) return;
    if (len < 60) len = 60;             /* minimum Ethernet frame; callers leave padding room */
    if (!WF_TxPacketAllocate((uint16_t)len)) {
        log_printf("wifi: tx buffer busy, frame dropped");
        return;
    }
    WF_TxPacketCopy((uint8_t *)frame, (uint16_t)len);
    WF_TxPacketTransmit((uint16_t)len);
}

static void configure_and_connect(void)
{
    static const uint8_t no_channels[1] = {0};
    t_scanContext scan = { WF_ACTIVE_SCAN, 1, 200, 400, 20 };

    WF_RegionalDomainSet(WF_DOMAIN_FCC);
    WF_NetworkTypeSet(WF_NETWORK_TYPE_INFRASTRUCTURE);
    WF_ChannelListSet((uint8_t *)no_channels, 0);       /* 0 channels = scan all */
    WF_ReconnectModeSet(3, WF_ATTEMPT_TO_RECONNECT, 40, WF_ATTEMPT_TO_RECONNECT);
    WF_ScanContextSet(&scan);
    WF_MacAddressGet(mac);

    WF_SsidSet((uint8_t *)WIFI_SSID, (uint8_t)strlen(WIFI_SSID));
#if WIFI_SECURITY == WIFI_SEC_OPEN
    WF_SecurityOpenSet();
#else
    {
        static const uint8_t psk[32] = WIFI_PSK;
        t_wpaContext ctx;
        memset(&ctx, 0, sizeof(ctx));
        ctx.wpaSecurityType = WF_SECURITY_WPA_AUTO_WITH_KEY;
        memcpy(ctx.keyInfo.key, psk, 32);
        ctx.keyInfo.keyLength = 32;
        memcpy(ctx.keyInfo.ssid, WIFI_SSID, strlen(WIFI_SSID));
        ctx.keyInfo.ssidLen = (uint8_t)strlen(WIFI_SSID);
        WF_SecurityWpaSet(&ctx);
    }
#endif
    static const uint8_t static_ip[4] = NET_STATIC_IP;
    static const uint8_t netmask[4] = NET_NETMASK;
    net_init(mac, static_ip, netmask);

    log_printf("wifi: module ready, MAC %02x:%02x:%02x:%02x:%02x:%02x, joining \"%s\"",
               mac[0], mac[1], mac[2], mac[3], mac[4], mac[5], WIFI_SSID);
    WF_Connect();
    state = W_CONNECTING;
}

void wifi_start(void)
{
    rx_len = 0;
    ev_init = -1;
    ev_connected = ev_failed = ev_lost_temp = ev_lost_perm = ev_back = ev_wrong_chip = 0;
    state = W_RESETTING;
    WF_Init();                  /* takes about 310 ms (hibernate and reset pulses) */
}

int wifi_linked(void)  { return state == W_CONNECTED; }
int wifi_present(void) { return state != W_ABSENT && state != W_OFF; }

static void link_change(int up)
{
    board_link(up);
    if (up) net_link_up();
    else    net_link_down();
}

void wifi_poll(void)
{
    if (state == W_OFF || state == W_ABSENT) return;

    eint_dispatch();
    WF_Task();
    eint_dispatch();

    if (rx_len) {
        net_rx_frame(rxbuf, rx_len);
        rx_len = 0;
    }

    if (ev_wrong_chip) {
        log_printf("wifi: module has no RAW4 window - looks like an MRF24WB0MA, which this "
                   "driver does not support (needs MRF24WG0MA); running on UART only");
        state = W_ABSENT;
        return;
    }
    if (ev_init >= 0) {
        int r = ev_init;
        ev_init = -1;
        if (r == WF_INIT_SUCCESSFUL) {
            configure_and_connect();
        } else {
            log_printf("wifi: no Pmod WiFi found (init error %d); running on UART only", r);
            state = W_ABSENT;
            return;
        }
    }
    if (ev_connected) {
        ev_connected = 0;
        log_printf("wifi: connected to \"%s\"", WIFI_SSID);
        state = W_CONNECTED;
        link_change(1);
    }
    if (ev_failed) {
        ev_failed = 0;
        log_printf("wifi: connection failed (code 0x%x), retrying in 5 s", ev_error);
        link_change(0);
        state = W_RETRY_WAIT;
        retry_at = millis() + 5000;
    }
    if (ev_lost_temp) {
        ev_lost_temp = 0;
        log_printf("wifi: connection lost, module is reconnecting");
        link_change(0);
        state = W_CONNECTING;
    }
    if (ev_back) {
        ev_back = 0;
        log_printf("wifi: connection re-established");
        state = W_CONNECTED;
        link_change(1);
    }
    if (ev_lost_perm) {
        ev_lost_perm = 0;
        log_printf("wifi: connection lost, retrying in 5 s");
        link_change(0);
        state = W_RETRY_WAIT;
        retry_at = millis() + 5000;
    }
    if (state == W_RETRY_WAIT && (int32_t)(millis() - retry_at) >= 0) {
        WF_Connect();
        state = W_CONNECTING;
    }
    if (state == W_CONNECTED) net_poll();
}
