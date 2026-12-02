// bt_passthrough.v - wires the Basys 3 USB-UART straight to the Pmod BT2 on JA,
// so the RN-42 can be configured from the laptop (vivado/build.tcl btcfg).
//
//   ./host/bt2_config.py --port /dev/ttyUSB1        (within 60 s of power-up)
//
// LED0 follows the module's TX line and LED1 the laptop's, so activity is
// visible.

module bt_passthrough (
    input  wire       RsRx,     // laptop -> FPGA
    output wire       RsTx,     // FPGA -> laptop
    input  wire       bt_tx,    // JA3: module TX
    output wire       bt_rx,    // JA2: module RX
    output wire       bt_cts,   // JA4: held low
    input  wire       bt_rts,   // JA1: unused
    output wire [1:0] led
);
    assign bt_rx  = RsRx;
    assign RsTx   = bt_tx;
    assign bt_cts = 1'b0;
    assign led    = {~RsRx, ~bt_tx};
endmodule
