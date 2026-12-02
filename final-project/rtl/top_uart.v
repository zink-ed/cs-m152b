// top_uart.v - Basys 3 top level, wired build (no CPU).
// The job protocol runs in hardware over the on-board USB-UART.
// SW3..SW0 select the number of active cores; at 0 the host's SET_CORES
// request applies (default all). BTNC resets.

module top_uart #(
    parameter NUM_CORES    = 8,
    parameter CLK_HZ       = 100_000_000,
    parameter BAUD         = 115_200,
    parameter TIMEOUT      = CLK_HZ / 100       // partial-frame timeout, 10 ms
) (
    input  wire        clk,         // 100 MHz oscillator, W5
    input  wire        btnC,
    input  wire [15:0] sw,
    input  wire        RsRx,
    output wire        RsTx,
    output wire [15:0] led,
    output wire [6:0]  seg,
    output wire        dp,
    output wire [3:0]  an
);
    localparam CPB = CLK_HZ / BAUD;
    localparam [7:0] NC8 = NUM_CORES;

    // power-on and button reset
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

    wire [7:0] rx_data;
    wire       rx_valid, rx_err;
    wire [7:0] tx_data;
    wire       tx_send, tx_ready;

    uart_rx #(.CLKS_PER_BIT(CPB)) u_rx (.clk(clk_sys), .rst(rst), .rx(RsRx),
        .data(rx_data), .valid(rx_valid), .frame_err(rx_err));
    uart_tx #(.CLKS_PER_BIT(CPB)) u_tx (.clk(clk_sys), .rst(rst), .data(tx_data),
        .send(tx_send), .ready(tx_ready), .tx(RsTx));

    wire         eng_start, eng_abort, eng_busy, eng_done;
    wire [407:0] challenge;
    wire [7:0]   difficulty, batch_hashes;
    wire [31:0]  nonce_start, nonce_end, result_nonce;
    wire [2:0]   eng_status;
    wire [63:0]  hash_count, cycle_count;
    wire [NUM_CORES-1:0] core_busy;
    wire [7:0]   host_cores;
    // switches override the host's SET_CORES request when non-zero
    wire [7:0]   active = (sw_s[3:0] != 4'd0) ? {4'd0, sw_s[3:0]} : host_cores;
    wire [7:0]   active_eff = (active == 0 || active > NUM_CORES) ? NC8 : active;
    wire         frame_ok, frame_bad;

    frame_ctrl #(.NUM_CORES(NUM_CORES), .CLK_MHZ(CLK_HZ / 1_000_000),
                 .TIMEOUT_CYCLES(TIMEOUT), .FLAGS(8'h01)) u_ctrl (
        .clk(clk_sys), .rst(rst),
        .rx_data(rx_data), .rx_valid(rx_valid),
        .tx_data(tx_data), .tx_send(tx_send), .tx_ready(tx_ready),
        .eng_start(eng_start), .eng_abort(eng_abort),
        .eng_challenge(challenge), .eng_difficulty(difficulty),
        .eng_nonce_start(nonce_start), .eng_nonce_end(nonce_end),
        .eng_busy(eng_busy), .eng_done(eng_done), .eng_status(eng_status),
        .eng_result_nonce(result_nonce), .eng_hash_count(hash_count),
        .eng_cycle_count(cycle_count), .active_cores(active_eff), .host_cores(host_cores),
        .frame_ok(frame_ok), .frame_bad(frame_bad));

    pow_engine #(.NUM_CORES(NUM_CORES)) u_engine (
        .clk(clk_sys), .rst(rst), .start(eng_start), .abort(eng_abort),
        .challenge(challenge), .difficulty(difficulty),
        .nonce_start(nonce_start), .nonce_end(nonce_end), .active_cores(active),
        .busy(eng_busy), .status(eng_status), .done(eng_done),
        .result_nonce(result_nonce), .hash_count(hash_count), .cycle_count(cycle_count),
        .batch_hashes(batch_hashes), .core_busy(core_busy));

    status_display #(.NUM_CORES(NUM_CORES), .CLK_HZ(CLK_HZ)) u_disp (
        .clk(clk_sys), .rst(rst), .sw(sw_s), .eng_status(eng_status), .result_nonce(result_nonce),
        .batch_hashes(batch_hashes), .core_busy(core_busy),
        .frame_ok(frame_ok), .frame_bad(frame_bad | rx_err), .link_up(1'b0),
        .led(led), .seg(seg), .dp(dp), .an(an));

endmodule
