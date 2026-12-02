// clock_gen.v - system clock from the Basys 3 100 MHz oscillator.
// OUT_MHZ = 100 passes the input straight through (and is all simulation uses).
// Any other value instantiates an MMCM: VCO = 1000 MHz, output = 1000 / (1000 / OUT_MHZ),
// so OUT_MHZ should divide 1000 into a multiple of 0.125 (e.g. 50, 80, 125).

module clock_gen #(
    parameter OUT_MHZ = 100
) (
    input  wire clk_in,
    output wire clk_out,
    output wire locked
);
    generate
        if (OUT_MHZ == 100) begin : g_pass
            assign clk_out = clk_in;
            assign locked  = 1'b1;
        end else begin : g_mmcm
            wire fb, clk_mmcm;
            MMCME2_BASE #(
                .CLKIN1_PERIOD(10.0),
                .DIVCLK_DIVIDE(1),
                .CLKFBOUT_MULT_F(10.0),
                .CLKOUT0_DIVIDE_F(1000.0 / OUT_MHZ)
            ) u_mmcm (
                .CLKIN1(clk_in), .CLKFBIN(fb), .CLKFBOUT(fb), .CLKFBOUTB(),
                .CLKOUT0(clk_mmcm), .CLKOUT0B(), .CLKOUT1(), .CLKOUT1B(),
                .CLKOUT2(), .CLKOUT2B(), .CLKOUT3(), .CLKOUT3B(),
                .CLKOUT4(), .CLKOUT5(), .CLKOUT6(),
                .LOCKED(locked), .RST(1'b0), .PWRDWN(1'b0)
            );
            BUFG u_bufg (.I(clk_mmcm), .O(clk_out));
        end
    endgenerate
endmodule
