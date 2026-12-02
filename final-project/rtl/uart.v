// uart.v - 8N1 UART receiver and transmitter.
// CLKS_PER_BIT = clock frequency / baud rate (868 for 100 MHz / 115200).

module uart_rx #(
    parameter CLKS_PER_BIT = 868
) (
    input  wire       clk,
    input  wire       rst,
    input  wire       rx,
    output reg  [7:0] data,
    output reg        valid,        // one-cycle pulse
    output reg        frame_err     // one-cycle pulse: stop bit was 0
);
    localparam CW = $clog2(CLKS_PER_BIT + 1);

    reg [2:0] sync = 3'b111;        // metastability filter, idle high
    always @(posedge clk) sync <= {sync[1:0], rx};
    wire rxs = sync[2];

    localparam IDLE = 2'd0, START = 2'd1, DATA = 2'd2, STOP = 2'd3;
    reg [1:0]    state;
    reg [CW-1:0] cnt;
    reg [2:0]    bitn;
    reg [7:0]    shift;

    always @(posedge clk) begin
        valid     <= 1'b0;
        frame_err <= 1'b0;
        if (rst) begin
            state <= IDLE;
        end else begin
            case (state)
                IDLE: if (!rxs) begin
                    state <= START;
                    cnt   <= CLKS_PER_BIT / 2;
                end
                START: if (cnt == 0) begin
                    if (!rxs) begin                 // still low at mid-bit
                        state <= DATA;
                        cnt   <= CLKS_PER_BIT - 1;
                        bitn  <= 3'd0;
                    end else
                        state <= IDLE;              // glitch
                end else cnt <= cnt - 1'b1;
                DATA: if (cnt == 0) begin
                    shift <= {rxs, shift[7:1]};     // LSB first
                    cnt   <= CLKS_PER_BIT - 1;
                    if (bitn == 3'd7) state <= STOP;
                    bitn  <= bitn + 1'b1;
                end else cnt <= cnt - 1'b1;
                STOP: if (cnt == 0) begin
                    if (rxs) begin
                        data  <= shift;
                        valid <= 1'b1;
                    end else
                        frame_err <= 1'b1;
                    state <= IDLE;
                end else cnt <= cnt - 1'b1;
            endcase
        end
    end
endmodule


module uart_tx #(
    parameter CLKS_PER_BIT = 868
) (
    input  wire       clk,
    input  wire       rst,
    input  wire [7:0] data,
    input  wire       send,         // accepted when ready
    output wire       ready,
    output reg        tx
);
    localparam CW = $clog2(CLKS_PER_BIT + 1);

    reg [9:0]    shift;             // {stop, data, start}
    reg [3:0]    bits_left;
    reg [CW-1:0] cnt;

    assign ready = (bits_left == 0);

    always @(posedge clk) begin
        if (rst) begin
            tx        <= 1'b1;
            bits_left <= 4'd0;
        end else if (ready) begin
            if (send) begin
                shift     <= {1'b1, data, 1'b0};
                bits_left <= 4'd11;         // 10 bits + one step so the stop bit lasts a full bit time
                cnt       <= 0;
            end
        end else if (cnt == 0) begin
            tx        <= shift[0];
            shift     <= {1'b1, shift[9:1]};
            bits_left <= bits_left - 1'b1;
            cnt       <= CLKS_PER_BIT - 1;
        end else
            cnt <= cnt - 1'b1;
    end
endmodule
