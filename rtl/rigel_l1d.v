// ============================================================================
// rigel_l1d: per-core L1 data cache (write-through, set associative).
//
// * Data lives in RAM banks (rigel_ram): per way, 8 banks of one 64-bit dword
//   with byte enables, so a line fill or a masked line update is one cycle.
//   Tags and valid bits are small and kept in flip-flops (they are probed by
//   every coherence invalidation).
// * Loads present their address in the X stage; the dword and hit flag are
//   available in the M stage (synchronous read).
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
    reg [WAY_W-1:0]  rr;                          // round-robin victim pointer

    wire [33:0]      lk_line = lk_addr[39:6];
    wire [SET_W-1:0] lk_set  = lk_line[SET_W-1:0];

    wire [SET_W-1:0] f_set = fill_line[SET_W-1:0];
    wire [TAG_W-1:0] f_tag = fill_line[33:SET_W];
    wire [33:0]      u_line = upd_addr[39:6];
    wire [SET_W-1:0] u_set = u_line[SET_W-1:0];
    wire [TAG_W-1:0] u_tag = u_line[33:SET_W];

    // ------------------------------------------------------------------
    // tags: one small RAM per way with NTR read ports
    //   0 = lookup set, 1 = fill set, 2 = store-ack set, 3+p = invalidation p
    // ------------------------------------------------------------------
    localparam NTR = 3 + NSLICE;
    wire [WAYS*NTR*TAG_W-1:0] tag_rd;
    wire [NTR*SET_W-1:0]      tag_ra;
    reg  [WAY_W-1:0]          f_way;                 // fill way (below)

    assign tag_ra[0 +: SET_W]       = lk_set;
    assign tag_ra[SET_W +: SET_W]   = f_set;
    assign tag_ra[2*SET_W +: SET_W] = u_set;
    genvar gp, gt;
    generate
        for (gp = 0; gp < NSLICE; gp = gp + 1) begin : g_ira
            wire [33:0] il = inv_line[gp*34 +: 34];
            assign tag_ra[(3 + gp)*SET_W +: SET_W] = il[SET_W-1:0];
        end
        for (gt = 0; gt < WAYS; gt = gt + 1) begin : g_tag
            rigel_lutram #(.DEPTH(SETS), .WIDTH(TAG_W), .NBE(1), .NRD(NTR)) u_tag (
                .clk   (clk),
                .raddr (tag_ra),
                .rdata (tag_rd[gt*NTR*TAG_W +: NTR*TAG_W]),
                .we    (fill_valid && ready && (f_way == gt)),
                .waddr (f_set),
                .wdata (f_tag),
                .wbe   (1'b1)
            );
        end
    endgenerate

    // ------------------------------------------------------------------
    // fill way selection and update hit way
    // ------------------------------------------------------------------

    reg  [WAY_W-1:0] u_way;
    reg              f_repl, u_hit;

    always @(*) begin : wsel
        integer w;
        reg found;
        found  = 1'b0;
        f_way  = {WAY_W{1'b0}};
        f_repl = 1'b0;
        for (w = 0; w < WAYS; w = w + 1)
            if (!found && v[f_set*WAYS + w] && (tag_rd[(w*NTR + 1)*TAG_W +: TAG_W] == f_tag)) begin
                found = 1'b1; f_way = w;
            end
        for (w = 0; w < WAYS; w = w + 1)
            if (!found && !v[f_set*WAYS + w]) begin
                found = 1'b1; f_way = w;
            end
        if (!found) begin
            f_way  = rr;
            f_repl = 1'b1;
        end
        u_hit = 1'b0;
        u_way = {WAY_W{1'b0}};
        for (w = 0; w < WAYS; w = w + 1)
            if (!u_hit && v[u_set*WAYS + w] && (tag_rd[(w*NTR + 2)*TAG_W +: TAG_W] == u_tag)) begin
                u_hit = 1'b1; u_way = w;
            end
    end

    wire do_upd = upd_valid && !upd_inval && u_hit;

    // ------------------------------------------------------------------
    // data banks
    // ------------------------------------------------------------------
    wire [WAYS*8*64-1:0] bank_q;
    genvar gw, gb;
    generate
        for (gw = 0; gw < WAYS; gw = gw + 1) begin : g_way
            for (gb = 0; gb < 8; gb = gb + 1) begin : g_bank
                rigel_ram #(.DEPTH(SETS), .WIDTH(64), .NBE(8)) u_bank (
                    .clk   (clk),
                    .re    (1'b1),
                    .raddr (lk_set),
                    .rdata (bank_q[(gw*8 + gb)*64 +: 64]),
                    .we    ((fill_valid && (f_way == gw)) || (!fill_valid && do_upd && (u_way == gw))),
                    .waddr (fill_valid ? f_set : u_set),
                    .wdata (fill_valid ? fill_data[gb*64 +: 64] : upd_data[gb*64 +: 64]),
                    .wbe   (fill_valid ? 8'hFF : upd_mask[gb*8 +: 8])
                );
            end
        end
    endgenerate

    // ------------------------------------------------------------------
    // lookup snapshot (X -> M)
    // A store ack that updates (or invalidates) the line being read in the
    // same cycle is bypassed into the snapshot, so a younger load of the
    // storing thread can never miss its own store after the store-buffer
    // entry retires. (Fills and remote invalidations need no bypass: reading
    // the previous state is still a correct snapshot of that cycle.)
    // ------------------------------------------------------------------
    reg              s_v   [0:WAYS-1];
    reg [TAG_W-1:0]  s_tg  [0:WAYS-1];
    reg [WAYS-1:0]   s_byp;
    reg [63:0]       s_bdata;
    reg [7:0]        s_bmask;
    reg [TAG_W-1:0]  s_tag;
    reg [2:0]        s_dw;

    always @(posedge clk) begin : snap
        integer w;
        reg     uh;
        for (w = 0; w < WAYS; w = w + 1) begin
            uh = upd_valid && (u_set == lk_set) && v[lk_set*WAYS + w] &&
                 (tag_rd[(w*NTR + 0)*TAG_W +: TAG_W] == u_tag);
            s_v[w]   <= v[lk_set*WAYS + w] && !(uh && upd_inval);
            s_tg[w]  <= tag_rd[(w*NTR + 0)*TAG_W +: TAG_W];
            s_byp[w] <= uh && !upd_inval;
        end
        s_bdata <= upd_data[lk_addr[5:3]*64 +: 64];
        s_bmask <= upd_mask[lk_addr[5:3]*8 +: 8];
        s_tag   <= lk_line[33:SET_W];
        s_dw    <= lk_addr[5:3];
    end

    always @(*) begin : hitchk
        integer w;
        reg [63:0] q;
        m_hit   = 1'b0;
        m_dword = 64'd0;
        for (w = 0; w < WAYS; w = w + 1)
            if (s_v[w] && (s_tg[w] == s_tag)) begin
                q       = bank_q[(w*8 + s_dw)*64 +: 64];
                m_hit   = 1'b1;
                m_dword = s_byp[w] ? rg_merge64(q, s_bdata, s_bmask) : q;
            end
    end

    // ------------------------------------------------------------------
    // valid bits and tags: sweep, invalidations, updates, fills
    // ------------------------------------------------------------------
    reg [SET_W:0] sweep;
    assign ready = sweep[SET_W];

    always @(posedge clk) begin : upd
        integer         p, w;
        reg [33:0]      il;
        reg [SET_W-1:0] iset;
        reg [TAG_W-1:0] itag;
        if (rst) begin
            sweep <= {(SET_W+1){1'b0}};
            rr    <= {WAY_W{1'b0}};
        end else if (!sweep[SET_W]) begin
            for (w = 0; w < WAYS; w = w + 1) v[sweep[SET_W-1:0]*WAYS + w] <= 1'b0;
            sweep <= sweep + 1'b1;
        end else begin
            // 1) coherence invalidations
            for (p = 0; p < NSLICE; p = p + 1)
                if (inv_valid[p]) begin
                    il   = inv_line[p*34 +: 34];
                    iset = il[SET_W-1:0];
                    itag = il[33:SET_W];
                    for (w = 0; w < WAYS; w = w + 1)
                        if (v[iset*WAYS + w] && (tag_rd[(w*NTR + 3 + p)*TAG_W +: TAG_W] == itag))
                            v[iset*WAYS + w] <= 1'b0;
                end

            // 2) poisoned store ack: drop the line instead of updating it
            if (upd_valid && upd_inval && u_hit)
                v[u_set*WAYS + u_way] <= 1'b0;

            // 3) line fill (data and tag RAMs are written in the same cycle)
            if (fill_valid) begin
                v[f_set*WAYS + f_way] <= 1'b1;
                if (f_repl) rr <= (rr == WAYS-1) ? {WAY_W{1'b0}} : rr + 1'b1;
            end
        end
    end
endmodule
