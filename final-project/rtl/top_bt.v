// top_bt.v - Basys 3 top level, Bluetooth build: the wired build (top_uart)
// with its UART also brought out to a Pmod BT2 (RN-42, Bluetooth SPP) on JA.
//
// The laptop pairs with the RN-42 and gets a serial port (/dev/rfcomm0); the
// job protocol is the same as over USB. The USB-UART stays connected too:
// both receive lines idle high, so they are ANDed and whichever link is
// talking is heard; replies go out on both. Use one link at a time.
//
// Pmod BT2 J1 (from Digilent's PmodBT2 IP and driver): pin 1 RTS (module
// output, unused), pin 2 RX (module input), pin 3 TX (module output),
// pin 4 CTS (module input, held low = clear to send, as Digilent's driver does).
// RN-42: 8N1; this module reports "Baudrt(SW4)=9600", so build.tcl builds bt at
// 9600 baud (the USB-UART then also runs at 9600: powclient.py --baud 9600).

module top_bt #(
    parameter NUM_CORES    = 8,
    parameter CLK_HZ       = 100_000_000,
    parameter BAUD         = 115_200
) (
    input  wire        clk,
    input  wire        btnC,
    input  wire [15:0] sw,
    input  wire        RsRx,        // USB-UART
    output wire        RsTx,
    input  wire        bt_tx,       // JA3: Pmod BT2 TX -> FPGA
    output wire        bt_rx,       // JA2: FPGA -> Pmod BT2 RX
    output wire        bt_cts,      // JA4: held low
    input  wire        bt_rts,      // JA1: unused
    output wire [15:0] led,
    output wire [6:0]  seg,
    output wire        dp,
    output wire [3:0]  an
);
    wire tx;

    top_uart #(.NUM_CORES(NUM_CORES), .CLK_HZ(CLK_HZ), .BAUD(BAUD)) u_core (
        .clk(clk), .btnC(btnC), .sw(sw),
        .RsRx(RsRx & bt_tx), .RsTx(tx),
        .led(led), .seg(seg), .dp(dp), .an(an));

    assign RsTx   = tx;
    assign bt_rx  = tx;
    assign bt_cts = 1'b0;
endmodule
