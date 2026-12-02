// pow_engine.v
// Parallel proof-of-work nonce search.
//
// Finds the smallest nonce in [nonce_start, nonce_end] such that
//     SHA-256(challenge || nonce_be32)
// has at least `difficulty` leading zero bits (difficulty is capped at 64).
//
// M = active_cores cores (1..NUM_CORES) run in lockstep. In each batch core i
// hashes nonce base + i, so batches cover consecutive nonces and the
// lowest-index hit in the first batch with a hit is the smallest valid
// nonce. The job configuration is latched on start, so the register file or
// UART controller may change its copy while a job runs.
//
// status codes: 0 idle, 1 busy, 2 found, 3 exhausted, 4 aborted

module pow_engine #(
    parameter NUM_CORES = 8
) (
    input  wire                 clk,
    input  wire                 rst,

    input  wire                 start,
    input  wire                 abort,
    input  wire [407:0]         challenge,      // byte 0 in [407:400]
    input  wire [7:0]           difficulty,
    input  wire [31:0]          nonce_start,
    input  wire [31:0]          nonce_end,      // inclusive
    input  wire [7:0]           active_cores,   // 0 or > NUM_CORES means all

    output reg                  busy,
    output reg  [2:0]           status,
    output reg                  done,           // one-cycle pulse at job end
    output reg  [31:0]          result_nonce,
    output reg  [63:0]          hash_count,
    output reg  [63:0]          cycle_count,
    output reg  [7:0]           batch_hashes,   // hashes completed this cycle (for rate meters)
    output wire [NUM_CORES-1:0] core_busy
);

    localparam ST_IDLE = 3'd0, ST_BUSY = 3'd1, ST_FOUND = 3'd2,
               ST_EXHAUSTED = 3'd3, ST_ABORTED = 3'd4;

    localparam CW = (NUM_CORES <= 1) ? 1 : $clog2(NUM_CORES + 1);
    localparam [7:0] NC8 = NUM_CORES;

    // ---------------------------------------------------------- job latch
    reg [407:0] chal;
    reg [63:0]  mask;           // top `difficulty` bits set
    reg [32:0]  last;           // nonce_end, 33 bits for overflow-free compares
    reg [32:0]  base;           // first nonce of the current batch
    reg [7:0]   m;              // active cores
    reg         running;
    reg         issue;          // start the cores this cycle

    wire [7:0] m_req = (active_cores == 8'd0 || active_cores > NUM_CORES) ?
                       NC8 : active_cores;
    wire [6:0] d_cap = (difficulty > 8'd64) ? 7'd64 : difficulty[6:0];
    wire [63:0] mask_req = (d_cap == 7'd0) ? 64'd0 : ~(64'hFFFF_FFFF_FFFF_FFFF >> d_cap);

    // ---------------------------------------------------------- cores
    wire [NUM_CORES-1:0] core_done;
    wire [255:0]         digest [0:NUM_CORES-1];
    reg  [NUM_CORES-1:0] valid;     // core i is hashing an in-range nonce
    wire [NUM_CORES-1:0] hit;

    genvar gi;
    generate
        for (gi = 0; gi < NUM_CORES; gi = gi + 1) begin : g_core
            wire [31:0]  nonce = base[31:0] + gi;
            wire [511:0] blk = {chal, nonce, 8'h80, 64'd440};
            sha256_core u_core (
                .clk(clk), .rst(rst),
                .start(issue && (gi < m)),
                .use_iv(1'b1),
                .block(blk),
                .busy(core_busy[gi]),
                .done(core_done[gi]),
                .digest(digest[gi])
            );
            assign hit[gi] = valid[gi] && ((digest[gi][255:192] & mask) == 64'd0);
        end
    endgenerate

    // valid mask for the batch at `base`
    integer vi;
    reg [NUM_CORES-1:0] valid_next;
    always @* begin
        for (vi = 0; vi < NUM_CORES; vi = vi + 1)
            valid_next[vi] = (vi < m) && ((base + vi) <= last);
    end

    // lowest-index hit and number of valid nonces in the batch
    integer pi;
    reg [CW-1:0] first_hit;
    reg          any_hit;
    reg [CW-1:0] n_valid;
    always @* begin
        any_hit   = 1'b0;
        first_hit = {CW{1'b0}};
        n_valid   = {CW{1'b0}};
        for (pi = NUM_CORES - 1; pi >= 0; pi = pi - 1) begin
            if (hit[pi]) begin
                any_hit   = 1'b1;
                first_hit = pi[CW-1:0];
            end
            n_valid = n_valid + valid[pi];
        end
    end

    // ---------------------------------------------------------- control
    always @(posedge clk) begin
        done         <= 1'b0;
        issue        <= 1'b0;
        batch_hashes <= 8'd0;

        if (rst) begin
            busy         <= 1'b0;
            running      <= 1'b0;
            status       <= ST_IDLE;
            result_nonce <= 32'd0;
            hash_count   <= 64'd0;
            cycle_count  <= 64'd0;
            valid        <= {NUM_CORES{1'b0}};
        end else if (start) begin
            chal         <= challenge;
            mask         <= mask_req;
            last         <= {1'b0, nonce_end};
            base         <= {1'b0, nonce_start};
            m            <= m_req;
            hash_count   <= 64'd0;
            cycle_count  <= 64'd0;
            result_nonce <= 32'd0;
            busy         <= 1'b1;
            running      <= 1'b1;
            status       <= ST_BUSY;
            issue        <= 1'b1;   // valid is computed from base on the next cycle
            valid        <= {NUM_CORES{1'b0}};
        end else if (abort && busy) begin
            busy    <= 1'b0;
            running <= 1'b0;
            status  <= ST_ABORTED;
            done    <= 1'b1;
            valid   <= {NUM_CORES{1'b0}};
        end else if (running) begin
            cycle_count <= cycle_count + 64'd1;
            if (issue)
                valid <= valid_next;
            // A done pulse in an issue cycle belongs to a job that was
            // aborted and is being replaced; the cores restart on this edge.
            if (core_done[0] && !issue) begin
                hash_count   <= hash_count + n_valid;
                batch_hashes <= n_valid;
                if (any_hit) begin
                    result_nonce <= base[31:0] + first_hit;
                    status       <= ST_FOUND;
                    busy         <= 1'b0;
                    running      <= 1'b0;
                    done         <= 1'b1;
                end else if (base + m > last) begin
                    status  <= ST_EXHAUSTED;
                    busy    <= 1'b0;
                    running <= 1'b0;
                    done    <= 1'b1;
                end else begin
                    base  <= base + m;
                    issue <= 1'b1;
                end
            end
        end
    end

endmodule
