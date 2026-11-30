// ============================================================================
// tb_rigel: simulation testbench for the Rigel-1 chip.
//
// Plusargs:
//   +hex=<file>        program image (64-bit words, from tools/elf2hex.py)
//   +max_cycles=<n>    timeout (default 5,000,000)
//   +mem_lat=<n>       DRAM latency in cycles (default 40)
//   +sig=<file>        write SIGNATURE port values to <file>
//   +trace             print every retired instruction (R hart pc instr rd value)
//   +progress=<n>      print a progress line every <n> cycles
//   +stats             print per-hart instruction counts at the end
// Compile-time configuration via -D: NCORE NSLICE L1I_SETS L1I_WAYS L1D_SETS
// L1D_WAYS L2_SETS L2_WAYS L3_SETS L3_WAYS
// ============================================================================
`timescale 1ns/1ps
`ifndef NCORE
 `define NCORE 24
`endif
`ifndef NSLICE
 `define NSLICE 4
`endif
`ifndef L1I_SETS
 `define L1I_SETS 32
`endif
`ifndef L1I_WAYS
 `define L1I_WAYS 2
`endif
`ifndef L1D_SETS
 `define L1D_SETS 32
`endif
`ifndef L1D_WAYS
 `define L1D_WAYS 2
`endif
`ifndef L2_SETS
 `define L2_SETS 64
`endif
`ifndef L2_WAYS
 `define L2_WAYS 4
`endif
`ifndef L3_SETS
 `define L3_SETS 128
`endif
`ifndef L3_WAYS
 `define L3_WAYS 4
`endif

module tb_rigel;
    localparam NCORE      = `NCORE;
    localparam NSLICE     = `NSLICE;
    localparam NHART      = 2 * NCORE;
    localparam SW         = (NSLICE > 1) ? $clog2(NSLICE) : 1;
    localparam DRAM_WORDS = (1 << 21);                // 16 MiB of DRAM

    reg clk = 1'b0;
    reg rst = 1'b1;
    always #5 clk = ~clk;

    reg [63:0] cycle = 64'd0;
    always @(posedge clk) cycle <= cycle + 64'd1;

    // ------------------------------------------------------------------
    // DUT
    // ------------------------------------------------------------------
    wire                 mem_req_valid, mem_req_we;
    wire                 mem_req_ready;
    wire [33:0]          mem_req_line;
    wire [511:0]         mem_req_wdata;
    wire [SW-1:0]        mem_req_id;
    reg                  mem_resp_valid;
    reg  [SW-1:0]        mem_resp_id;
    reg  [511:0]         mem_resp_data;
    wire                 con_valid, exit_valid, sig_valid;
    wire [7:0]           con_data;
    wire [63:0]          exit_code, sig_data;
    wire [NCORE*128-1:0] dbg_instret;
    wire [NCORE*12-1:0]  dbg_wait;

    rigel_soc #(
        .NCORE(NCORE), .NSLICE(NSLICE),
        .L1I_SETS(`L1I_SETS), .L1I_WAYS(`L1I_WAYS),
        .L1D_SETS(`L1D_SETS), .L1D_WAYS(`L1D_WAYS),
        .L2_SETS(`L2_SETS),   .L2_WAYS(`L2_WAYS),
        .L3_SETS(`L3_SETS),   .L3_WAYS(`L3_WAYS)
    ) dut (
        .clk(clk), .rst(rst),
        .mem_req_valid(mem_req_valid), .mem_req_ready(mem_req_ready),
        .mem_req_we(mem_req_we), .mem_req_line(mem_req_line),
        .mem_req_wdata(mem_req_wdata), .mem_req_id(mem_req_id),
        .mem_resp_valid(mem_resp_valid), .mem_resp_id(mem_resp_id),
        .mem_resp_data(mem_resp_data),
        .con_valid(con_valid), .con_data(con_data), .con_ready(1'b1),
        .exit_valid(exit_valid), .exit_code(exit_code),
        .sig_valid(sig_valid), .sig_data(sig_data),
        .dbg_instret(dbg_instret), .dbg_wait(dbg_wait)
    );

    // ------------------------------------------------------------------
    // DRAM model: fixed latency, in-order, pipelined
    // ------------------------------------------------------------------
    reg [63:0]  dram [0:DRAM_WORDS-1];
    reg [SW-1:0] q_id   [0:63];
    reg [33:0]   q_line [0:63];
    reg [63:0]   q_due  [0:63];
    reg [5:0]    q_head, q_tail;
    reg [6:0]    q_cnt;
    integer      mem_lat;

    assign mem_req_ready = (q_cnt < 7'd56);

    function integer widx;
        input [33:0] line;
        reg   [39:0] a;
        begin
            a    = {line, 6'd0} - 40'h00_8000_0000;
            widx = (a >> 3) & (DRAM_WORDS - 1);
        end
    endfunction

    always @(posedge clk) begin : memmodel
        integer i, base;
        reg push, pop;
        mem_resp_valid <= 1'b0;
        if (rst) begin
            q_head <= 6'd0; q_tail <= 6'd0; q_cnt <= 7'd0;
        end else begin
            pop  = (q_cnt != 7'd0) && (q_due[q_head] <= cycle);
            push = mem_req_valid && mem_req_ready && !mem_req_we;
            if (pop) begin
                base = widx(q_line[q_head]);
                for (i = 0; i < 8; i = i + 1)
                    mem_resp_data[i*64 +: 64] <= dram[base + i];
                mem_resp_id    <= q_id[q_head];
                mem_resp_valid <= 1'b1;
                q_head         <= q_head + 6'd1;
            end
            if (mem_req_valid && mem_req_ready && mem_req_we) begin
                base = widx(mem_req_line);
                for (i = 0; i < 8; i = i + 1)
                    dram[base + i] <= mem_req_wdata[i*64 +: 64];
            end
            if (push) begin
                q_id[q_tail]   <= mem_req_id;
                q_line[q_tail] <= mem_req_line;
                q_due[q_tail]  <= cycle + mem_lat;
                q_tail         <= q_tail + 6'd1;
            end
            q_cnt <= q_cnt + (push ? 7'd1 : 7'd0) - (pop ? 7'd1 : 7'd0);
        end
    end

    // ------------------------------------------------------------------
    // console, exit, signature, timeout
    // ------------------------------------------------------------------
    reg [8*512-1:0] hexfile, sigfile;
    integer  sig_fd;
    integer  max_cycles, progress;
    reg      exit_seen = 1'b0;
    reg [63:0] exit_val, exit_cycle;
    reg      do_stats;

    function [63:0] total_instret;
        input dummy;
        integer h;
        begin
            total_instret = 64'd0;
            for (h = 0; h < NHART; h = h + 1)
                total_instret = total_instret + dbg_instret[h*64 +: 64];
        end
    endfunction

    task report;
        integer h;
        reg [63:0] ti;
        begin
            ti = total_instret(1'b0);
            $display("");
            $display("==================== Rigel-1 simulation ====================");
            $display(" cores / threads : %0d / %0d", NCORE, NHART);
            $display(" cycles          : %0d", cycle);
            $display(" instructions    : %0d", ti);
            $display(" chip IPC        : %0d.%03d", ti / cycle, ((ti * 1000) / cycle) % 1000);
            if (do_stats)
                for (h = 0; h < NHART; h = h + 1)
                    $display("   hart %2d (core %2d thread %0d): %0d instructions",
                             h, h / 2, h % 2, dbg_instret[h*64 +: 64]);
        end
    endtask

    initial begin : init
        integer i;
        if (!$value$plusargs("max_cycles=%d", max_cycles)) max_cycles = 5000000;
        if (!$value$plusargs("mem_lat=%d", mem_lat))       mem_lat    = 40;
        if (!$value$plusargs("progress=%d", progress))     progress   = 0;
        do_stats = $test$plusargs("stats");
        sig_fd = 0;
        if ($value$plusargs("sig=%s", sigfile)) sig_fd = $fopen(sigfile, "w");
        for (i = 0; i < DRAM_WORDS; i = i + 1) dram[i] = 64'd0;
        if ($value$plusargs("hex=%s", hexfile)) $readmemh(hexfile, dram);
        else begin
            $display("ERROR: missing +hex=<program.hex>");
            $finish;
        end
        repeat (8) @(posedge clk);
        rst <= 1'b0;
    end

    always @(posedge clk) begin
        if (!rst) begin
            if (con_valid) begin
                $write("%c", con_data);
                if (con_data == 8'h0A) $fflush;
            end
            if (sig_valid && sig_fd != 0) $fdisplay(sig_fd, "%016h", sig_data);
            if (exit_valid && !exit_seen) begin
                exit_seen  <= 1'b1;
                exit_val   <= exit_code;
                exit_cycle <= cycle;
            end
            if (exit_seen && (cycle == exit_cycle + 64'd64)) begin
                report();
                if (exit_val == 64'd0) $display(" RESULT          : PASS");
                else                   $display(" RESULT          : FAIL (exit code %0d)", exit_val);
                $display("=============================================================");
                if (sig_fd != 0) $fclose(sig_fd);
                $finish;
            end
            if ((progress != 0) && ((cycle % progress) == 0))
                $display("[progress] cycle %0d, instructions %0d", cycle, total_instret(1'b0));
            if (cycle >= max_cycles) begin : tmo
                integer h;
                report();
                $display(" RESULT          : TIMEOUT after %0d cycles", cycle);
                for (h = 0; h < NCORE; h = h + 1)
                    $display("   core %2d wait bits [irq mdu sbem sbsp resp imiss] t1/t0 = %b",
                             h, dbg_wait[h*12 +: 12]);
                $display("=============================================================");
                $finish;
            end
        end
    end
endmodule
