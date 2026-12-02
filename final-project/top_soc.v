// top_soc.v - Basys 3 top level, Wi-Fi build.
// PicoRV32 runs the network firmware; the Pmod WiFi sits on connector JA.
// The same job protocol is served over UDP (port 5005) and the USB-UART.
// SW3..SW0 select the number of active cores (0 = firmware/host choice).
// LED6 lights when the board has joined the Wi-Fi network.

module top_soc #(
    parameter NUM_CORES = 6,
    parameter CLK_HZ    = 100_000_000,
    parameter MEM_BYTES = 64 * 1024,
    parameter BAUD      = 115_200,
    parameter FIRMWARE  = "firmware.hex",
    parameter MS_CYCLES = CLK_HZ / 1000
) (
    input  wire        clk,         // 100 MHz oscillator, W5
    input  wire        btnC,
    input  wire [15:0] sw,
    input  wire        RsRx,
    output wire        RsTx,
    output wire [15:0] led,
    output wire [6:0]  seg,
    output wire        dp,
    output wire [3:0]  an,

    output wire        wifi_cs_n,
    output wire        wifi_mosi,
    input  wire        wifi_miso,
    output wire        wifi_sck,
    input  wire        wifi_int_n,
    output wire        wifi_reset_n,
    output wire        wifi_wp,
    output wire        wifi_hibernate
);
    // CLK_HZ other than 100 MHz is made by an MMCM (see clock_gen.v)
    wire clk_sys, locked;
    clock_gen #(.OUT_MHZ(CLK_HZ / 1_000_000)) u_clk (.clk_in(clk), .clk_out(clk_sys), .locked(locked));

    reg [3:0] btn_sync = 0;
    reg [7:0] por = 8'hFF;
    always @(posedge clk_sys) begin
        btn_sync <= {btn_sync[2:0], btnC};
        if (btn_sync[3] || !locked) por <= 8'hFF;
        else if (por != 0) por <= por - 1'b1;
    end
    wire rst = (por != 0);

    // switches are asynchronous to the clock
    reg [15:0] sw_m, sw_s;
    always @(posedge clk_sys) begin sw_m <= sw; sw_s <= sw_m; end

    wire [3:0] gpio_out;
    assign wifi_cs_n      = gpio_out[0];
    assign wifi_reset_n   = gpio_out[1];
    assign wifi_wp        = gpio_out[2];
    assign wifi_hibernate = gpio_out[3];

    wire        link_up, frame_ok, frame_bad, trap;
    wire [2:0]  eng_status;
    wire [31:0] result_nonce;
    wire [7:0]  batch_hashes;
    wire [NUM_CORES-1:0] core_busy;

    soc #(.NUM_CORES(NUM_CORES), .CLK_HZ(CLK_HZ), .MEM_BYTES(MEM_BYTES),
          .BAUD(BAUD), .FIRMWARE(FIRMWARE), .MS_CYCLES(MS_CYCLES)) u_soc (
        .clk(clk_sys), .rst(rst),
        .uart_rx(RsRx), .uart_tx(RsTx),
        .spi_sck(wifi_sck), .spi_mosi(wifi_mosi), .spi_miso(wifi_miso),
        .gpio_out(gpio_out), .gpio_in({3'b111, wifi_int_n}),
        .sw(sw_s), .link_up(link_up), .frame_ok(frame_ok), .frame_bad(frame_bad),
        .eng_status(eng_status), .eng_result_nonce(result_nonce),
        .eng_batch_hashes(batch_hashes), .eng_core_busy(core_busy),
        .trap(trap));

    wire [15:0] led_i;
    status_display #(.NUM_CORES(NUM_CORES), .CLK_HZ(CLK_HZ)) u_disp (
        .clk(clk_sys), .rst(rst), .sw(sw_s), .eng_status(eng_status), .result_nonce(result_nonce),
        .batch_hashes(batch_hashes), .core_busy(core_busy),
        .frame_ok(frame_ok), .frame_bad(frame_bad), .link_up(link_up),
        .led(led_i), .seg(seg), .dp(dp), .an(an));

    // LED7 is the heartbeat; it stays solid on if the CPU traps.
    assign led = {led_i[15:8], led_i[7] | trap, led_i[6:0]};
endmodule
