// ============================================================================
// rigel_l3_slice: one slice of the shared last-level cache (L3).
//
// * Write-back, write-allocate, set associative; round-robin replacement.
// * Storage is two RAMs per way (rigel_ram): a 512-bit data RAM and a tag RAM
//   holding {valid, dirty, tag}. Both are single-read single-write, so they
//   map onto SRAM macros (ASIC) or block RAM (FPGA) at any size.
// * The L3 is the point of coherence: every store and atomic is committed
//   here, and each committed write is broadcast as an invalidation.
// * Atomics (AMO*, LR, SC) execute next to the data ("far atomics").
//   LR reservations are tracked per hart; any write to a reserved line
//   clears the reservation.
// * One request is processed at a time (blocking), which keeps the slice
//   simple and ordered; slices work in parallel.
// ============================================================================
`include "rigel_defs.vh"
module rigel_l3_slice #(
    parameter SETS   = 128,
    parameter WAYS   = 4,
    parameter NSLICE = 4,
    parameter NCORE  = 24,
    parameter CW     = (NCORE > 1) ? $clog2(NCORE) : 1
) (
    input  wire          clk,
    input  wire          rst,
    // request from the NoC
    input  wire          req_valid,
    output wire          req_ready,
    input  wire [2:0]    req_type,
    input  wire [39:0]   req_addr,
    input  wire [511:0]  req_data,     // stores: line data; AMO: rs2 in [63:0]
    input  wire [63:0]   req_mask,     // stores: byte mask over the line
    input  wire [4:0]    req_amo,
    input  wire          req_size,
    input  wire [CW-1:0] req_core,
    input  wire          req_tid,
    // response to the NoC
    output reg           resp_valid,
    output reg  [CW-1:0] resp_core,
    output reg  [511:0]  resp_data,
    // invalidation broadcast
    output reg           inv_valid,
    output reg  [33:0]   inv_line,
    output reg  [CW-1:0] inv_src,
    output reg           inv_all,
    // memory side
    output wire          mem_req_valid,
    input  wire          mem_req_ready,
    output wire          mem_req_we,
    output wire [33:0]   mem_req_line,
    output wire [511:0]  mem_req_wdata,
    input  wire          mem_resp_valid,
    input  wire [511:0]  mem_resp_data,
    // statistics
    output reg  [63:0]   stat_hit,
    output reg  [63:0]   stat_miss
);
    localparam SLB   = (NSLICE > 1) ? $clog2(NSLICE) : 0;
    localparam SET_W = $clog2(SETS);
    localparam TAG_W = 34 - SLB - SET_W;
    localparam TW    = TAG_W + 2;                 // {valid, dirty, tag}
    localparam WAY_W = (WAYS > 1) ? $clog2(WAYS) : 1;
    localparam NH    = 1 << (CW + 1);             // reservation slots
    localparam [33:0] SL_MASK = (34'd1 << SLB) - 34'd1;

    localparam S_IDLE = 3'd0, S_CMP = 3'd1, S_DRD = 3'd2, S_WB = 3'd3,
               S_FREQ = 3'd4, S_FWAIT = 3'd5, S_OP = 3'd6;

    reg              res_v    [0:NH-1];
    reg [33:0]       res_line [0:NH-1];
    reg [WAY_W-1:0]  rr;                          // round-robin victim pointer

    reg [2:0]    st;
    reg [2:0]    q_type;
    reg [39:0]   q_addr;
    reg [511:0]  q_data;
    reg [63:0]   q_mask;
    reg [4:0]    q_amo;
    reg          q_size;
    reg [CW-1:0] q_core;
    reg          q_tid;

    reg              hit_q, inst_q;
    reg [WAY_W-1:0]  way_q;
    reg              dirty_q;
    reg [511:0]      rd_line;
    reg [33:0]       wb_line;

    wire [33:0]      q_line = q_addr[39:6];
    wire [SET_W-1:0] q_set  = q_line[SLB +: SET_W];
    wire [TAG_W-1:0] q_tag  = q_line[33 -: TAG_W];
    wire [CW:0]      q_hart = {q_core, q_tid};

    wire [33:0]      in_line = req_addr[39:6];
    wire [SET_W-1:0] in_set  = in_line[SLB +: SET_W];

    // reset sweep: clears one set per cycle (SETS is a power of 2). For the
    // 768 MiB product configuration this takes 131072 cycles (~19 us).
    reg [SET_W:0] sweep;
    wire          ready  = sweep[SET_W];
    wire          accept = (st == S_IDLE) && req_valid && ready;

    assign req_ready     = (st == S_IDLE) && ready;
    assign mem_req_valid = (st == S_WB) || (st == S_FREQ);
    assign mem_req_we    = (st == S_WB);
    assign mem_req_line  = (st == S_WB) ? wb_line : q_line;
    assign mem_req_wdata = rd_line;

    // ------------------------------------------------------------------
    // operation datapath (valid in S_OP)
    // ------------------------------------------------------------------
    wire [2:0]  dw_i   = q_addr[5:3];
    wire [63:0] old_dw = rd_line[dw_i*64 +: 64];
    wire [31:0] old_w  = q_addr[2] ? old_dw[63:32] : old_dw[31:0];
    wire [63:0] q_d64  = q_data[63:0];
    wire [63:0] old_v  = q_size ? old_dw : {{32{old_w[31]}}, old_w};
    wire [63:0] src_v  = q_size ? q_d64  : {{32{q_d64[31]}}, q_d64[31:0]};
    wire [63:0] old_u  = q_size ? old_dw : {32'd0, old_w};
    wire [63:0] src_u  = q_size ? q_d64  : {32'd0, q_d64[31:0]};

    reg [63:0] amo_v;
    always @(*) begin
        case (q_amo)
            `AMO_SWAP: amo_v = src_v;
            `AMO_ADD:  amo_v = old_v + src_v;
            `AMO_XOR:  amo_v = old_v ^ src_v;
            `AMO_AND:  amo_v = old_v & src_v;
            `AMO_OR:   amo_v = old_v | src_v;
            `AMO_MIN:  amo_v = ($signed(old_v) < $signed(src_v)) ? old_v : src_v;
            `AMO_MAX:  amo_v = ($signed(old_v) > $signed(src_v)) ? old_v : src_v;
            `AMO_MINU: amo_v = (old_u < src_u) ? old_v : src_v;
            `AMO_MAXU: amo_v = (old_u > src_u) ? old_v : src_v;
            default:   amo_v = src_v;                      // SC stores rs2
        endcase
    end

    wire        is_lr   = (q_type == `RQ_AMO) && (q_amo == `AMO_LR);
    wire        is_sc   = (q_type == `RQ_AMO) && (q_amo == `AMO_SC);
    wire        sc_ok   = res_v[q_hart] && (res_line[q_hart] == q_line);
    wire        amo_wr  = (q_type == `RQ_AMO) && !is_lr && (!is_sc || sc_ok);
    wire        st_wr   = (q_type == `RQ_WR);
    wire        does_wr = amo_wr || st_wr;

    wire [63:0] amo_dw  = q_size ? amo_v :
                          (q_addr[2] ? {amo_v[31:0], old_dw[31:0]} : {old_dw[63:32], amo_v[31:0]});

    reg [511:0] new_line;
    always @(*) begin : nl
        integer b;
        new_line = rd_line;
        if (st_wr) begin
            for (b = 0; b < 64; b = b + 1)
                if (q_mask[b]) new_line[b*8 +: 8] = q_data[b*8 +: 8];
        end else if (amo_wr) begin
            new_line[dw_i*64 +: 64] = amo_dw;
        end
    end

    wire [63:0] amo_ret = is_sc ? {63'd0, !sc_ok} : old_v;

    // ------------------------------------------------------------------
    // tag and data RAMs, one pair per way
    // ------------------------------------------------------------------
    wire op_wr = (st == S_OP) && (inst_q || does_wr);
    wire [WAYS*TW-1:0]  tag_q;
    wire [WAYS*512-1:0] dat_q;

    genvar gw;
    generate
        for (gw = 0; gw < WAYS; gw = gw + 1) begin : g_way
            rigel_ram #(.DEPTH(SETS), .WIDTH(TW), .NBE(1)) u_tag (
                .clk   (clk),
                .re    (accept),
                .raddr (in_set),
                .rdata (tag_q[gw*TW +: TW]),
                .we    (!ready || (op_wr && (way_q == gw))),
                .waddr (ready ? q_set : sweep[SET_W-1:0]),
                .wdata (ready ? {1'b1, does_wr | (hit_q & dirty_q), q_tag} : {TW{1'b0}}),
                .wbe   (1'b1)
            );
            rigel_ram #(.DEPTH(SETS), .WIDTH(512), .NBE(1)) u_dat (
                .clk   (clk),
                .re    (st == S_CMP),
                .raddr (q_set),
                .rdata (dat_q[gw*512 +: 512]),
                .we    (op_wr && (way_q == gw)),
                .waddr (q_set),
                .wdata (new_line),
                .wbe   (1'b1)
            );
        end
    endgenerate

    // tag snapshot decode (tag_q holds the set read at acceptance)
    reg             c_hit, c_inv_found;
    reg [WAY_W-1:0] c_hway, c_inv_way;
    always @(*) begin : cmpb
        integer w;
        reg [TW-1:0] t;
        c_hit = 1'b0; c_hway = {WAY_W{1'b0}};
        c_inv_found = 1'b0; c_inv_way = {WAY_W{1'b0}};
        for (w = 0; w < WAYS; w = w + 1) begin
            t = tag_q[w*TW +: TW];
            if (!c_hit && t[TW-1] && (t[TAG_W-1:0] == q_tag)) begin c_hit = 1'b1; c_hway = w; end
            if (!c_inv_found && !t[TW-1]) begin c_inv_found = 1'b1; c_inv_way = w; end
        end
    end
    wire [WAY_W-1:0] c_victim = c_inv_found ? c_inv_way : rr;
    wire [TW-1:0]    vic_t    = tag_q[c_victim*TW +: TW];
    wire [TW-1:0]    hit_t    = tag_q[c_hway*TW +: TW];

    // ------------------------------------------------------------------
    // controller
    // ------------------------------------------------------------------
    always @(posedge clk) begin : fsm
        integer i, h;
        resp_valid <= 1'b0;
        inv_valid  <= 1'b0;
        if (rst) begin
            st        <= S_IDLE;
            inst_q    <= 1'b0;
            rr        <= {WAY_W{1'b0}};
            stat_hit  <= 64'd0;
            stat_miss <= 64'd0;
            sweep     <= {(SET_W+1){1'b0}};
            for (i = 0; i < NH; i = i + 1) res_v[i] <= 1'b0;
        end else if (!ready) begin
            sweep <= sweep + 1'b1;                    // tag RAMs cleared above
        end else begin
            case (st)
                S_IDLE: if (req_valid) begin
                    q_type <= req_type; q_addr <= req_addr; q_data <= req_data;
                    q_mask <= req_mask; q_amo  <= req_amo;  q_size <= req_size;
                    q_core <= req_core; q_tid  <= req_tid;
                    st     <= S_CMP;
                end
                S_CMP: begin
                    if (c_hit) begin
                        hit_q    <= 1'b1;
                        way_q    <= c_hway;
                        dirty_q  <= hit_t[TW-2];
                        stat_hit <= stat_hit + 64'd1;
                        st       <= S_DRD;
                    end else begin
                        hit_q     <= 1'b0;
                        way_q     <= c_victim;
                        dirty_q   <= 1'b0;
                        stat_miss <= stat_miss + 64'd1;
                        if (!c_inv_found)
                            rr <= (rr == WAYS-1) ? {WAY_W{1'b0}} : rr + 1'b1;
                        if (vic_t[TW-1] && vic_t[TW-2]) begin
                            wb_line <= (({{(34-TAG_W){1'b0}}, vic_t[TAG_W-1:0]} << (SET_W + SLB)) |
                                        ({{(34-SET_W){1'b0}}, q_set} << SLB) |
                                        (q_line & SL_MASK));
                            st <= S_DRD;
                        end else begin
                            st <= S_FREQ;
                        end
                    end
                end
                S_DRD: begin
                    rd_line <= dat_q[way_q*512 +: 512];
                    st      <= hit_q ? S_OP : S_WB;
                end
                S_WB:  if (mem_req_ready) st <= S_FREQ;
                S_FREQ: if (mem_req_ready) st <= S_FWAIT;
                S_FWAIT: if (mem_resp_valid) begin
                    rd_line <= mem_resp_data;
                    inst_q  <= 1'b1;
                    st      <= S_OP;
                end
                S_OP: begin
                    // the tag/data RAM writes happen in g_way (op_wr)
                    if (does_wr)
                        for (h = 0; h < NH; h = h + 1)
                            if (res_v[h] && (res_line[h] == q_line)) res_v[h] <= 1'b0;
                    if (is_lr) begin
                        res_v[q_hart]    <= 1'b1;
                        res_line[q_hart] <= q_line;
                    end
                    if (is_sc) res_v[q_hart] <= 1'b0;
                    resp_valid <= 1'b1;
                    resp_core  <= q_core;
                    resp_data  <= (q_type == `RQ_AMO) ? {448'd0, amo_ret} : rd_line;
                    if (does_wr) begin
                        inv_valid <= 1'b1;
                        inv_line  <= q_line;
                        inv_src   <= q_core;
                        inv_all   <= (q_type == `RQ_AMO);
                    end
                    inst_q <= 1'b0;
                    st     <= S_IDLE;
                end
                default: st <= S_IDLE;
            endcase
        end
    end
endmodule
