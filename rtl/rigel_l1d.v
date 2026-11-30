// ============================================================================
// rigel_l1d: per-core L1 data cache (write-through, set associative).
//
// * Loads present their address in the X stage; the dword and hit flag are
//   available in the M stage (synchronous array read).
// * Stores never write this cache directly. A store becomes globally visible
//   when the L3 commits it; the ack then updates this cache ("write-update").
// * Every write committed by another core arrives as an invalidation. The
//   owner of an outstanding fill or store ack decides whether that response
//   may still install data (fill_valid / upd_inval), so stale data is never
//   installed ("poisoning").
// ============================================================================
module rigel_l1d #(
    parameter SETS   = 32,
    parameter WAYS   = 2,
    parameter NSLICE = 4
) (
    input  wire                 clk,
    input  wire                 rst,
    // lookup
    input  wire [39:0]          lk_addr,
    output reg                  m_hit,
    output reg  [63:0]          m_dword,
    // line fill
    input  wire                 fill_valid,
    input  wire [33:0]          fill_line,
    input  wire [511:0]         fill_data,
    // store-ack write-update (or invalidate when poisoned)
    input  wire                 upd_valid,
    input  wire                 upd_inval,
    input  wire [39:0]          upd_addr,       // line address in [39:6]
    input  wire [511:0]         upd_data,       // store data positioned in the line
    input  wire [63:0]          upd_mask,       // byte mask over the line
    // coherence invalidations, one port per L3 slice
    input  wire [NSLICE-1:0]    inv_valid,
    input  wire [NSLICE*34-1:0] inv_line,
    output wire                 ready           // reset sweep finished
);
    `include "rigel_funcs.vh"

    localparam SET_W = $clog2(SETS);
    localparam TAG_W = 34 - SET_W;
    localparam WAY_W = (WAYS > 1) ? $clog2(WAYS) : 1;
    localparam N     = SETS * WAYS;

    reg              v   [0:N-1];
    reg [TAG_W-1:0]  tg  [0:N-1];
    reg [63:0]       dat [0:N*8-1];      // 8 dwords per line
    reg [WAY_W-1:0]  rr  [0:SETS-1];

    // ------------------------------------------------------------------
    // lookup snapshot (X -> M)
    // ------------------------------------------------------------------
    wire [33:0]      lk_line = lk_addr[39:6];
    wire [SET_W-1:0] lk_set  = lk_line[SET_W-1:0];

    reg              s_v  [0:WAYS-1];
    reg [TAG_W-1:0]  s_tg [0:WAYS-1];
    reg [63:0]       s_dw [0:WAYS-1];
    reg [TAG_W-1:0]  s_tag;

    // A store ack that updates (or invalidates) the line being read in the
    // same cycle is bypassed into the snapshot, so a younger load of the
    // storing thread can never miss its own store after the store buffer
    // entry retires. (Fills and remote invalidations need no bypass: reading
    // the previous state is still a correct snapshot of that cycle.)
    wire [33:0]      u_line_s = upd_addr[39:6];
    wire [SET_W-1:0] u_set_s  = u_line_s[SET_W-1:0];
    wire [TAG_W-1:0] u_tag_s  = u_line_s[33:SET_W];

    wire [63:0] u_dw_data = upd_data[lk_addr[5:3]*64 +: 64];
    wire [7:0]  u_dw_mask = upd_mask[lk_addr[5:3]*8 +: 8];

    always @(posedge clk) begin : snap
        integer    w;
        reg        uh;
        reg [63:0] d;
        for (w = 0; w < WAYS; w = w + 1) begin
            uh = upd_valid && (u_set_s == lk_set) && v[lk_set*WAYS + w] &&
                 (tg[lk_set*WAYS + w] == u_tag_s);
            d  = dat[(lk_set*WAYS + w)*8 + lk_addr[5:3]];
            s_v[w]  <= v[lk_set*WAYS + w] && !(uh && upd_inval);
            s_tg[w] <= tg[lk_set*WAYS + w];
            s_dw[w] <= (uh && !upd_inval) ? rg_merge64(d, u_dw_data, u_dw_mask) : d;
        end
        s_tag <= lk_line[33:SET_W];
    end

    always @(*) begin : hitchk
        integer w;
        m_hit   = 1'b0;
        m_dword = 64'd0;
        for (w = 0; w < WAYS; w = w + 1)
            if (s_v[w] && (s_tg[w] == s_tag)) begin
                m_hit   = 1'b1;
                m_dword = s_dw[w];
            end
    end

    // ------------------------------------------------------------------
    // fills, write-updates and invalidations
    // ------------------------------------------------------------------
    wire [SET_W-1:0] f_set = fill_line[SET_W-1:0];
    wire [TAG_W-1:0] f_tag = fill_line[33:SET_W];
    wire [33:0]      u_line = upd_addr[39:6];
    wire [SET_W-1:0] u_set = u_line[SET_W-1:0];
    wire [TAG_W-1:0] u_tag = u_line[33:SET_W];

    // reset sweep: clears one set per cycle (SETS is a power of 2)
    reg [SET_W:0] sweep;
    assign ready = sweep[SET_W];

    always @(posedge clk) begin : upd
        integer         i, p, w;
        reg [33:0]      il;
        reg [SET_W-1:0] iset;
        reg [TAG_W-1:0] itag;
        reg             found;
        reg [WAY_W-1:0] way;
        if (rst) begin
            sweep <= {(SET_W+1){1'b0}};
        end else if (!sweep[SET_W]) begin
            for (w = 0; w < WAYS; w = w + 1) v[sweep[SET_W-1:0]*WAYS + w] <= 1'b0;
            rr[sweep[SET_W-1:0]] <= {WAY_W{1'b0}};
            sweep <= sweep + 1'b1;
        end else begin
            // 1) coherence invalidations
            for (p = 0; p < NSLICE; p = p + 1)
                if (inv_valid[p]) begin
                    il   = inv_line[p*34 +: 34];
                    iset = il[SET_W-1:0];
                    itag = il[33:SET_W];
                    for (w = 0; w < WAYS; w = w + 1)
                        if (v[iset*WAYS + w] && (tg[iset*WAYS + w] == itag))
                            v[iset*WAYS + w] <= 1'b0;
                end

            // 2) store-ack write-update (or invalidate when poisoned)
            if (upd_valid) begin
                for (w = 0; w < WAYS; w = w + 1)
                    if (v[u_set*WAYS + w] && (tg[u_set*WAYS + w] == u_tag)) begin
                        if (upd_inval)
                            v[u_set*WAYS + w] <= 1'b0;
                        else
                            for (i = 0; i < 8; i = i + 1)
                                if (upd_mask[i*8 +: 8] != 8'd0)
                                    dat[(u_set*WAYS + w)*8 + i] <=
                                        rg_merge64(dat[(u_set*WAYS + w)*8 + i],
                                                   upd_data[i*64 +: 64], upd_mask[i*8 +: 8]);
                    end
            end

            // 3) line fill
            if (fill_valid) begin
                found = 1'b0;
                way   = {WAY_W{1'b0}};
                for (w = 0; w < WAYS; w = w + 1)
                    if (!found && v[f_set*WAYS + w] && (tg[f_set*WAYS + w] == f_tag)) begin
                        found = 1'b1; way = w;
                    end
                for (w = 0; w < WAYS; w = w + 1)
                    if (!found && !v[f_set*WAYS + w]) begin
                        found = 1'b1; way = w;
                    end
                if (!found) begin
                    way = rr[f_set];
                    rr[f_set] <= (rr[f_set] == WAYS-1) ? {WAY_W{1'b0}} : rr[f_set] + 1'b1;
                end
                v[f_set*WAYS + way]   <= 1'b1;
                tg[f_set*WAYS + way]  <= f_tag;
                for (i = 0; i < 8; i = i + 1)
                    dat[(f_set*WAYS + way)*8 + i] <= fill_data[i*64 +: 64];
            end
        end
    end
endmodule
