// ============================================================================
// rigel_l1i: per-core L1 instruction cache (set associative, 64-byte lines).
//
// Data is stored in RAM banks (rigel_ram): per way, 16 banks of one 32-bit
// word each, so a line fill writes every bank in one cycle and a lookup reads
// one word per way. Tags and valid bits are small and kept in flip-flops.
// The PC presented on lk_pc in cycle N is looked up and the hit/instruction
// result is available in cycle N+1 (the F stage). Each thread owns one miss
// register (I-MSHR). FENCE.I restarts the clearing sweep.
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
    output wire          ready,          // clearing sweep finished
    output reg  [63:0]   stat_miss
);
    localparam SET_W = $clog2(SETS);
    localparam TAG_W = 34 - SET_W;
    localparam WAY_W = (WAYS > 1) ? $clog2(WAYS) : 1;
    localparam N     = SETS * WAYS;

    reg              v   [0:N-1];
    reg [WAY_W-1:0]  rr;                          // round-robin victim pointer

    // tags: one small RAM per way, read port 0 = lookup set, 1 = fill set
    wire [WAYS*2*TAG_W-1:0] tag_rd;

    wire [33:0]      lk_line = lk_pc[39:6];
    wire [SET_W-1:0] lk_set  = lk_line[SET_W-1:0];

    // ------------------------------------------------------------------
    // per-thread miss registers
    // ------------------------------------------------------------------
    reg [1:0]  im_v, im_sent;
    reg [33:0] im_line0, im_line1;

    assign mreq_valid = im_v & ~im_sent;
    assign mreq_line  = {im_line1, im_line0};

    // ------------------------------------------------------------------
    // fill way selection: existing copy, else a free way, else round robin
    // ------------------------------------------------------------------
    wire [33:0]      fl_line = fill_tid ? im_line1 : im_line0;
    wire [SET_W-1:0] fl_set  = fl_line[SET_W-1:0];
    wire [TAG_W-1:0] fl_tag  = fl_line[33:SET_W];
    reg  [WAY_W-1:0] fl_way;
    reg              fl_repl;

    always @(*) begin : wsel
        integer w;
        reg found;
        found   = 1'b0;
        fl_way  = {WAY_W{1'b0}};
        fl_repl = 1'b0;
        for (w = 0; w < WAYS; w = w + 1)
            if (!found && v[fl_set*WAYS + w] && (tag_rd[(w*2 + 1)*TAG_W +: TAG_W] == fl_tag)) begin
                found = 1'b1; fl_way = w;
            end
        for (w = 0; w < WAYS; w = w + 1)
            if (!found && !v[fl_set*WAYS + w]) begin
                found = 1'b1; fl_way = w;
            end
        if (!found) begin
            fl_way  = rr;
            fl_repl = 1'b1;
        end
    end

    // ------------------------------------------------------------------
    // data banks
    // ------------------------------------------------------------------
    wire [WAYS*16*32-1:0] bank_q;
    genvar gw, gb;
    generate
        for (gw = 0; gw < WAYS; gw = gw + 1) begin : g_tag
            rigel_lutram #(.DEPTH(SETS), .WIDTH(TAG_W), .NBE(1), .NRD(2)) u_tag (
                .clk   (clk),
                .raddr ({fl_set, lk_set}),
                .rdata (tag_rd[gw*2*TAG_W +: 2*TAG_W]),
                .we    (fill_valid && (fl_way == gw)),
                .waddr (fl_set),
                .wdata (fl_tag),
                .wbe   (1'b1)
            );
        end
        for (gw = 0; gw < WAYS; gw = gw + 1) begin : g_way
            for (gb = 0; gb < 16; gb = gb + 1) begin : g_bank
                rigel_ram #(.DEPTH(SETS), .WIDTH(32), .NBE(1)) u_bank (
                    .clk   (clk),
                    .re    (1'b1),
                    .raddr (lk_set),
                    .rdata (bank_q[(gw*16 + gb)*32 +: 32]),
                    .we    (fill_valid && (fl_way == gw)),
                    .waddr (fl_set),
                    .wdata (fill_data[gb*32 +: 32]),
                    .wbe   (1'b1)
                );
            end
        end
    endgenerate

    // ------------------------------------------------------------------
    // lookup snapshot (tags and valid bits read in the same cycle as data)
    // ------------------------------------------------------------------
    reg              s_v  [0:WAYS-1];
    reg [TAG_W-1:0]  s_tg [0:WAYS-1];
    reg [TAG_W-1:0]  s_tag;
    reg [3:0]        s_word;

    always @(posedge clk) begin : snap
        integer w;
        for (w = 0; w < WAYS; w = w + 1) begin
            s_v[w]  <= v[lk_set*WAYS + w];
            s_tg[w] <= tag_rd[(w*2 + 0)*TAG_W +: TAG_W];
        end
        s_tag  <= lk_line[33:SET_W];
        s_word <= lk_pc[5:2];
    end

    always @(*) begin : hitchk
        integer w;
        f_hit   = 1'b0;
        f_instr = 32'h0000_0013;
        for (w = 0; w < WAYS; w = w + 1)
            if (s_v[w] && (s_tg[w] == s_tag)) begin
                f_hit   = 1'b1;
                f_instr = bank_q[(w*16 + s_word)*32 +: 32];
            end
    end

    // ------------------------------------------------------------------
    // valid bits, tags, sweep, miss registers
    // ------------------------------------------------------------------
    reg [SET_W:0] sweep;
    assign ready = sweep[SET_W];

    always @(posedge clk) begin : upd
        integer w;
        if (rst) begin
            sweep     <= {(SET_W+1){1'b0}};
            rr        <= {WAY_W{1'b0}};
            im_v      <= 2'b00;
            im_sent   <= 2'b00;
            stat_miss <= 64'd0;
        end else begin
            if (flush) begin
                sweep <= {(SET_W+1){1'b0}};               // (re)start the sweep
            end else if (!sweep[SET_W]) begin
                for (w = 0; w < WAYS; w = w + 1) v[sweep[SET_W-1:0]*WAYS + w] <= 1'b0;
                sweep <= sweep + 1'b1;
            end

            if (fill_valid) begin                      // tag written by g_tag
                v[fl_set*WAYS + fl_way] <= 1'b1;
                if (fl_repl) rr <= (rr == WAYS-1) ? {WAY_W{1'b0}} : rr + 1'b1;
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
