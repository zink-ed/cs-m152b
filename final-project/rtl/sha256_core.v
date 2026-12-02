// sha256_core.v
// Iterative SHA-256 compression function: one round per clock.
//
// Latency: start is sampled on cycle 0, rounds run on cycles 1..64, the
// final addition happens on cycle 65, and done pulses on cycle 66 with the
// digest valid in the same cycle. A new start may be issued on the cycle
// done is high (or at any time; start always restarts the core).
//
// Timing note: h + K[t] + W[t] is computed one round ahead (hkw register),
// so the round's critical path is hkw + Sigma1(e) + Ch(e,f,g) followed by the
// T1 + T2 add.
//
// Byte order: block[511:480] is W0 (bytes 0..3 of the message block, big
// endian), digest[255:224] is H0.

module sha256_core (
    input  wire         clk,
    input  wire         rst,
    input  wire         start,      // load a block and begin
    input  wire         use_iv,     // 1: start from the standard IV, 0: chain from digest
    input  wire [511:0] block,
    output reg          busy,
    output reg          done,       // one-cycle pulse, digest valid
    output reg  [255:0] digest
);

    localparam [255:0] IV = {
        32'h6a09e667, 32'hbb67ae85, 32'h3c6ef372, 32'ha54ff53a,
        32'h510e527f, 32'h9b05688c, 32'h1f83d9ab, 32'h5be0cd19
    };

    function [31:0] k_rom(input [5:0] i);
        case (i)
            6'd0:  k_rom = 32'h428a2f98; 6'd1:  k_rom = 32'h71374491;
            6'd2:  k_rom = 32'hb5c0fbcf; 6'd3:  k_rom = 32'he9b5dba5;
            6'd4:  k_rom = 32'h3956c25b; 6'd5:  k_rom = 32'h59f111f1;
            6'd6:  k_rom = 32'h923f82a4; 6'd7:  k_rom = 32'hab1c5ed5;
            6'd8:  k_rom = 32'hd807aa98; 6'd9:  k_rom = 32'h12835b01;
            6'd10: k_rom = 32'h243185be; 6'd11: k_rom = 32'h550c7dc3;
            6'd12: k_rom = 32'h72be5d74; 6'd13: k_rom = 32'h80deb1fe;
            6'd14: k_rom = 32'h9bdc06a7; 6'd15: k_rom = 32'hc19bf174;
            6'd16: k_rom = 32'he49b69c1; 6'd17: k_rom = 32'hefbe4786;
            6'd18: k_rom = 32'h0fc19dc6; 6'd19: k_rom = 32'h240ca1cc;
            6'd20: k_rom = 32'h2de92c6f; 6'd21: k_rom = 32'h4a7484aa;
            6'd22: k_rom = 32'h5cb0a9dc; 6'd23: k_rom = 32'h76f988da;
            6'd24: k_rom = 32'h983e5152; 6'd25: k_rom = 32'ha831c66d;
            6'd26: k_rom = 32'hb00327c8; 6'd27: k_rom = 32'hbf597fc7;
            6'd28: k_rom = 32'hc6e00bf3; 6'd29: k_rom = 32'hd5a79147;
            6'd30: k_rom = 32'h06ca6351; 6'd31: k_rom = 32'h14292967;
            6'd32: k_rom = 32'h27b70a85; 6'd33: k_rom = 32'h2e1b2138;
            6'd34: k_rom = 32'h4d2c6dfc; 6'd35: k_rom = 32'h53380d13;
            6'd36: k_rom = 32'h650a7354; 6'd37: k_rom = 32'h766a0abb;
            6'd38: k_rom = 32'h81c2c92e; 6'd39: k_rom = 32'h92722c85;
            6'd40: k_rom = 32'ha2bfe8a1; 6'd41: k_rom = 32'ha81a664b;
            6'd42: k_rom = 32'hc24b8b70; 6'd43: k_rom = 32'hc76c51a3;
            6'd44: k_rom = 32'hd192e819; 6'd45: k_rom = 32'hd6990624;
            6'd46: k_rom = 32'hf40e3585; 6'd47: k_rom = 32'h106aa070;
            6'd48: k_rom = 32'h19a4c116; 6'd49: k_rom = 32'h1e376c08;
            6'd50: k_rom = 32'h2748774c; 6'd51: k_rom = 32'h34b0bcb5;
            6'd52: k_rom = 32'h391c0cb3; 6'd53: k_rom = 32'h4ed8aa4a;
            6'd54: k_rom = 32'h5b9cca4f; 6'd55: k_rom = 32'h682e6ff3;
            6'd56: k_rom = 32'h748f82ee; 6'd57: k_rom = 32'h78a5636f;
            6'd58: k_rom = 32'h84c87814; 6'd59: k_rom = 32'h8cc70208;
            6'd60: k_rom = 32'h90befffa; 6'd61: k_rom = 32'ha4506ceb;
            6'd62: k_rom = 32'hbef9a3f7; default: k_rom = 32'hc67178f2;
        endcase
    endfunction

    function [31:0] rotr(input [31:0] x, input integer n);
        rotr = (x >> n) | (x << (32 - n));
    endfunction

    function [31:0] bsig0(input [31:0] x); bsig0 = rotr(x, 2)  ^ rotr(x, 13) ^ rotr(x, 22); endfunction
    function [31:0] bsig1(input [31:0] x); bsig1 = rotr(x, 6)  ^ rotr(x, 11) ^ rotr(x, 25); endfunction
    function [31:0] ssig0(input [31:0] x); ssig0 = rotr(x, 7)  ^ rotr(x, 18) ^ (x >> 3);   endfunction
    function [31:0] ssig1(input [31:0] x); ssig1 = rotr(x, 17) ^ rotr(x, 19) ^ (x >> 10);  endfunction

    localparam S_IDLE = 2'd0, S_ROUND = 2'd1, S_FINAL = 2'd2;

    reg [1:0]   state;
    reg [5:0]   t;
    reg [255:0] h_in;                       // chaining value for the final add
    reg [31:0]  a, b, c, d, e, f, g, h;
    reg [511:0] w;                          // w[511:480] = W[t] ... w[31:0] = W[t+15]
    reg [31:0]  hkw;                        // h + K[t] + W[t]

    wire [31:0] w0  = w[511:480];
    wire [31:0] w1  = w[479:448];
    wire [31:0] w9  = w[223:192];
    wire [31:0] w14 = w[63:32];
    wire [31:0] w_next = ssig1(w14) + w9 + ssig0(w1) + w0;

    wire [31:0] ch  = (e & f) ^ (~e & g);
    wire [31:0] maj = (a & b) ^ (a & c) ^ (b & c);
    wire [31:0] t1  = hkw + bsig1(e) + ch;
    wire [31:0] t2  = bsig0(a) + maj;

    wire [255:0] init = use_iv ? IV : digest;

    always @(posedge clk) begin
        done <= 1'b0;
        if (rst) begin
            state <= S_IDLE;
            busy  <= 1'b0;
            t     <= 6'd0;
        end else if (start) begin
            h_in  <= init;
            {a, b, c, d, e, f, g, h} <= init;
            w     <= block;
            hkw   <= init[31:0] + k_rom(6'd0) + block[511:480];
            t     <= 6'd0;
            busy  <= 1'b1;
            state <= S_ROUND;
        end else begin
            case (state)
                S_ROUND: begin
                    h <= g;
                    g <= f;
                    f <= e;
                    e <= d + t1;
                    d <= c;
                    c <= b;
                    b <= a;
                    a <= t1 + t2;
                    w   <= {w[479:0], w_next};
                    hkw <= g + k_rom(t + 6'd1) + w1;
                    t   <= t + 6'd1;
                    if (t == 6'd63)
                        state <= S_FINAL;
                end
                S_FINAL: begin
                    digest <= {h_in[255:224] + a, h_in[223:192] + b,
                               h_in[191:160] + c, h_in[159:128] + d,
                               h_in[127:96]  + e, h_in[95:64]   + f,
                               h_in[63:32]   + g, h_in[31:0]    + h};
                    done  <= 1'b1;
                    busy  <= 1'b0;
                    state <= S_IDLE;
                end
                default: ;
            endcase
        end
    end

endmodule
