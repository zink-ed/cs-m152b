// tb_board_io.v - rate meter and BCD conversion.
`timescale 1ns/1ps
module tb_board_io;
    reg clk = 0; always #5 clk = ~clk;
    reg rst = 1;
    reg [7:0] hashes = 0;
    wire [13:0] rate;
    reg  [13:0] bin;
    wire [15:0] bcd;
    integer i, errors = 0;

    // 1 "second" = 1000 clocks; 8 hashes every cycle -> 8000 per second -> 0.80 MH/s... in 10 kH/s units = 0
    // use 250 hashes per cycle -> 250000 per second -> 25 ticks
    rate_meter #(.CLK_HZ(1000)) u_rate (.clk(clk), .rst(rst), .hashes(hashes), .rate(rate));
    bin2bcd14 u_bcd (.bin(bin), .bcd(bcd));

    initial begin
        for (i = 0; i < 10000; i = i + 1) begin
            bin = i; #1;
            if (bcd !== {4'(i / 1000), 4'((i / 100) % 10), 4'((i / 10) % 10), 4'(i % 10)}) begin
                errors = errors + 1;
                if (errors < 5) $display("FAIL bcd %0d -> %h", i, bcd);
            end
        end
        repeat (2) @(posedge clk); rst <= 0; hashes <= 250;
        repeat (3100) @(posedge clk);
        if (rate != 25) begin errors = errors + 1; $display("FAIL rate %0d (expected 25)", rate); end
        if (errors == 0) $display("PASS: bin2bcd 0..9999 and rate meter");
        else $display("FAILED: %0d errors", errors);
        $finish;
    end
endmodule
