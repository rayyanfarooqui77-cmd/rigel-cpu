// ============================================================================
// rigel_l2: private, unified, write-through L2 cache of one core.
//
// * Data lives in one RAM per way (rigel_ram, 512-bit lines, 64 byte
//   enables): a lookup reads every way once, a fill or a masked store update
//   is one write. Tags and valid bits are kept in flip-flops because every
//   coherence invalidation probes them.
// * Serves L1I/L1D line misses (hit latency: 2 cycles after acceptance).
// * Stores, atomics and IO accesses pass through to the NoC; one transaction
//   is outstanding at a time, so responses return to the core in order.
// * Store acks update a present line ("write-update"); invalidations from
//   other cores' writes clear lines. An outstanding request that sees an
//   invalidation for its own line is poisoned and will not install data.
// ============================================================================
`include "rigel_defs.vh"
module rigel_l2 #(
    parameter SETS   = 64,
    parameter WAYS   = 4,
    parameter NSLICE = 4
) (
    input  wire                 clk,
    input  wire                 rst,
    // core side
    input  wire                 c_req_valid,
    output wire                 c_req_ready,
    input  wire [2:0]           c_req_type,
    input  wire [39:0]          c_req_addr,
    input  wire [511:0]         c_req_data,
    input  wire [63:0]          c_req_mask,
    input  wire [4:0]           c_req_amo,
    input  wire                 c_req_size,
    input  wire [2:0]           c_req_src,
    output reg                  c_resp_valid,
    output reg  [2:0]           c_resp_src,
    output reg  [511:0]         c_resp_data,
    // NoC side
    output wire                 n_req_valid,
    input  wire                 n_req_ready,
    output wire [2:0]           n_req_type,
    output wire [39:0]          n_req_addr,
    output wire [511:0]         n_req_data,
    output wire [63:0]          n_req_mask,
    output wire [4:0]           n_req_amo,
    output wire                 n_req_size,
    output wire                 n_req_tid,
    input  wire                 n_resp_valid,
    input  wire [511:0]         n_resp_data,
    // coherence invalidations
    input  wire [NSLICE-1:0]    inv_valid,
    input  wire [NSLICE*34-1:0] inv_line,
    // statistics
    output reg  [63:0]          stat_hit,
    output reg  [63:0]          stat_miss
);
    localparam SET_W = $clog2(SETS);
    localparam TAG_W = 34 - SET_W;
    localparam WAY_W = (WAYS > 1) ? $clog2(WAYS) : 1;
    localparam N     = SETS * WAYS;
    localparam S_IDLE = 2'd0, S_CMP = 2'd1, S_NREQ = 2'd2, S_NWAIT = 2'd3;

    reg              v   [0:N-1];
    reg [WAY_W-1:0]  rr;                          // round-robin victim pointer

    // tags: one small RAM per way with NTR read ports
    //   port 0 = incoming request's set (lookup snapshot)
    //   port 1 = current request's set (way selection on the response)
    //   port 2+p = set probed by the invalidation from slice p
    localparam NTR = 2 + NSLICE;
    wire [WAYS*NTR*TAG_W-1:0] tag_rd;
    wire [NTR*SET_W-1:0]      tag_ra;

    reg [1:0]   st;
    reg [2:0]   q_type;
    reg [39:0]  q_addr;
    reg [511:0] q_data;
    reg [63:0]  q_mask;
    reg [4:0]   q_amo;
    reg         q_size;
    reg [2:0]   q_src;
    reg         q_pois;

    wire [33:0]      q_line = q_addr[39:6];
    wire [SET_W-1:0] q_set  = q_line[SET_W-1:0];
    wire [TAG_W-1:0] q_tag  = q_line[33:SET_W];

    // reset sweep: clears one set per cycle (SETS is a power of 2)
    reg [SET_W:0] sweep;
    wire          ready = sweep[SET_W];

    wire accept = (st == S_IDLE) && c_req_valid && ready;

    assign c_req_ready = (st == S_IDLE) && ready;
    assign n_req_valid = (st == S_NREQ);
    assign n_req_type  = q_type;
    assign n_req_addr  = (q_type == `RQ_RDLINE) ? {q_addr[39:6], 6'd0} : q_addr;
    assign n_req_data  = q_data;
    assign n_req_mask  = q_mask;
    assign n_req_amo   = q_amo;
    assign n_req_size  = q_size;
    assign n_req_tid   = q_src[0];

    // invalidation hitting the outstanding request's line this cycle
    reg inv_q;
    always @(*) begin : invq
        integer p;
        inv_q = 1'b0;
        for (p = 0; p < NSLICE; p = p + 1)
            if (inv_valid[p] && (inv_line[p*34 +: 34] == q_line)) inv_q = 1'b1;
    end

    // ------------------------------------------------------------------
    // way selection for the response in S_NWAIT
    // ------------------------------------------------------------------
    reg  [WAY_W-1:0] ins_way, hit_way;
    reg              ins_repl, hit_any;
    always @(*) begin : wsel
        integer w;
        reg found;
        found    = 1'b0;
        ins_way  = {WAY_W{1'b0}};
        ins_repl = 1'b0;
        for (w = 0; w < WAYS; w = w + 1)
            if (!found && v[q_set*WAYS + w] && (tag_rd[(w*NTR + 1)*TAG_W +: TAG_W] == q_tag)) begin
                found = 1'b1; ins_way = w;
            end
        hit_any = found;
        hit_way = ins_way;
        for (w = 0; w < WAYS; w = w + 1)
            if (!found && !v[q_set*WAYS + w]) begin
                found = 1'b1; ins_way = w;
            end
        if (!found) begin
            ins_way  = rr;
            ins_repl = 1'b1;
        end
    end

    wire resp_now  = (st == S_NWAIT) && n_resp_valid;
    wire do_fill   = resp_now && (q_type == `RQ_RDLINE) && !q_pois && !inv_q;
    wire do_update = resp_now && (q_type == `RQ_WR) && hit_any && !q_pois && !inv_q;
    wire do_drop   = resp_now && (((q_type == `RQ_WR) && (q_pois || inv_q)) || (q_type == `RQ_AMO)) && hit_any;

    // ------------------------------------------------------------------
    // data RAMs, one per way
    // ------------------------------------------------------------------
    wire [33:0]      in_line = c_req_addr[39:6];
    wire [SET_W-1:0] in_set  = in_line[SET_W-1:0];
    wire [WAYS*512-1:0] way_q;

    // tag RAM read addresses
    assign tag_ra[0 +: SET_W]     = in_set;
    assign tag_ra[SET_W +: SET_W] = q_set;
    genvar gp;
    generate
        for (gp = 0; gp < NSLICE; gp = gp + 1) begin : g_ira
            wire [33:0] il = inv_line[gp*34 +: 34];
            assign tag_ra[(2 + gp)*SET_W +: SET_W] = il[SET_W-1:0];
        end
    endgenerate

    genvar gw;
    generate
        for (gw = 0; gw < WAYS; gw = gw + 1) begin : g_way
            rigel_lutram #(.DEPTH(SETS), .WIDTH(TAG_W), .NBE(1), .NRD(NTR)) u_tag (
                .clk   (clk),
                .raddr (tag_ra),
                .rdata (tag_rd[gw*NTR*TAG_W +: NTR*TAG_W]),
                .we    (do_fill && (ins_way == gw)),
                .waddr (q_set),
                .wdata (q_tag),
                .wbe   (1'b1)
            );
            rigel_ram #(.DEPTH(SETS), .WIDTH(512), .NBE(64)) u_data (
                .clk   (clk),
                .re    (accept),
                .raddr (in_set),
                .rdata (way_q[gw*512 +: 512]),
                .we    ((do_fill && (ins_way == gw)) || (do_update && (hit_way == gw))),
                .waddr (q_set),
                .wdata (do_fill ? n_resp_data : q_data),
                .wbe   (do_fill ? {64{1'b1}} : q_mask)
            );
        end
    endgenerate

    // ------------------------------------------------------------------
    // lookup snapshot of tags/valid (taken at acceptance, like the data)
    // ------------------------------------------------------------------
    reg              s_v  [0:WAYS-1];
    reg [TAG_W-1:0]  s_tg [0:WAYS-1];

    always @(posedge clk) begin : snap
        integer w;
        if (accept)
            for (w = 0; w < WAYS; w = w + 1) begin
                s_v[w]  <= v[in_set*WAYS + w];
                s_tg[w] <= tag_rd[(w*NTR + 0)*TAG_W +: TAG_W];
            end
    end

    reg         cmp_hit;
    reg [511:0] cmp_data;
    always @(*) begin : cmpb
        integer w;
        cmp_hit  = 1'b0;
        cmp_data = 512'd0;
        for (w = 0; w < WAYS; w = w + 1)
            if (s_v[w] && (s_tg[w] == q_tag)) begin
                cmp_hit  = 1'b1;
                cmp_data = way_q[w*512 +: 512];
            end
    end

    // ------------------------------------------------------------------
    // controller
    // ------------------------------------------------------------------
    always @(posedge clk) begin : fsm
        integer         p, w;
        reg [33:0]      il;
        reg [SET_W-1:0] iset;
        reg [TAG_W-1:0] itag;
        c_resp_valid <= 1'b0;
        if (rst) begin
            st        <= S_IDLE;
            q_pois    <= 1'b0;
            rr        <= {WAY_W{1'b0}};
            stat_hit  <= 64'd0;
            stat_miss <= 64'd0;
            sweep     <= {(SET_W+1){1'b0}};
        end else if (!ready) begin
            for (w = 0; w < WAYS; w = w + 1) v[sweep[SET_W-1:0]*WAYS + w] <= 1'b0;
            sweep <= sweep + 1'b1;
        end else begin
            // coherence snoop (tag read port 2+p holds the probed set)
            for (p = 0; p < NSLICE; p = p + 1)
                if (inv_valid[p]) begin
                    il   = inv_line[p*34 +: 34];
                    iset = il[SET_W-1:0];
                    itag = il[33:SET_W];
                    for (w = 0; w < WAYS; w = w + 1)
                        if (v[iset*WAYS + w] && (tag_rd[(w*NTR + 2 + p)*TAG_W +: TAG_W] == itag))
                            v[iset*WAYS + w] <= 1'b0;
                end

            if ((st != S_IDLE) && inv_q) q_pois <= 1'b1;

            case (st)
                S_IDLE: if (accept) begin
                    q_type <= c_req_type;  q_addr <= c_req_addr;  q_data <= c_req_data;
                    q_mask <= c_req_mask;  q_amo  <= c_req_amo;   q_size <= c_req_size;
                    q_src  <= c_req_src;   q_pois <= 1'b0;
                    st     <= (c_req_type == `RQ_RDLINE) ? S_CMP : S_NREQ;
                end
                S_CMP: begin
                    if (cmp_hit) begin
                        c_resp_valid <= 1'b1;
                        c_resp_src   <= q_src;
                        c_resp_data  <= cmp_data;
                        stat_hit     <= stat_hit + 64'd1;
                        st           <= S_IDLE;
                    end else begin
                        stat_miss    <= stat_miss + 64'd1;
                        st           <= S_NREQ;
                    end
                end
                S_NREQ: if (n_req_ready) st <= S_NWAIT;
                S_NWAIT: if (n_resp_valid) begin
                    c_resp_valid <= 1'b1;
                    c_resp_src   <= q_src;
                    c_resp_data  <= n_resp_data;
                    st           <= S_IDLE;
                    if (do_fill) begin                  // tag written by g_way.u_tag
                        v[q_set*WAYS + ins_way] <= 1'b1;
                        if (ins_repl) rr <= (rr == WAYS-1) ? {WAY_W{1'b0}} : rr + 1'b1;
                    end
                    if (do_drop)
                        v[q_set*WAYS + hit_way] <= 1'b0;
                end
            endcase
        end
    end
endmodule
