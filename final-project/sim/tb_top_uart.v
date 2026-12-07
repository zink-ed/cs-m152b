// tb_top_uart.v - full-system test of the wired build: host bytes go in on
// RsRx, responses come out on RsTx and are checked by uart_scenario.py.
`timescale 1ns/1ps

module tb_top_uart;
    localparam CPB = 16;                 // clocks per UART bit (fast sim baud)

    reg clk = 0;
    always #5 clk = ~clk;

    reg  [15:0] sw = 16'h0000;
    reg         uart_to_dut;
    wire        uart_from_dut;
    wire [15:0] led;
    wire [6:0]  seg;
    wire        dp;
    wire [3:0]  an;

    top_uart #(.NUM_CORES(4), .CLK_HZ(100_000_000), .BAUD(100_000_000 / CPB),
               .TIMEOUT(5000)) dut (
        .clk(clk), .btnC(1'b0), .sw(sw), .RsRx(uart_to_dut), .RsTx(uart_from_dut),
        .led(led), .seg(seg), .dp(dp), .an(an));

    `include "uart_host_model.vh"

    initial begin #500_000_000; $display("FAILED: timeout"); $finish; end
endmodule
