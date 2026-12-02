// soc.v - PicoRV32 system for the Wi-Fi build.
//
// Memory map
//   0x0000_0000  RAM (MEM_BYTES, initialised from firmware.hex)
//   0x8000_0000  UART      +0 DATA (w: send byte, r: pop rx byte)  +4 STATUS (bit0 rx avail, bit1 tx ready)
//   0x8000_1000  SPI/GPIO  +0 DATA (w: start byte, r: last rx byte) +4 STATUS (bit0 busy)
//                          +8 CLKDIV  +C GPIO_OUT (bit0 cs_n, bit1 reset_n, bit2 wp, bit3 hibernate)
//                          +10 GPIO_IN (bit0 int_n)
//   0x8000_2000  TIMER     +0 cycles low (latches high)  +4 cycles high  +8 milliseconds
//   0x8000_3000  BOARD     +0 CTRL (bit0 link LED, bit1 frame-ok pulse, bit2 frame-bad pulse)
//                          +4 switches
//   0x8001_0000  ENGINE    see firmware/hal.h (ENG_*)

module soc #(
    parameter NUM_CORES  = 6,
    parameter CLK_HZ     = 100_000_000,
    parameter MEM_BYTES  = 64 * 1024,
    parameter BAUD       = 115_200,
    parameter FIRMWARE   = "firmware.hex",
    parameter MS_CYCLES  = CLK_HZ / 1000      // clocks per TIMER_MS tick (smaller only in simulation)
) (
    input  wire        clk,
    input  wire        rst,

    input  wire        uart_rx,
    output wire        uart_tx,

    output wire        spi_sck,
    output wire        spi_mosi,
    input  wire        spi_miso,
    output wire [3:0]  gpio_out,
    input  wire [3:0]  gpio_in,

    input  wire [15:0] sw,
    output reg         link_up,
    output reg         frame_ok,
    output reg         frame_bad,

    // engine status for the display
    output wire [2:0]  eng_status,
    output wire [31:0] eng_result_nonce,
    output wire [7:0]  eng_batch_hashes,
    output wire [NUM_CORES-1:0] eng_core_busy,

    output wire        trap
);
    localparam MEM_WORDS = MEM_BYTES / 4;
    localparam [7:0] NC8 = NUM_CORES;

    // ---------------------------------------------------------------- CPU
    wire        mem_valid, mem_instr;
    reg         mem_ready;
    wire [31:0] mem_addr, mem_wdata;
    wire [3:0]  mem_wstrb;
    reg  [31:0] mem_rdata;

    picorv32 #(
        .ENABLE_COUNTERS(1),
        .ENABLE_COUNTERS64(0),
        .ENABLE_REGS_16_31(1),
        .BARREL_SHIFTER(1),
        .COMPRESSED_ISA(1),
        .ENABLE_MUL(1),
        .ENABLE_DIV(1),
        .ENABLE_IRQ(0),
        .CATCH_MISALIGN(1),
        .CATCH_ILLINSN(1),
        .PROGADDR_RESET(32'h0000_0000),
        .STACKADDR(MEM_BYTES)
    ) u_cpu (
        .clk(clk), .resetn(!rst), .trap(trap),
        .mem_valid(mem_valid), .mem_instr(mem_instr), .mem_ready(mem_ready),
        .mem_addr(mem_addr), .mem_wdata(mem_wdata), .mem_wstrb(mem_wstrb),
        .mem_rdata(mem_rdata),
        .mem_la_read(), .mem_la_write(), .mem_la_addr(), .mem_la_wdata(), .mem_la_wstrb(),
        .pcpi_valid(), .pcpi_insn(), .pcpi_rs1(), .pcpi_rs2(),
        .pcpi_wr(1'b0), .pcpi_rd(32'd0), .pcpi_wait(1'b0), .pcpi_ready(1'b0),
        .irq(32'd0), .eoi(),
        .trace_valid(), .trace_data()
    );

    wire sel_ram   = (mem_addr[31] == 1'b0);
    wire sel_uart  = (mem_addr[31:12] == 20'h80000);
    wire sel_spi   = (mem_addr[31:12] == 20'h80001);
    wire sel_timer = (mem_addr[31:12] == 20'h80002);
    wire sel_board = (mem_addr[31:12] == 20'h80003);
    wire sel_eng   = (mem_addr[31:16] == 16'h8001);
    wire [7:0] reg_a = mem_addr[7:0];
    wire wr = mem_valid && !mem_ready && (mem_wstrb != 4'd0);
    wire rd = mem_valid && !mem_ready && (mem_wstrb == 4'd0);

    // ---------------------------------------------------------------- RAM
    reg [31:0] ram [0:MEM_WORDS-1];
    initial $readmemh(FIRMWARE, ram);
    wire [$clog2(MEM_WORDS)-1:0] ram_a = mem_addr[$clog2(MEM_BYTES)-1:2];
    reg [31:0] ram_q;
    reg        ram_pending;             // read data is in ram_q, answer next cycle
    always @(posedge clk)
        ram_pending <= !rst && mem_valid && sel_ram && !mem_ready && !ram_pending;
    always @(posedge clk) begin
        if (mem_valid && sel_ram) begin
            if (mem_wstrb[0]) ram[ram_a][7:0]   <= mem_wdata[7:0];
            if (mem_wstrb[1]) ram[ram_a][15:8]  <= mem_wdata[15:8];
            if (mem_wstrb[2]) ram[ram_a][23:16] <= mem_wdata[23:16];
            if (mem_wstrb[3]) ram[ram_a][31:24] <= mem_wdata[31:24];
            ram_q <= ram[ram_a];
        end
    end

    // ---------------------------------------------------------------- UART
    localparam CPB = CLK_HZ / BAUD;
    wire [7:0] urx_data;
    wire       urx_valid;
    wire       utx_ready;
    reg        utx_send;
    reg  [7:0] utx_data;

    uart_rx #(.CLKS_PER_BIT(CPB)) u_urx (.clk(clk), .rst(rst), .rx(uart_rx),
        .data(urx_data), .valid(urx_valid), .frame_err());
    uart_tx #(.CLKS_PER_BIT(CPB)) u_utx (.clk(clk), .rst(rst), .data(utx_data),
        .send(utx_send), .ready(utx_ready), .tx(uart_tx));

    reg [7:0] rxf [0:255];          // receive FIFO
    reg [7:0] rxf_wp, rxf_rp;
    wire      rxf_empty = (rxf_wp == rxf_rp);
    always @(posedge clk) begin
        if (rst) rxf_wp <= 0;
        else if (urx_valid && (rxf_wp + 8'd1 != rxf_rp)) begin
            rxf[rxf_wp] <= urx_data;
            rxf_wp <= rxf_wp + 1'b1;
        end
    end

    // ---------------------------------------------------------------- SPI / GPIO
    reg  [7:0] spi_div;
    reg        spi_go;
    reg  [7:0] spi_tx;
    wire [7:0] spi_rx;
    wire       spi_busy;
    reg  [3:0] gpio_o;
    assign gpio_out = gpio_o;
    reg  [3:0] gpio_s1, gpio_s2;
    always @(posedge clk) begin gpio_s1 <= gpio_in; gpio_s2 <= gpio_s1; end

    spi_master u_spi (.clk(clk), .rst(rst), .clkdiv(spi_div), .tx(spi_tx), .go(spi_go),
        .rx(spi_rx), .busy(spi_busy), .sck(spi_sck), .mosi(spi_mosi), .miso(spi_miso));

    // ---------------------------------------------------------------- timer
    reg [63:0] cycles;
    reg [31:0] cycles_hi_latch;
    reg [31:0] ms;
    reg [$clog2(MS_CYCLES)-1:0] ms_div;
    always @(posedge clk) begin
        if (rst) begin
            cycles <= 0; ms <= 0; ms_div <= 0;
        end else begin
            cycles <= cycles + 1'b1;
            if (ms_div == MS_CYCLES - 1) begin ms_div <= 0; ms <= ms + 1'b1; end
            else ms_div <= ms_div + 1'b1;
        end
    end

    // ---------------------------------------------------------------- engine registers
    reg  [31:0] chal_w [0:12];
    reg  [7:0]  e_diff, e_active;
    reg  [31:0] e_start, e_end;
    reg         e_go, e_abort, e_done_flag;
    wire        e_busy, e_done;
    wire [63:0] e_hashes, e_cycles;
    wire [407:0] challenge = {chal_w[0], chal_w[1], chal_w[2], chal_w[3], chal_w[4],
                              chal_w[5], chal_w[6], chal_w[7], chal_w[8], chal_w[9],
                              chal_w[10], chal_w[11], chal_w[12][31:8]};
    // switches override the firmware's core count when non-zero
    wire [7:0] active = (sw[3:0] != 4'd0) ? {4'd0, sw[3:0]} : e_active;
    wire [7:0] active_eff = (active == 0 || active > NUM_CORES) ? NC8 : active;

    pow_engine #(.NUM_CORES(NUM_CORES)) u_engine (
        .clk(clk), .rst(rst), .start(e_go), .abort(e_abort),
        .challenge(challenge), .difficulty(e_diff),
        .nonce_start(e_start), .nonce_end(e_end), .active_cores(active),
        .busy(e_busy), .status(eng_status), .done(e_done),
        .result_nonce(eng_result_nonce), .hash_count(e_hashes), .cycle_count(e_cycles),
        .batch_hashes(eng_batch_hashes), .core_busy(eng_core_busy));

    // ---------------------------------------------------------------- bus
    integer ci;
    always @(posedge clk) begin
        mem_ready <= 1'b0;
        utx_send  <= 1'b0;
        spi_go    <= 1'b0;
        e_go      <= 1'b0;
        e_abort   <= 1'b0;
        frame_ok  <= 1'b0;
        frame_bad <= 1'b0;
        if (e_done) e_done_flag <= 1'b1;

        if (rst) begin
            rxf_rp      <= 0;
            spi_div     <= 8'd4;
            gpio_o      <= 4'b1001;         // cs_n high, reset_n low, wp low, hibernate high
            link_up     <= 1'b0;
            e_active    <= 8'd0;
            e_done_flag <= 1'b0;
            e_diff      <= 8'd0;
            e_start     <= 32'd0;
            e_end       <= 32'hFFFF_FFFF;
            for (ci = 0; ci < 13; ci = ci + 1) chal_w[ci] <= 32'd0;
        end else if (mem_valid && !mem_ready) begin
            mem_ready <= 1'b1;
            mem_rdata <= 32'd0;
            if (sel_ram) begin
                mem_ready <= 1'b0;          // RAM answers on the next cycle (see below)
            end else if (sel_uart) begin
                case (reg_a)
                    8'h00: if (wr) begin
                               utx_data <= mem_wdata[7:0];
                               utx_send <= 1'b1;
                           end else begin
                               mem_rdata <= {24'd0, rxf[rxf_rp]};
                               if (!rxf_empty) rxf_rp <= rxf_rp + 1'b1;
                           end
                    8'h04: mem_rdata <= {30'd0, utx_ready && !utx_send, !rxf_empty};
                    default: ;
                endcase
            end else if (sel_spi) begin
                case (reg_a)
                    8'h00: if (wr) begin spi_tx <= mem_wdata[7:0]; spi_go <= 1'b1; end
                           else mem_rdata <= {24'd0, spi_rx};
                    8'h04: mem_rdata <= {31'd0, spi_busy || spi_go};
                    8'h08: if (wr) spi_div <= mem_wdata[7:0]; else mem_rdata <= {24'd0, spi_div};
                    8'h0C: if (wr) gpio_o <= mem_wdata[3:0]; else mem_rdata <= {28'd0, gpio_o};
                    8'h10: mem_rdata <= {28'd0, gpio_s2};
                    default: ;
                endcase
            end else if (sel_timer) begin
                case (reg_a)
                    8'h00: begin mem_rdata <= cycles[31:0]; cycles_hi_latch <= cycles[63:32]; end
                    8'h04: mem_rdata <= cycles_hi_latch;
                    8'h08: mem_rdata <= ms;
                    default: ;
                endcase
            end else if (sel_board) begin
                case (reg_a)
                    8'h00: if (wr) begin
                               link_up   <= mem_wdata[0];
                               frame_ok  <= mem_wdata[1];
                               frame_bad <= mem_wdata[2];
                           end else mem_rdata <= {31'd0, link_up};
                    8'h04: mem_rdata <= {16'd0, sw};
                    default: ;
                endcase
            end else if (sel_eng) begin
                if (wr) begin
                    case (reg_a)
                        8'h00: begin e_go <= mem_wdata[0]; e_abort <= mem_wdata[1]; end
                        8'h08: e_diff   <= mem_wdata[7:0];
                        8'h0C: e_start  <= mem_wdata;
                        8'h10: e_end    <= mem_wdata;
                        8'h14: e_active <= mem_wdata[7:0];
                        8'h34: if (mem_wdata[0]) e_done_flag <= 1'b0;
                        default: if (reg_a >= 8'h40 && reg_a < 8'h74) chal_w[(reg_a - 8'h40) >> 2] <= mem_wdata;
                    endcase
                    if (reg_a == 8'h00 && mem_wdata[0]) e_done_flag <= 1'b0;
                end else begin
                    case (reg_a)
                        8'h04: mem_rdata <= {28'd0, e_busy, eng_status};
                        8'h08: mem_rdata <= {24'd0, e_diff};
                        8'h0C: mem_rdata <= e_start;
                        8'h10: mem_rdata <= e_end;
                        8'h14: mem_rdata <= {24'd0, e_active};
                        8'h18: mem_rdata <= eng_result_nonce;
                        8'h1C: mem_rdata <= e_hashes[31:0];
                        8'h20: mem_rdata <= e_hashes[63:32];
                        8'h24: mem_rdata <= e_cycles[31:0];
                        8'h28: mem_rdata <= e_cycles[63:32];
                        8'h2C: mem_rdata <= NUM_CORES;
                        8'h30: mem_rdata <= {24'd0, active_eff};
                        8'h34: mem_rdata <= {31'd0, e_done_flag};
                        8'h38: mem_rdata <= CLK_HZ;
                        default: ;
                    endcase
                end
            end
        end
        // RAM read data, one cycle after the request
        if (ram_pending) begin
            mem_ready <= 1'b1;
            mem_rdata <= ram_q;
        end
    end

endmodule
