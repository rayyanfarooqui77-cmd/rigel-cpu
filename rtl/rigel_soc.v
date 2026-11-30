// ============================================================================
// rigel_soc: Rigel-1 full chip.
//
//   NCORE tiles (2 harts each) -> NoC crossbar -> NSLICE shared L3 slices
//                                              -> IO block (CLINT, SYSCTRL)
//   L3 slices -> memory arbiter -> one external memory port
//
// Product configuration (see docs/SPEC.md):
//   NCORE=24 (48 threads), L1I 64 KiB + L1D 64 KiB per core, L2 2 MiB per
//   core, L3 8 slices x 96 MiB = 768 MiB. Total on-chip cache: 819 MiB.
// The defaults below are the small simulation configuration.
// ============================================================================
module rigel_soc #(
    parameter        NCORE     = 24,
    parameter        L1I_SETS  = 32,
    parameter        L1I_WAYS  = 2,
    parameter        L1D_SETS  = 32,
    parameter        L1D_WAYS  = 2,
    parameter        L2_SETS   = 64,
    parameter        L2_WAYS   = 4,
    parameter        NSLICE    = 4,
    parameter        L3_SETS   = 128,
    parameter        L3_WAYS   = 4,
    parameter        SB_N      = 4,
    parameter [63:0] RESET_PC  = 64'h0000_0000_8000_0000,
    parameter [63:0] DRAM_BASE = 64'h0000_0000_8000_0000,
    parameter [63:0] DRAM_SIZE = 64'h0000_0000_0100_0000,
    parameter        CW        = (NCORE > 1) ? $clog2(NCORE) : 1,
    parameter        SW        = (NSLICE > 1) ? $clog2(NSLICE) : 1
) (
    input  wire                 clk,
    input  wire                 rst,
    // external memory port (one 64-byte line per request)
    output wire                 mem_req_valid,
    input  wire                 mem_req_ready,
    output wire                 mem_req_we,
    output wire [33:0]          mem_req_line,
    output wire [511:0]         mem_req_wdata,
    output wire [SW-1:0]        mem_req_id,
    input  wire                 mem_resp_valid,
    input  wire [SW-1:0]        mem_resp_id,
    input  wire [511:0]         mem_resp_data,
    // simulation / debug outputs
    output wire                 con_valid,
    output wire [7:0]           con_data,
    input  wire                 con_ready,
    output wire                 exit_valid,
    output wire [63:0]          exit_code,
    output wire                 sig_valid,
    output wire [63:0]          sig_data,
    output wire [NCORE*128-1:0] dbg_instret,
    output wire [NCORE*12-1:0]  dbg_wait
);
    localparam [63:0] L1I_BYTES = L1I_SETS * L1I_WAYS * 64;
    localparam [63:0] L1D_BYTES = L1D_SETS * L1D_WAYS * 64;
    localparam [63:0] L2_BYTES  = L2_SETS * L2_WAYS * 64;
    localparam [63:0] L3_BYTES  = NSLICE * L3_SETS * L3_WAYS * 64;

    // tile <-> NoC
    wire [NCORE-1:0]        t_req_valid, t_req_ready, t_req_size, t_req_tid;
    wire [NCORE*3-1:0]      t_req_type;
    wire [NCORE*40-1:0]     t_req_addr;
    wire [NCORE*512-1:0]    t_req_data;
    wire [NCORE*64-1:0]     t_req_mask;
    wire [NCORE*5-1:0]      t_req_amo;
    wire [NCORE-1:0]        t_resp_valid;
    wire [NCORE*512-1:0]    t_resp_data;
    wire [NCORE*NSLICE-1:0] t_inv_valid;
    wire [NSLICE*34-1:0]    t_inv_line;

    // NoC <-> slices
    wire [NSLICE-1:0]       s_req_valid, s_req_ready, s_req_size, s_req_tid;
    wire [NSLICE*3-1:0]     s_req_type;
    wire [NSLICE*40-1:0]    s_req_addr;
    wire [NSLICE*512-1:0]   s_req_data;
    wire [NSLICE*64-1:0]    s_req_mask;
    wire [NSLICE*5-1:0]     s_req_amo;
    wire [NSLICE*CW-1:0]    s_req_core;
    wire [NSLICE-1:0]       s_resp_valid;
    wire [NSLICE*CW-1:0]    s_resp_core;
    wire [NSLICE*512-1:0]   s_resp_data;
    wire [NSLICE-1:0]       s_inv_valid, s_inv_all;
    wire [NSLICE*34-1:0]    s_inv_line;
    wire [NSLICE*CW-1:0]    s_inv_src;

    // slices <-> memory arbiter
    wire [NSLICE-1:0]       sm_valid, sm_ready, sm_we, sm_resp_valid;
    wire [NSLICE*34-1:0]    sm_line;
    wire [NSLICE*512-1:0]   sm_wdata;
    wire [511:0]            sm_resp_data;

    // IO
    wire                    io_req_valid, io_req_ready, io_req_tid;
    wire [2:0]              io_req_type;
    wire [39:0]             io_req_addr;
    wire [63:0]             io_req_data;
    wire [7:0]              io_req_mask;
    wire [CW-1:0]           io_req_core;
    wire                    io_resp_valid;
    wire [CW-1:0]           io_resp_core;
    wire [63:0]             io_resp_data;
    wire [2*NCORE-1:0]      msip, mtip;
    wire [63:0]             mtime;

    genvar c, k;
    generate
        for (c = 0; c < NCORE; c = c + 1) begin : g_tile
            wire [63:0] l2_hit, l2_miss;
            rigel_tile #(
                .CORE_ID(c), .L1I_SETS(L1I_SETS), .L1I_WAYS(L1I_WAYS),
                .L1D_SETS(L1D_SETS), .L1D_WAYS(L1D_WAYS),
                .L2_SETS(L2_SETS), .L2_WAYS(L2_WAYS), .SB_N(SB_N), .NSLICE(NSLICE),
                .RESET_PC(RESET_PC), .DRAM_BASE(DRAM_BASE), .DRAM_SIZE(DRAM_SIZE)
            ) u_tile (
                .clk(clk), .rst(rst),
                .n_req_valid(t_req_valid[c]), .n_req_ready(t_req_ready[c]),
                .n_req_type(t_req_type[c*3 +: 3]), .n_req_addr(t_req_addr[c*40 +: 40]),
                .n_req_data(t_req_data[c*512 +: 512]), .n_req_mask(t_req_mask[c*64 +: 64]),
                .n_req_amo(t_req_amo[c*5 +: 5]), .n_req_size(t_req_size[c]),
                .n_req_tid(t_req_tid[c]),
                .n_resp_valid(t_resp_valid[c]), .n_resp_data(t_resp_data[c*512 +: 512]),
                .inv_valid(t_inv_valid[c*NSLICE +: NSLICE]), .inv_line(t_inv_line),
                .msip(msip[2*c +: 2]), .mtip(mtip[2*c +: 2]), .mtime(mtime),
                .dbg_instret(dbg_instret[c*128 +: 128]), .dbg_wait(dbg_wait[c*12 +: 12]),
                .dbg_l2_hit(l2_hit), .dbg_l2_miss(l2_miss)
            );
        end

        for (k = 0; k < NSLICE; k = k + 1) begin : g_slice
            wire [63:0] l3_hit, l3_miss;
            rigel_l3_slice #(
                .SETS(L3_SETS), .WAYS(L3_WAYS), .NSLICE(NSLICE), .NCORE(NCORE), .CW(CW)
            ) u_slice (
                .clk(clk), .rst(rst),
                .req_valid(s_req_valid[k]), .req_ready(s_req_ready[k]),
                .req_type(s_req_type[k*3 +: 3]), .req_addr(s_req_addr[k*40 +: 40]),
                .req_data(s_req_data[k*512 +: 512]), .req_mask(s_req_mask[k*64 +: 64]),
                .req_amo(s_req_amo[k*5 +: 5]), .req_size(s_req_size[k]),
                .req_core(s_req_core[k*CW +: CW]), .req_tid(s_req_tid[k]),
                .resp_valid(s_resp_valid[k]), .resp_core(s_resp_core[k*CW +: CW]),
                .resp_data(s_resp_data[k*512 +: 512]),
                .inv_valid(s_inv_valid[k]), .inv_line(s_inv_line[k*34 +: 34]),
                .inv_src(s_inv_src[k*CW +: CW]), .inv_all(s_inv_all[k]),
                .mem_req_valid(sm_valid[k]), .mem_req_ready(sm_ready[k]),
                .mem_req_we(sm_we[k]), .mem_req_line(sm_line[k*34 +: 34]),
                .mem_req_wdata(sm_wdata[k*512 +: 512]),
                .mem_resp_valid(sm_resp_valid[k]), .mem_resp_data(sm_resp_data),
                .stat_hit(l3_hit), .stat_miss(l3_miss)
            );
        end
    endgenerate

    rigel_noc #(.NCORE(NCORE), .NSLICE(NSLICE), .CW(CW)) u_noc (
        .clk(clk), .rst(rst),
        .c_req_valid(t_req_valid), .c_req_ready(t_req_ready), .c_req_type(t_req_type),
        .c_req_addr(t_req_addr), .c_req_data(t_req_data), .c_req_mask(t_req_mask),
        .c_req_amo(t_req_amo), .c_req_size(t_req_size), .c_req_tid(t_req_tid),
        .c_resp_valid(t_resp_valid), .c_resp_data(t_resp_data),
        .c_inv_valid(t_inv_valid), .c_inv_line(t_inv_line),
        .s_req_valid(s_req_valid), .s_req_ready(s_req_ready), .s_req_type(s_req_type),
        .s_req_addr(s_req_addr), .s_req_data(s_req_data), .s_req_mask(s_req_mask),
        .s_req_amo(s_req_amo), .s_req_size(s_req_size), .s_req_core(s_req_core),
        .s_req_tid(s_req_tid),
        .s_resp_valid(s_resp_valid), .s_resp_core(s_resp_core), .s_resp_data(s_resp_data),
        .s_inv_valid(s_inv_valid), .s_inv_line(s_inv_line), .s_inv_src(s_inv_src),
        .s_inv_all(s_inv_all),
        .io_req_valid(io_req_valid), .io_req_ready(io_req_ready), .io_req_type(io_req_type),
        .io_req_addr(io_req_addr), .io_req_data(io_req_data), .io_req_mask(io_req_mask),
        .io_req_core(io_req_core), .io_req_tid(io_req_tid),
        .io_resp_valid(io_resp_valid), .io_resp_core(io_resp_core), .io_resp_data(io_resp_data)
    );

    rigel_mem_arb #(.NSLICE(NSLICE), .SW(SW)) u_marb (
        .clk(clk), .rst(rst),
        .s_valid(sm_valid), .s_ready(sm_ready), .s_we(sm_we), .s_line(sm_line),
        .s_wdata(sm_wdata), .s_resp_valid(sm_resp_valid), .s_resp_data(sm_resp_data),
        .m_valid(mem_req_valid), .m_ready(mem_req_ready), .m_we(mem_req_we),
        .m_line(mem_req_line), .m_wdata(mem_req_wdata), .m_id(mem_req_id),
        .m_resp_valid(mem_resp_valid), .m_resp_id(mem_resp_id), .m_resp_data(mem_resp_data)
    );

    rigel_io #(
        .NCORE(NCORE), .CW(CW), .INFO_L1I(L1I_BYTES), .INFO_L1D(L1D_BYTES),
        .INFO_L2(L2_BYTES), .INFO_L3(L3_BYTES), .INFO_SLICE(NSLICE), .INFO_MHZ(64'd7000)
    ) u_io (
        .clk(clk), .rst(rst),
        .req_valid(io_req_valid), .req_ready(io_req_ready), .req_type(io_req_type),
        .req_addr(io_req_addr), .req_data(io_req_data), .req_mask(io_req_mask),
        .req_core(io_req_core), .req_tid(io_req_tid),
        .resp_valid(io_resp_valid), .resp_core(io_resp_core), .resp_data(io_resp_data),
        .msip(msip), .mtip(mtip), .mtime(mtime),
        .con_valid(con_valid), .con_data(con_data), .con_ready(con_ready),
        .exit_valid(exit_valid), .exit_code(exit_code),
        .sig_valid(sig_valid), .sig_data(sig_data)
    );
endmodule
