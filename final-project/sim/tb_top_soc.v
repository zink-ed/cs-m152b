// tb_top_soc.v - the PicoRV32 build running real firmware (UART only,
// firmware_sim.hex) through the same protocol scenario as tb_top_uart.
`timescale 1ns/1ps

module tb_top_soc;
    localparam CPB = 16;

    reg clk = 0;
    always #5 clk = ~clk;

    reg  [15:0] sw = 16'h0000;
    reg         uart_to_dut;
    wire        uart_from_dut;
    wire [15:0] led;
    wire [6:0]  seg;
    wire        dp;
    wire [3:0]  an;
    wire        cs_n, mosi, sck, reset_n, wp, hib;

    top_soc #(.NUM_CORES(4), .CLK_HZ(100_000_000), .BAUD(100_000_000 / CPB),
              .MEM_BYTES(65536), .FIRMWARE("firmware_sim.hex")) dut (
        .clk(clk), .btnC(1'b0), .sw(sw), .RsRx(uart_to_dut), .RsTx(uart_from_dut),
        .led(led), .seg(seg), .dp(dp), .an(an),
        .wifi_cs_n(cs_n), .wifi_mosi(mosi), .wifi_miso(1'b1), .wifi_sck(sck),
        .wifi_int_n(1'b1), .wifi_reset_n(reset_n), .wifi_wp(wp), .wifi_hibernate(hib));

    `include "uart_host_model.vh"

    always @(posedge clk)
        if (dut.u_soc.trap) begin
            $display("FAILED: CPU trap at pc %h", dut.u_soc.u_cpu.reg_pc);
            $finish;
        end

    initial begin #2_000_000_000; $display("FAILED: timeout"); $finish; end
endmodule
