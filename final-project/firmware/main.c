/* main.c - PicoRV32 firmware for the Wi-Fi proof-of-work accelerator.
 *
 * Serves the job protocol over the USB-UART and, once the Pmod WiFi has
 * joined the network, over UDP port 5005. Without a Pmod WiFi it keeps
 * working over the UART.
 */
#include "hal.h"
#include "protocol.h"
#include "wifi.h"

int main(void)
{
    proto_init();
    board_link(0);
    log_printf("basys3-pow firmware, %u cores at %u MHz",
               ENG_NUM_CORES, ENG_CLK_HZ / 1000000);

#ifndef NO_WIFI
    wifi_start();
#endif

    for (;;) {
        while (UART_STATUS & UART_RX_AVAIL)
            proto_uart_byte((uint8_t)UART_DATA);
        proto_uart_tick();
        proto_poll();
#ifndef NO_WIFI
        wifi_poll();
#endif
    }
}
