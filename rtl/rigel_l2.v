// ============================================================================
// rigel_l2: private, unified, write-through L2 cache of one core.
//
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
    `include "rigel_funcs.vh"

    localparam SET_W = $clog2(SETS);
    localparam TAG_W = 34 - SET_W;
    localparam WAY_W = (WAYS > 1) ? $clog2(WAYS) : 1;
    localparam N     = SETS * WAYS;
    localparam S_IDLE = 2'd0, S_CMP = 2'd1, S_NREQ = 2'd2, S_NWAIT = 2'd3;

    reg              v   [0:N-1];
    reg [TAG_W-1:0]  tg  [0:N-1];
    reg [511:0]      dat [0:N-1];
    reg [WAY_W-1:0]  rr  [0:SETS-1];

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

    assign c_req_ready = (st == S_IDLE) && ready;
    assign n_req_valid = (st == S_NREQ);
    assign n_req_type  = q_type;
    assign n_req_addr  = (q_type == `RQ_RDLINE) ? {q_addr[39:6], 6'd0} : q_addr;
    assign n_req_data  = q_data;
    assign n_req_mask  = q_mask;
    assign n_req_amo   = q_amo;
    assign n_req_size  = q_size;
    assign n_req_tid   = q_src[0];

    // ------------------------------------------------------------------
    // lookup snapshot of the incoming request's set (taken while idle)
    // ------------------------------------------------------------------
    wire [33:0]      in_line = c_req_addr[39:6];
    wire [SET_W-1:0] in_set  = in_line[SET_W-1:0];

    reg              s_v  [0:WAYS-1];
    reg [TAG_W-1:0]  s_tg [0:WAYS-1];
    reg [511:0]      s_d  [0:WAYS-1];

    always @(posedge clk) begin : snap
        integer w;
        if ((st == S_IDLE) && c_req_valid && ready)
            for (w = 0; w < WAYS; w = w + 1) begin
                s_v[w]  <= v[in_set*WAYS + w];
                s_tg[w] <= tg[in_set*WAYS + w];
                s_d[w]  <= dat[in_set*WAYS + w];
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
                cmp_data = s_d[w];
            end
    end

    // invalidation hitting the outstanding request's line this cycle
    reg inv_q;
    always @(*) begin : invq
        integer p;
        inv_q = 1'b0;
        for (p = 0; p < NSLICE; p = p + 1)
            if (inv_valid[p] && (inv_line[p*34 +: 34] == q_line)) inv_q = 1'b1;
    end

    always @(posedge clk) begin : fsm
        integer         i, p, w;
        reg [33:0]      il;
        reg [SET_W-1:0] iset;
        reg [TAG_W-1:0] itag;
        reg             found;
        reg [WAY_W-1:0] way;
        reg [511:0]     ln;
        c_resp_valid <= 1'b0;
        if (rst) begin
            st        <= S_IDLE;
            q_pois    <= 1'b0;
            stat_hit  <= 64'd0;
            stat_miss <= 64'd0;
            sweep     <= {(SET_W+1){1'b0}};
        end else if (!ready) begin
            for (w = 0; w < WAYS; w = w + 1) v[sweep[SET_W-1:0]*WAYS + w] <= 1'b0;
            rr[sweep[SET_W-1:0]] <= {WAY_W{1'b0}};
            sweep <= sweep + 1'b1;
        end else begin
            // coherence snoop
            for (p = 0; p < NSLICE; p = p + 1)
                if (inv_valid[p]) begin
                    il   = inv_line[p*34 +: 34];
                    iset = il[SET_W-1:0];
                    itag = il[33:SET_W];
                    for (w = 0; w < WAYS; w = w + 1)
                        if (v[iset*WAYS + w] && (tg[iset*WAYS + w] == itag))
                            v[iset*WAYS + w] <= 1'b0;
                end

            if ((st != S_IDLE) && inv_q) q_pois <= 1'b1;

            case (st)
                S_IDLE: if (c_req_valid && ready) begin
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
                    if (q_type == `RQ_RDLINE) begin
                        if (!q_pois && !inv_q) begin
                            found = 1'b0;
                            way   = {WAY_W{1'b0}};
                            for (w = 0; w < WAYS; w = w + 1)
                                if (!found && v[q_set*WAYS + w] && (tg[q_set*WAYS + w] == q_tag)) begin
                                    found = 1'b1; way = w;
                                end
                            for (w = 0; w < WAYS; w = w + 1)
                                if (!found && !v[q_set*WAYS + w]) begin
                                    found = 1'b1; way = w;
                                end
                            if (!found) begin
                                way = rr[q_set];
                                rr[q_set] <= (rr[q_set] == WAYS-1) ? {WAY_W{1'b0}} : rr[q_set] + 1'b1;
                            end
                            v[q_set*WAYS + way]   <= 1'b1;
                            tg[q_set*WAYS + way]  <= q_tag;
                            dat[q_set*WAYS + way] <= n_resp_data;
                        end
                    end else if (q_type == `RQ_WR || q_type == `RQ_AMO) begin
                        for (w = 0; w < WAYS; w = w + 1)
                            if (v[q_set*WAYS + w] && (tg[q_set*WAYS + w] == q_tag)) begin
                                if (q_type == `RQ_AMO || q_pois || inv_q)
                                    v[q_set*WAYS + w] <= 1'b0;
                                else begin
                                    ln = dat[q_set*WAYS + w];
                                    for (i = 0; i < 64; i = i + 1)
                                        if (q_mask[i]) ln[i*8 +: 8] = q_data[i*8 +: 8];
                                    dat[q_set*WAYS + w] <= ln;
                                end
                            end
                    end
                end
            endcase
        end
    end
endmodule
