// ============================================================================
// rigel_l1i: per-core L1 instruction cache (set associative, 64-byte lines).
//
// Arrays are read synchronously: the PC presented on lk_pc in cycle N is
// looked up and the hit/instruction result is available in cycle N+1 (the
// F stage). Each thread owns one miss register (I-MSHR), so both threads can
// have an instruction miss in flight at the same time.
// FENCE.I flushes the whole cache.
// ============================================================================
module rigel_l1i #(
    parameter SETS = 32,
    parameter WAYS = 2
) (
    input  wire          clk,
    input  wire          rst,
    // lookup (issue cycle) and result (next cycle)
    input  wire [63:0]   lk_pc,
    output reg           f_hit,
    output reg  [31:0]   f_instr,
    // miss allocation from the F stage
    input  wire          miss_valid,
    input  wire          miss_tid,
    input  wire [63:0]   miss_pc,
    // miss requests towards the core memory arbiter
    output wire [1:0]    mreq_valid,
    output wire [67:0]   mreq_line,      // {line of T1, line of T0}
    input  wire [1:0]    mreq_sent,
    // line fill from the L2
    input  wire          fill_valid,
    input  wire          fill_tid,
    input  wire [511:0]  fill_data,
    // FENCE.I
    input  wire          flush,
    output wire          ready,          // reset sweep finished
    output reg  [63:0]   stat_miss
);
    localparam SET_W = $clog2(SETS);
    localparam TAG_W = 34 - SET_W;
    localparam WAY_W = (WAYS > 1) ? $clog2(WAYS) : 1;
    localparam N     = SETS * WAYS;

    reg              v   [0:N-1];
    reg [TAG_W-1:0]  tg  [0:N-1];
    reg [31:0]       dat [0:N*16-1];     // 16 instruction words per line
    reg [WAY_W-1:0]  rr  [0:SETS-1];

    // ------------------------------------------------------------------
    // lookup snapshot
    // ------------------------------------------------------------------
    wire [33:0]      lk_line = lk_pc[39:6];
    wire [SET_W-1:0] lk_set  = lk_line[SET_W-1:0];

    reg              s_v  [0:WAYS-1];
    reg [TAG_W-1:0]  s_tg [0:WAYS-1];
    reg [31:0]       s_w  [0:WAYS-1];
    reg [TAG_W-1:0]  s_tag;

    always @(posedge clk) begin : snap
        integer w;
        for (w = 0; w < WAYS; w = w + 1) begin
            s_v[w]  <= v[lk_set*WAYS + w];
            s_tg[w] <= tg[lk_set*WAYS + w];
            s_w[w]  <= dat[(lk_set*WAYS + w)*16 + lk_pc[5:2]];
        end
        s_tag <= lk_line[33:SET_W];
    end

    always @(*) begin : hitchk
        integer w;
        f_hit   = 1'b0;
        f_instr = 32'h0000_0013;
        for (w = 0; w < WAYS; w = w + 1)
            if (s_v[w] && (s_tg[w] == s_tag)) begin
                f_hit   = 1'b1;
                f_instr = s_w[w];
            end
    end

    // ------------------------------------------------------------------
    // per-thread miss registers
    // ------------------------------------------------------------------
    reg [1:0]  im_v, im_sent;
    reg [33:0] im_line0, im_line1;

    assign mreq_valid = im_v & ~im_sent;
    assign mreq_line  = {im_line1, im_line0};

    wire [33:0]      fl_line = fill_tid ? im_line1 : im_line0;
    wire [SET_W-1:0] fl_set  = fl_line[SET_W-1:0];
    wire [TAG_W-1:0] fl_tag  = fl_line[33:SET_W];

    // reset / FENCE.I sweep: clears one set per cycle (SETS is a power of 2)
    reg [SET_W:0] sweep;
    assign ready = sweep[SET_W];

    always @(posedge clk) begin : upd
        integer     i, w;
        reg         found;
        reg [WAY_W-1:0] way;
        if (rst) begin
            sweep     <= {(SET_W+1){1'b0}};
            im_v      <= 2'b00;
            im_sent   <= 2'b00;
            stat_miss <= 64'd0;
        end else begin
            if (flush) begin
                sweep <= {(SET_W+1){1'b0}};               // (re)start the sweep
            end else if (!sweep[SET_W]) begin
                for (w = 0; w < WAYS; w = w + 1) v[sweep[SET_W-1:0]*WAYS + w] <= 1'b0;
                rr[sweep[SET_W-1:0]] <= {WAY_W{1'b0}};
                sweep <= sweep + 1'b1;
            end

            if (fill_valid) begin
                found = 1'b0;
                way   = {WAY_W{1'b0}};
                for (w = 0; w < WAYS; w = w + 1)
                    if (!found && v[fl_set*WAYS + w] && (tg[fl_set*WAYS + w] == fl_tag)) begin
                        found = 1'b1; way = w;
                    end
                for (w = 0; w < WAYS; w = w + 1)
                    if (!found && !v[fl_set*WAYS + w]) begin
                        found = 1'b1; way = w;
                    end
                if (!found) begin
                    way = rr[fl_set];
                    rr[fl_set] <= (rr[fl_set] == WAYS-1) ? {WAY_W{1'b0}} : rr[fl_set] + 1'b1;
                end
                v[fl_set*WAYS + way]   <= 1'b1;
                tg[fl_set*WAYS + way]  <= fl_tag;
                for (i = 0; i < 16; i = i + 1)
                    dat[(fl_set*WAYS + way)*16 + i] <= fill_data[i*32 +: 32];
                im_v[fill_tid]    <= 1'b0;
                im_sent[fill_tid] <= 1'b0;
            end

            if (mreq_sent[0]) im_sent[0] <= 1'b1;
            if (mreq_sent[1]) im_sent[1] <= 1'b1;

            if (miss_valid) begin
                im_v[miss_tid]    <= 1'b1;
                im_sent[miss_tid] <= 1'b0;
                if (miss_tid) im_line1 <= miss_pc[39:6];
                else          im_line0 <= miss_pc[39:6];
                stat_miss <= stat_miss + 64'd1;
            end
        end
    end
endmodule
