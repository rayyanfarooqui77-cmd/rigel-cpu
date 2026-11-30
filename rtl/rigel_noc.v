// ============================================================================
// rigel_noc: on-chip interconnect of Rigel-1.
//
// * Crossbar from NCORE private L2s to NSLICE L3 slices plus the IO block.
//   Each target has a round-robin arbiter. Lines are interleaved across
//   slices by line address.
// * Responses are routed back by core id and registered (1 cycle).
// * Every write committed by an L3 slice is broadcast as an invalidation to
//   all cores except the writer (atomics also invalidate the writer). All
//   cores see each invalidation in the same cycle, which keeps stores
//   multi-copy atomic.
// ============================================================================
`include "rigel_defs.vh"
module rigel_noc #(
    parameter NCORE  = 24,
    parameter NSLICE = 4,
    parameter CW     = (NCORE > 1) ? $clog2(NCORE) : 1
) (
    input  wire                       clk,
    input  wire                       rst,
    // core (L2) side
    input  wire [NCORE-1:0]           c_req_valid,
    output wire [NCORE-1:0]           c_req_ready,
    input  wire [NCORE*3-1:0]         c_req_type,
    input  wire [NCORE*40-1:0]        c_req_addr,
    input  wire [NCORE*512-1:0]       c_req_data,
    input  wire [NCORE*64-1:0]        c_req_mask,
    input  wire [NCORE*5-1:0]         c_req_amo,
    input  wire [NCORE-1:0]           c_req_size,
    input  wire [NCORE-1:0]           c_req_tid,
    output reg  [NCORE-1:0]           c_resp_valid,
    output reg  [NCORE*512-1:0]       c_resp_data,
    output wire [NCORE*NSLICE-1:0]    c_inv_valid,
    output wire [NSLICE*34-1:0]       c_inv_line,
    // L3 slice side
    output wire [NSLICE-1:0]          s_req_valid,
    input  wire [NSLICE-1:0]          s_req_ready,
    output wire [NSLICE*3-1:0]        s_req_type,
    output wire [NSLICE*40-1:0]       s_req_addr,
    output wire [NSLICE*512-1:0]      s_req_data,
    output wire [NSLICE*64-1:0]       s_req_mask,
    output wire [NSLICE*5-1:0]        s_req_amo,
    output wire [NSLICE-1:0]          s_req_size,
    output wire [NSLICE*CW-1:0]       s_req_core,
    output wire [NSLICE-1:0]          s_req_tid,
    input  wire [NSLICE-1:0]          s_resp_valid,
    input  wire [NSLICE*CW-1:0]       s_resp_core,
    input  wire [NSLICE*512-1:0]      s_resp_data,
    input  wire [NSLICE-1:0]          s_inv_valid,
    input  wire [NSLICE*34-1:0]       s_inv_line,
    input  wire [NSLICE*CW-1:0]       s_inv_src,
    input  wire [NSLICE-1:0]          s_inv_all,
    // IO side
    output wire                       io_req_valid,
    input  wire                       io_req_ready,
    output wire [2:0]                 io_req_type,
    output wire [39:0]                io_req_addr,
    output wire [63:0]                io_req_data,
    output wire [7:0]                 io_req_mask,
    output wire [CW-1:0]              io_req_core,
    output wire                       io_req_tid,
    input  wire                       io_resp_valid,
    input  wire [CW-1:0]              io_resp_core,
    input  wire [63:0]                io_resp_data
);
    localparam NT  = NSLICE + 1;                       // slices + IO
    localparam SLB = (NSLICE > 1) ? $clog2(NSLICE) : 1;
    localparam TW  = $clog2(NT + 1);

    // target selection per core
    function [TW-1:0] tgt_of;
        input [2:0]  ty;
        input [39:0] a;
        begin
            if ((ty == `RQ_IORD) || (ty == `RQ_IOWR)) tgt_of = NSLICE;
            else if (NSLICE == 1)                      tgt_of = 0;
            else                                       tgt_of = a[6 +: SLB];
        end
    endfunction

    wire [NT*NCORE-1:0] gnt_all;
    wire [NT-1:0]       t_ready;

    genvar k, c;
    generate
        for (k = 0; k < NT; k = k + 1) begin : g_t
            wire [NCORE-1:0] req;
            wire [NCORE-1:0] grant;
            wire [CW-1:0]    gidx;
            wire             any;
            for (c = 0; c < NCORE; c = c + 1) begin : g_c
                assign req[c] = c_req_valid[c] &&
                                (tgt_of(c_req_type[c*3 +: 3], c_req_addr[c*40 +: 40]) == k);
            end
            rigel_rr_arb #(.N(NCORE), .IW(CW)) u_arb (
                .clk(clk), .rst(rst), .req(req), .advance(t_ready[k]),
                .grant(grant), .grant_idx(gidx), .any(any)
            );
            assign gnt_all[k*NCORE +: NCORE] = grant;
            if (k < NSLICE) begin : g_slice
                assign t_ready[k]               = s_req_ready[k];
                assign s_req_valid[k]           = any;
                assign s_req_type[k*3 +: 3]     = c_req_type[gidx*3 +: 3];
                assign s_req_addr[k*40 +: 40]   = c_req_addr[gidx*40 +: 40];
                assign s_req_data[k*512 +: 512] = c_req_data[gidx*512 +: 512];
                assign s_req_mask[k*64 +: 64]   = c_req_mask[gidx*64 +: 64];
                assign s_req_amo[k*5 +: 5]      = c_req_amo[gidx*5 +: 5];
                assign s_req_size[k]            = c_req_size[gidx];
                assign s_req_core[k*CW +: CW]   = gidx;
                assign s_req_tid[k]             = c_req_tid[gidx];
            end else begin : g_io
                // IO requests carry one dword in the lane of their address
                wire [39:0]  ioa = c_req_addr[gidx*40 +: 40];
                wire [511:0] iod = c_req_data[gidx*512 +: 512];
                wire [63:0]  iom = c_req_mask[gidx*64 +: 64];
                assign t_ready[k]  = io_req_ready;
                assign io_req_valid = any;
                assign io_req_type  = c_req_type[gidx*3 +: 3];
                assign io_req_addr  = ioa;
                assign io_req_data  = iod[ioa[5:3]*64 +: 64];
                assign io_req_mask  = iom[ioa[5:3]*8 +: 8];
                assign io_req_core  = gidx;
                assign io_req_tid   = c_req_tid[gidx];
            end
        end

        for (c = 0; c < NCORE; c = c + 1) begin : g_rdy
            wire [NT-1:0] col;
            for (k = 0; k < NT; k = k + 1) begin : g_k
                assign col[k] = gnt_all[k*NCORE + c] & t_ready[k];
            end
            assign c_req_ready[c] = |col;
        end
    endgenerate

    // ------------------------------------------------------------------
    // responses (registered)
    // ------------------------------------------------------------------
    always @(posedge clk) begin : resp
        integer ci, kk;
        if (rst) begin
            c_resp_valid <= {NCORE{1'b0}};
        end else begin
            for (ci = 0; ci < NCORE; ci = ci + 1) begin
                c_resp_valid[ci] <= 1'b0;
                for (kk = 0; kk < NSLICE; kk = kk + 1)
                    if (s_resp_valid[kk] && (s_resp_core[kk*CW +: CW] == ci)) begin
                        c_resp_valid[ci]           <= 1'b1;
                        c_resp_data[ci*512 +: 512] <= s_resp_data[kk*512 +: 512];
                    end
                if (io_resp_valid && (io_resp_core == ci)) begin
                    c_resp_valid[ci]           <= 1'b1;
                    c_resp_data[ci*512 +: 512] <= {448'd0, io_resp_data};
                end
            end
        end
    end

    // ------------------------------------------------------------------
    // invalidation broadcast (registered, then filtered per core)
    // ------------------------------------------------------------------
    reg [NSLICE-1:0]    iv_r;
    reg [NSLICE*34-1:0] il_r;
    reg [NSLICE*CW-1:0] is_r;
    reg [NSLICE-1:0]    ia_r;

    always @(posedge clk) begin
        if (rst) begin
            iv_r <= {NSLICE{1'b0}};
        end else begin
            iv_r <= s_inv_valid;
            il_r <= s_inv_line;
            is_r <= s_inv_src;
            ia_r <= s_inv_all;
        end
    end

    assign c_inv_line = il_r;
    generate
        for (c = 0; c < NCORE; c = c + 1) begin : g_inv
            for (k = 0; k < NSLICE; k = k + 1) begin : g_s
                assign c_inv_valid[c*NSLICE + k] = iv_r[k] && (ia_r[k] || (is_r[k*CW +: CW] != c));
            end
        end
    endgenerate
endmodule
