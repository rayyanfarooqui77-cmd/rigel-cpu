// ============================================================================
// rigel_tile: one core tile = rigel_core (2 threads, L1I, L1D, store
// buffers, MDU) + its private rigel_l2.
// ============================================================================
module rigel_tile #(
    parameter        CORE_ID   = 0,
    parameter        L1I_SETS  = 32,
    parameter        L1I_WAYS  = 2,
    parameter        L1D_SETS  = 32,
    parameter        L1D_WAYS  = 2,
    parameter        L2_SETS   = 64,
    parameter        L2_WAYS   = 4,
    parameter        SB_N      = 4,
    parameter        NSLICE    = 4,
    parameter [63:0] RESET_PC  = 64'h0000_0000_8000_0000,
    parameter [63:0] DRAM_BASE = 64'h0000_0000_8000_0000,
    parameter [63:0] DRAM_SIZE = 64'h0000_0000_0100_0000
) (
    input  wire                 clk,
    input  wire                 rst,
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
    input  wire [NSLICE-1:0]    inv_valid,
    input  wire [NSLICE*34-1:0] inv_line,
    input  wire [1:0]           msip,
    input  wire [1:0]           mtip,
    input  wire [63:0]          mtime,
    output wire [127:0]         dbg_instret,
    output wire [11:0]          dbg_wait,
    output wire [63:0]          dbg_l2_hit,
    output wire [63:0]          dbg_l2_miss
);
    wire         c_valid, c_ready, c_size;
    wire [2:0]   c_type, c_src;
    wire [39:0]  c_addr;
    wire [511:0] c_data;
    wire [63:0]  c_mask;
    wire [4:0]   c_amo;
    wire         r_valid;
    wire [2:0]   r_src;
    wire [511:0] r_data;

    rigel_core #(
        .CORE_ID(CORE_ID), .L1I_SETS(L1I_SETS), .L1I_WAYS(L1I_WAYS),
        .L1D_SETS(L1D_SETS), .L1D_WAYS(L1D_WAYS), .SB_N(SB_N), .NSLICE(NSLICE),
        .RESET_PC(RESET_PC), .DRAM_BASE(DRAM_BASE), .DRAM_SIZE(DRAM_SIZE)
    ) u_core (
        .clk(clk), .rst(rst),
        .l2_req_valid(c_valid), .l2_req_ready(c_ready), .l2_req_type(c_type),
        .l2_req_addr(c_addr), .l2_req_data(c_data), .l2_req_mask(c_mask),
        .l2_req_amo(c_amo), .l2_req_size(c_size), .l2_req_src(c_src),
        .l2_resp_valid(r_valid), .l2_resp_src(r_src), .l2_resp_data(r_data),
        .inv_valid(inv_valid), .inv_line(inv_line),
        .msip(msip), .mtip(mtip), .mtime(mtime),
        .dbg_instret(dbg_instret), .dbg_wait(dbg_wait)
    );

    rigel_l2 #(.SETS(L2_SETS), .WAYS(L2_WAYS), .NSLICE(NSLICE)) u_l2 (
        .clk(clk), .rst(rst),
        .c_req_valid(c_valid), .c_req_ready(c_ready), .c_req_type(c_type),
        .c_req_addr(c_addr), .c_req_data(c_data), .c_req_mask(c_mask),
        .c_req_amo(c_amo), .c_req_size(c_size), .c_req_src(c_src),
        .c_resp_valid(r_valid), .c_resp_src(r_src), .c_resp_data(r_data),
        .n_req_valid(n_req_valid), .n_req_ready(n_req_ready), .n_req_type(n_req_type),
        .n_req_addr(n_req_addr), .n_req_data(n_req_data), .n_req_mask(n_req_mask),
        .n_req_amo(n_req_amo), .n_req_size(n_req_size), .n_req_tid(n_req_tid),
        .n_resp_valid(n_resp_valid), .n_resp_data(n_resp_data),
        .inv_valid(inv_valid), .inv_line(inv_line),
        .stat_hit(dbg_l2_hit), .stat_miss(dbg_l2_miss)
    );
endmodule
