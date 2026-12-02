// frame_ctrl.v
// Hardware implementation of the job protocol (see docs/PROTOCOL.md) over a
// byte stream. Used by top_uart; the PicoRV32 firmware implements the same
// protocol in C for UART and UDP.
//
// Frame: SYNC TYPE LEN PAYLOAD[LEN] CHK, CHK = XOR of TYPE, LEN and PAYLOAD.
// Host -> board SYNC = A5, board -> host SYNC = 5A. Multi-byte fields are
// big endian.

module frame_ctrl #(
    parameter NUM_CORES      = 8,
    parameter CLK_MHZ        = 100,
    parameter TIMEOUT_CYCLES = 1_000_000,   // drop a partial frame after 10 ms of silence
    parameter FLAGS          = 8'h01        // bit0: hardware frame controller
) (
    input  wire         clk,
    input  wire         rst,

    // byte stream in
    input  wire [7:0]   rx_data,
    input  wire         rx_valid,
    // byte stream out
    output wire [7:0]   tx_data,
    output wire         tx_send,
    input  wire         tx_ready,

    // engine
    output reg          eng_start,
    output reg          eng_abort,
    output reg  [407:0] eng_challenge,
    output reg  [7:0]   eng_difficulty,
    output reg  [31:0]  eng_nonce_start,
    output reg  [31:0]  eng_nonce_end,
    input  wire         eng_busy,
    input  wire         eng_done,
    input  wire [2:0]   eng_status,
    input  wire [31:0]  eng_result_nonce,
    input  wire [63:0]  eng_hash_count,
    input  wire [63:0]  eng_cycle_count,
    input  wire [7:0]   active_cores,   // effective count, for INFO
    output reg  [7:0]   host_cores,     // SET_CORES request (0 = all)

    output reg          frame_ok,       // pulses for activity LEDs
    output reg          frame_bad
);

    localparam [7:0] SYNC_IN = 8'hA5, SYNC_OUT = 8'h5A;
    localparam [7:0] T_SUBMIT = 8'h01, T_CANCEL = 8'h02, T_INFO = 8'h03, T_GET = 8'h04,
                     T_CORES = 8'h05;
    localparam [7:0] T_ACK = 8'h81, T_RESULT = 8'h82, T_INFO_R = 8'h83,
                     T_STATUS = 8'h84, T_ERROR = 8'h8F;
    localparam [7:0] ACK_OK = 8'd0, ACK_DUP = 8'd1, ACK_BUSY = 8'd2;
    localparam [7:0] ERR_CHK = 8'd1, ERR_TYPE = 8'd2, ERR_LEN = 8'd3;
    localparam [7:0] PROTO_VERSION = 8'd1;
    localparam [7:0] NC8 = NUM_CORES;
    localparam [7:0] MHZ8 = CLK_MHZ;

    // ------------------------------------------------------------ receive
    localparam R_SYNC = 3'd0, R_TYPE = 3'd1, R_LEN = 3'd2, R_PAY = 3'd3,
               R_CHK = 3'd4, R_EXEC = 3'd5;

    reg [2:0]   rstate;
    reg [7:0]   rtype, rlen, rcnt, rchk;
    reg         chk_good;
    reg [511:0] pay;                    // last 64 payload bytes, first byte in [511:504]
    reg [$clog2(TIMEOUT_CYCLES+1)-1:0] idle_cnt;

    // ------------------------------------------------------------ job state
    reg [31:0] cur_job;
    reg [31:0] res_job;                 // job the stored result belongs to
    reg        have_result;
    reg [7:0]  res_status;
    reg [31:0] res_nonce;
    reg [63:0] res_hashes, res_cycles;

    // pending responses
    reg       p_err, p_ack, p_result, p_info, p_status;
    reg [7:0] err_code, ack_code;
    reg [31:0] ack_job;

    // transmit-side state (declared here so the receive block can see load/sel)
    localparam BUFB = 28;                       // sync + type + len + 25 payload bytes
    reg [8*BUFB-1:0] tbuf;
    reg [5:0]        tn, tidx;                  // bytes in frame (without chk), index
    reg [7:0]        tchk;
    reg              tbusy;

    wire any_pending = p_err | p_ack | p_result | p_info | p_status;
    wire load = !tbusy && any_pending && !rst;
    wire [2:0] sel = p_err ? 3'd0 : p_ack ? 3'd1 : p_result ? 3'd2 : p_info ? 3'd3 : 3'd4;

    wire [31:0] sub_job   = pay[511:480];
    wire [7:0]  sub_diff  = pay[479:472];
    wire [31:0] sub_start = pay[471:440];
    wire [31:0] sub_end   = pay[439:408];
    wire [407:0] sub_chal = pay[407:0];

    always @(posedge clk) begin
        eng_start <= 1'b0;
        eng_abort <= 1'b0;
        frame_ok  <= 1'b0;
        frame_bad <= 1'b0;

        if (rst) begin
            rstate      <= R_SYNC;
            idle_cnt    <= 0;
            cur_job     <= 32'd0;
            have_result <= 1'b0;
            host_cores  <= 8'd0;
            p_err <= 1'b0; p_ack <= 1'b0; p_result <= 1'b0; p_info <= 1'b0; p_status <= 1'b0;
        end else begin
            // clear pending flags when the transmitter takes them
            if (load) begin
                case (sel)
                    3'd0: p_err    <= 1'b0;
                    3'd1: p_ack    <= 1'b0;
                    3'd2: p_result <= 1'b0;
                    3'd3: p_info   <= 1'b0;
                    default: p_status <= 1'b0;
                endcase
            end

            // engine finished
            if (eng_done) begin
                have_result <= 1'b1;
                res_job     <= cur_job;
                res_status  <= (eng_status == 3'd2) ? 8'd1 :
                               (eng_status == 3'd3) ? 8'd2 : 8'd3;
                res_nonce   <= eng_result_nonce;
                res_hashes  <= eng_hash_count;
                res_cycles  <= eng_cycle_count;
                p_result    <= 1'b1;
            end

            // inter-byte timeout
            if (rx_valid || rstate == R_SYNC)
                idle_cnt <= 0;
            else if (idle_cnt == TIMEOUT_CYCLES) begin
                rstate   <= R_SYNC;
                idle_cnt <= 0;
            end else
                idle_cnt <= idle_cnt + 1'b1;

            case (rstate)
                R_SYNC: if (rx_valid && rx_data == SYNC_IN) rstate <= R_TYPE;
                R_TYPE: if (rx_valid) begin
                    rtype  <= rx_data;
                    rchk   <= rx_data;
                    rstate <= R_LEN;
                end
                R_LEN: if (rx_valid) begin
                    rlen   <= rx_data;
                    rcnt   <= rx_data;
                    rchk   <= rchk ^ rx_data;
                    rstate <= (rx_data == 8'd0) ? R_CHK : R_PAY;
                end
                R_PAY: if (rx_valid) begin
                    pay    <= {pay[503:0], rx_data};
                    rchk   <= rchk ^ rx_data;
                    rcnt   <= rcnt - 1'b1;
                    if (rcnt == 8'd1) rstate <= R_CHK;
                end
                R_CHK: if (rx_valid) begin
                    chk_good <= (rx_data == rchk);
                    rstate   <= R_EXEC;
                end
                R_EXEC: begin
                    rstate <= R_SYNC;
                    if (!chk_good) begin
                        p_err <= 1'b1; err_code <= ERR_CHK; frame_bad <= 1'b1;
                    end else begin
                        frame_ok <= 1'b1;
                        case (rtype)
                            T_SUBMIT: if (rlen != 8'd64) begin
                                p_err <= 1'b1; err_code <= ERR_LEN;
                            end else begin
                                p_ack   <= 1'b1;
                                ack_job <= sub_job;
                                if (sub_job == cur_job && (eng_busy || have_result)) begin
                                    ack_code <= ACK_DUP;            // retransmission
                                    if (!eng_busy) p_result <= 1'b1;
                                end else if (eng_busy) begin
                                    ack_code <= ACK_BUSY;
                                end else begin
                                    ack_code        <= ACK_OK;
                                    cur_job         <= sub_job;
                                    have_result     <= 1'b0;
                                    eng_challenge   <= sub_chal;
                                    eng_difficulty  <= sub_diff;
                                    eng_nonce_start <= sub_start;
                                    eng_nonce_end   <= sub_end;
                                    eng_start       <= 1'b1;
                                end
                            end
                            T_CANCEL: if (rlen != 8'd0) begin
                                p_err <= 1'b1; err_code <= ERR_LEN;
                            end else if (eng_busy)
                                eng_abort <= 1'b1;          // RESULT(aborted) follows
                            else
                                p_status <= 1'b1;
                            T_INFO: if (rlen != 8'd0) begin
                                p_err <= 1'b1; err_code <= ERR_LEN;
                            end else
                                p_info <= 1'b1;
                            T_GET: if (rlen != 8'd0) begin
                                p_err <= 1'b1; err_code <= ERR_LEN;
                            end else if (!eng_busy && have_result)
                                p_result <= 1'b1;
                            else
                                p_status <= 1'b1;
                            T_CORES: if (rlen != 8'd1) begin
                                p_err <= 1'b1; err_code <= ERR_LEN;
                            end else begin
                                host_cores <= pay[7:0];
                                p_info     <= 1'b1;
                            end
                            default: begin
                                p_err <= 1'b1; err_code <= ERR_TYPE;
                            end
                        endcase
                    end
                end
                default: rstate <= R_SYNC;
            endcase
        end
    end

    // ------------------------------------------------------------ transmit
    wire [7:0] cur_byte = (tidx == tn) ? tchk : tbuf[8*BUFB-1 -: 8];
    assign tx_data = cur_byte;
    assign tx_send = tbusy && tx_ready;

    always @(posedge clk) begin
        if (rst) begin
            tbusy <= 1'b0;
        end else if (load) begin
            tbusy <= 1'b1;
            tidx  <= 6'd0;
            tchk  <= 8'd0;
            case (sel)
                3'd0: begin tn <= 6'd4;
                    tbuf <= {SYNC_OUT, T_ERROR, 8'd1, err_code, {(BUFB-4)*8{1'b0}}}; end
                3'd1: begin tn <= 6'd8;
                    tbuf <= {SYNC_OUT, T_ACK, 8'd5, ack_job, ack_code, {(BUFB-8)*8{1'b0}}}; end
                3'd2: begin tn <= 6'd28;
                    tbuf <= {SYNC_OUT, T_RESULT, 8'd25, res_job, res_status, res_nonce,
                             res_hashes, res_cycles}; end
                3'd3: begin tn <= 6'd9;
                    tbuf <= {SYNC_OUT, T_INFO_R, 8'd6, PROTO_VERSION, NC8,
                             active_cores, MHZ8, FLAGS, 8'd64, {(BUFB-9)*8{1'b0}}}; end
                default: begin tn <= 6'd8;
                    tbuf <= {SYNC_OUT, T_STATUS, 8'd5, cur_job, {7'd0, eng_busy},
                             {(BUFB-8)*8{1'b0}}}; end
            endcase
        end else if (tx_send) begin
            if (tidx != 6'd0) tchk <= tchk ^ cur_byte;
            tbuf <= tbuf << 8;
            tidx <= tidx + 1'b1;
            if (tidx == tn) tbusy <= 1'b0;      // checksum byte sent
        end
    end

endmodule
