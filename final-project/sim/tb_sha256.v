// tb_sha256.v - self-checking testbench for sha256_core.
// Reads sha_vectors.hex (see gen_sha_vectors.py): FIPS 180-4 examples,
// edge-length messages and random multi-block messages.
`timescale 1ns/1ps

module tb_sha256;
    localparam MAXV = 1024;

    reg clk = 0;
    always #5 clk = ~clk;

    reg          rst = 1;
    reg          start = 0;
    reg          use_iv = 1;
    reg  [511:0] block = 0;
    wire         busy, done;
    wire [255:0] digest;

    sha256_core dut (.clk(clk), .rst(rst), .start(start), .use_iv(use_iv),
                     .block(block), .busy(busy), .done(done), .digest(digest));

    reg [771:0] vec [0:MAXV-1];
    integer i, n, errors, latency;

    initial begin
        for (i = 0; i < MAXV; i = i + 1) vec[i] = {772{1'bx}};
        $readmemh("sha_vectors.hex", vec);
        n = 0;
        while (n < MAXV && vec[n][771:768] !== 4'bxxxx) n = n + 1;

        errors = 0;
        repeat (3) @(posedge clk);
        rst <= 0;
        @(posedge clk);

        for (i = 0; i < n; i = i + 1) begin
            use_iv <= vec[i][768];
            block  <= vec[i][767:256];
            start  <= 1'b1;
            @(posedge clk);
            start  <= 1'b0;
            latency = 1;
            while (!done) begin @(posedge clk); latency = latency + 1; end
            if (digest !== vec[i][255:0]) begin
                errors = errors + 1;
                $display("FAIL block %0d: got %h expected %h", i, digest, vec[i][255:0]);
            end
            if (i == 0) $display("latency: done %0d cycles after start", latency);
        end

        // Restart in the middle of a hash must give the right answer.
        use_iv <= 1'b1; block <= vec[0][767:256]; start <= 1'b1;
        @(posedge clk); start <= 1'b0;
        repeat (20) @(posedge clk);
        start <= 1'b1; @(posedge clk); start <= 1'b0;
        while (!done) @(posedge clk);
        if (digest !== vec[0][255:0]) begin
            errors = errors + 1;
            $display("FAIL restart-while-busy");
        end

        if (errors == 0) $display("PASS: %0d blocks match", n);
        else             $display("FAILED: %0d of %0d blocks", errors, n);
        $finish;
    end
endmodule
