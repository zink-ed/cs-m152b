// tb_engine.v - checks pow_engine against powlib.reference_search.
`timescale 1ns/1ps

module tb_engine;
    parameter NUM_CORES = 4;
    localparam W = 408 + 8 + 32 + 32 + 8 + 8 + 32 + 64;   // 592 bits

    reg clk = 0;
    always #5 clk = ~clk;

    reg          rst = 1, start = 0, abort = 0;
    reg  [407:0] challenge;
    reg  [7:0]   difficulty, active;
    reg  [31:0]  nstart, nend;
    wire         busy, done;
    wire [2:0]   status;
    wire [31:0]  result_nonce;
    wire [63:0]  hash_count, cycle_count;
    wire [7:0]   batch_hashes;
    wire [NUM_CORES-1:0] core_busy;

    pow_engine #(.NUM_CORES(NUM_CORES)) dut (
        .clk(clk), .rst(rst), .start(start), .abort(abort),
        .challenge(challenge), .difficulty(difficulty),
        .nonce_start(nstart), .nonce_end(nend), .active_cores(active),
        .busy(busy), .status(status), .done(done), .result_nonce(result_nonce),
        .hash_count(hash_count), .cycle_count(cycle_count),
        .batch_hashes(batch_hashes), .core_busy(core_busy));

    reg [W-1:0] job [0:63];
    integer i, n, errors;
    reg [7:0]  exp_status;
    reg [31:0] exp_nonce;
    reg [63:0] exp_hashes, batch_sum;

    always @(posedge clk) if (rst || start) batch_sum <= 0; else batch_sum <= batch_sum + batch_hashes;

    task run_job(input integer k);
        begin
            {challenge, difficulty, nstart, nend, active, exp_status, exp_nonce, exp_hashes} = job[k];
            @(posedge clk); start <= 1; @(posedge clk); start <= 0;
            while (!done) @(posedge clk);
            // engine status: 2 found, 3 exhausted; powlib: 1 found, 2 exhausted
            if (status != exp_status + 1 || hash_count != exp_hashes ||
                (exp_status == 1 && result_nonce != exp_nonce) ||
                batch_sum + batch_hashes != hash_count) begin
                errors = errors + 1;
                $display("FAIL job %0d: status %0d nonce %h hashes %0d (expected %0d %h %0d)",
                         k, status, result_nonce, hash_count, exp_status + 1, exp_nonce, exp_hashes);
            end else
                $display("ok   job %0d: diff %0d active %0d -> status %0d nonce %h, %0d hashes, %0d cycles (%0d cycles/hash/core)",
                         k, difficulty, active, status, result_nonce, hash_count, cycle_count,
                         hash_count ? cycle_count * ((active == 0 || active > NUM_CORES) ? NUM_CORES : active) / hash_count : 0);
        end
    endtask

    initial begin
        for (i = 0; i < 64; i = i + 1) job[i] = {W{1'bx}};
        $readmemh("engine_vectors.hex", job);
        n = 0;
        while (n < 64 && job[n][0] !== 1'bx) n = n + 1;
        errors = 0;
        repeat (3) @(posedge clk); rst <= 0;

        for (i = 0; i < n; i = i + 1) run_job(i);

        // Abort mid-job, then immediately run job 1 again: result must be unaffected.
        {challenge, difficulty, nstart, nend, active, exp_status, exp_nonce, exp_hashes} = job[1];
        difficulty = 40;
        @(posedge clk); start <= 1; @(posedge clk); start <= 0;
        repeat (100) @(posedge clk);
        abort <= 1; @(posedge clk); abort <= 0;
        @(posedge clk);
        if (status != 3'd4 || busy) begin errors = errors + 1; $display("FAIL abort"); end
        else $display("ok   abort");
        repeat (60) @(posedge clk);   // restart while old cores are about to finish
        run_job(1);

        if (errors == 0) $display("PASS: %0d jobs + abort/restart", n);
        else             $display("FAILED: %0d errors", errors);
        $finish;
    end

    initial begin #200_000_000; $display("FAILED: timeout"); $finish; end
endmodule
