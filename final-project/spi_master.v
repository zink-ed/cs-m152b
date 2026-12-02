// spi_master.v - byte-wide SPI master, mode 3 (CPOL=1, CPHA=1) as the
// MRF24WG expects: SCK idles high, MOSI changes on the falling edge, MISO is
// sampled on the rising edge. Chip select is a GPIO driven by firmware.
//
// SCK frequency = clk / (2 * (clkdiv + 1)); clkdiv = 4 gives 10 MHz at 100 MHz.
// clkdiv must be >= 2. MISO passes through a 2-flop synchronizer, so each
// sample is taken 2 clocks after the rising edge, which recovers the pin value
// at the edge itself.

module spi_master (
    input  wire       clk,
    input  wire       rst,
    input  wire [7:0] clkdiv,
    input  wire [7:0] tx,
    input  wire       go,           // start a byte (ignored while busy)
    output reg  [7:0] rx,
    output wire       busy,
    output reg        sck,
    output wire       mosi,
    input  wire       miso
);
    reg [7:0] shift_out, shift_in;
    reg [4:0] edges;                // 16 SCK edges per byte
    reg [7:0] cnt;
    reg       active;
    reg [1:0] samp;                 // sample strobe delay line
    reg [3:0] nsamp;                // samples taken

    assign busy = active;
    assign mosi = shift_out[7];

    reg [1:0] miso_s;
    always @(posedge clk) miso_s <= {miso_s[0], miso};

    always @(posedge clk) begin
        samp <= {samp[0], 1'b0};
        if (rst) begin
            active    <= 1'b0;
            sck       <= 1'b1;
            shift_out <= 8'hFF;
            samp      <= 2'b00;
        end else if (!active) begin
            sck <= 1'b1;
            if (go) begin
                active    <= 1'b1;
                shift_out <= tx;
                edges     <= 5'd0;
                nsamp     <= 4'd0;
                cnt       <= clkdiv;
            end
        end else begin
            if (samp[1]) begin
                shift_in <= {shift_in[6:0], miso_s[1]};
                nsamp    <= nsamp + 1'b1;
                if (nsamp == 4'd7) begin
                    rx     <= {shift_in[6:0], miso_s[1]};
                    active <= 1'b0;
                end
            end
            if (edges != 5'd16) begin
                if (cnt != 0) begin
                    cnt <= cnt - 1'b1;
                end else begin
                    cnt   <= clkdiv;
                    sck   <= ~sck;
                    edges <= edges + 1'b1;
                    if (sck) begin
                        // falling edge; the first one keeps bit 7, later ones shift
                        if (edges != 5'd0) shift_out <= {shift_out[6:0], 1'b1};
                    end else
                        samp[0] <= 1'b1;        // rising edge: sample in 2 clocks
                end
            end
        end
    end
endmodule
