// board_io.v - hash-rate meter and 7-segment display for the Basys 3.

// Counts hashes per second in units of 10 kH/s, so 1192 means 11.92 MH/s.
module rate_meter #(
    parameter CLK_HZ = 100_000_000
) (
    input  wire        clk,
    input  wire        rst,
    input  wire [7:0]  hashes,      // hashes completed this cycle
    output reg  [13:0] rate         // last full second, 10 kH/s units, saturates at 9999
);
    reg [13:0] pre;                 // 0..9999 hashes toward the next tick
    reg [15:0] ticks;
    reg [$clog2(CLK_HZ)-1:0] sec;

    wire [14:0] pre_sum = pre + hashes;
    wire        tick    = (pre_sum >= 15'd10000);

    always @(posedge clk) begin
        if (rst) begin
            pre <= 0; ticks <= 0; sec <= 0; rate <= 0;
        end else begin
            pre <= tick ? pre_sum - 15'd10000 : pre_sum[13:0];
            if (sec == CLK_HZ - 1) begin
                sec   <= 0;
                rate  <= (ticks + tick > 16'd9999) ? 14'd9999 : ticks + tick;
                ticks <= 0;
            end else begin
                sec   <= sec + 1'b1;
                ticks <= ticks + tick;
            end
        end
    end
endmodule


// 14-bit binary to 4 BCD digits (double dabble), combinational.
module bin2bcd14 (
    input  wire [13:0] bin,
    output reg  [15:0] bcd
);
    integer i;
    reg [29:0] s;
    always @* begin
        s = {16'd0, bin};
        for (i = 0; i < 14; i = i + 1) begin
            if (s[17:14] >= 5) s[17:14] = s[17:14] + 3;
            if (s[21:18] >= 5) s[21:18] = s[21:18] + 3;
            if (s[25:22] >= 5) s[25:22] = s[25:22] + 3;
            if (s[29:26] >= 5) s[29:26] = s[29:26] + 3;
            s = s << 1;
        end
        bcd = s[29:14];
    end
endmodule


// Four-digit multiplexed display. Basys 3 segments and anodes are active low.
// digit 3 is the leftmost. dp_mask bit i lights the decimal point of digit i.
module sevenseg #(
    parameter CLK_HZ = 100_000_000
) (
    input  wire        clk,
    input  wire [15:0] value,       // four hex digits
    input  wire [3:0]  dp_mask,
    input  wire [3:0]  blank,       // bit i blanks digit i
    output reg  [6:0]  seg,         // {g,f,e,d,c,b,a}, active low
    output reg         dp,
    output reg  [3:0]  an
);
    localparam REFRESH = CLK_HZ / 4000;     // ~1 kHz per digit
    reg [$clog2(REFRESH)-1:0] cnt = 0;
    reg [1:0] digit = 0;

    always @(posedge clk) begin
        if (cnt == REFRESH - 1) begin cnt <= 0; digit <= digit + 1'b1; end
        else cnt <= cnt + 1'b1;
    end

    wire [3:0] nib = value[digit*4 +: 4];

    always @(posedge clk) begin
        an <= blank[digit] ? 4'b1111 : ~(4'b0001 << digit);
        dp <= ~dp_mask[digit];
        case (nib)                          //  gfedcba
            4'h0: seg <= 7'b1000000; 4'h1: seg <= 7'b1111001;
            4'h2: seg <= 7'b0100100; 4'h3: seg <= 7'b0110000;
            4'h4: seg <= 7'b0011001; 4'h5: seg <= 7'b0010010;
            4'h6: seg <= 7'b0000010; 4'h7: seg <= 7'b1111000;
            4'h8: seg <= 7'b0000000; 4'h9: seg <= 7'b0010000;
            4'hA: seg <= 7'b0001000; 4'hB: seg <= 7'b0000011;
            4'hC: seg <= 7'b1000110; 4'hD: seg <= 7'b0100001;
            4'hE: seg <= 7'b0000110; default: seg <= 7'b0001110;
        endcase
    end
endmodule


// Status lights and display shared by both top levels.
//   SW15 = 0: hash rate in MH/s (dd.dd)
//   SW15 = 1: last result nonce in hex, SW14 selects the upper (1) or lower (0) half
//   LED0 busy, LED1 found, LED2 exhausted, LED3 aborted, LED4 rx frame,
//   LED5 bad frame, LED6 link (Wi-Fi up in the SoC build), LED7 heartbeat,
//   LED15..8 cores running
module status_display #(
    parameter NUM_CORES = 8,
    parameter CLK_HZ    = 100_000_000
) (
    input  wire                 clk,
    input  wire                 rst,
    input  wire [15:0]          sw,
    input  wire [2:0]           eng_status,
    input  wire [31:0]          result_nonce,
    input  wire [7:0]           batch_hashes,
    input  wire [NUM_CORES-1:0] core_busy,
    input  wire                 frame_ok,
    input  wire                 frame_bad,
    input  wire                 link_up,
    output wire [15:0]          led,
    output wire [6:0]           seg,
    output wire                 dp,
    output wire [3:0]           an
);
    wire [13:0] rate;
    wire [15:0] rate_bcd;
    rate_meter #(.CLK_HZ(CLK_HZ)) u_rate (.clk(clk), .rst(rst), .hashes(batch_hashes), .rate(rate));
    bin2bcd14 u_bcd (.bin(rate), .bcd(rate_bcd));

    wire [15:0] value = !sw[15] ? rate_bcd : (sw[14] ? result_nonce[31:16] : result_nonce[15:0]);
    sevenseg #(.CLK_HZ(CLK_HZ)) u_seg (.clk(clk), .value(value),
        .dp_mask(sw[15] ? 4'b0000 : 4'b0100), .blank(4'b0000),
        .seg(seg), .dp(dp), .an(an));

    // stretch one-cycle pulses so they are visible (~80 ms)
    reg [22:0] ok_s, bad_s;
    reg [26:0] hb;
    always @(posedge clk) begin
        hb    <= hb + 1'b1;
        ok_s  <= frame_ok  ? 23'h7FFFFF : (ok_s  != 0 ? ok_s  - 1'b1 : 0);
        bad_s <= frame_bad ? 23'h7FFFFF : (bad_s != 0 ? bad_s - 1'b1 : 0);
    end

    wire [7:0] cores8 = core_busy;
    assign led[0]    = (eng_status == 3'd1);
    assign led[1]    = (eng_status == 3'd2);
    assign led[2]    = (eng_status == 3'd3);
    assign led[3]    = (eng_status == 3'd4);
    assign led[4]    = (ok_s != 0);
    assign led[5]    = (bad_s != 0);
    assign led[6]    = link_up;
    assign led[7]    = hb[26];
    assign led[15:8] = cores8;
endmodule
