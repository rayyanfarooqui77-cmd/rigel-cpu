// ============================================================================
// rigel_mem_arb: round-robin arbiter from the L3 slices to the single
// external memory port (DRAM controller). Responses are routed back by id.
// ============================================================================
module rigel_mem_arb #(
    parameter NSLICE = 4,
    parameter SW     = (NSLICE > 1) ? $clog2(NSLICE) : 1
) (
    input  wire                  clk,
    input  wire                  rst,
    input  wire [NSLICE-1:0]     s_valid,
    output wire [NSLICE-1:0]     s_ready,
    input  wire [NSLICE-1:0]     s_we,
    input  wire [NSLICE*34-1:0]  s_line,
    input  wire [NSLICE*512-1:0] s_wdata,
    output wire [NSLICE-1:0]     s_resp_valid,
    output wire [511:0]          s_resp_data,
    output wire                  m_valid,
    input  wire                  m_ready,
    output wire                  m_we,
    output wire [33:0]           m_line,
    output wire [511:0]          m_wdata,
    output wire [SW-1:0]         m_id,
    input  wire                  m_resp_valid,
    input  wire [SW-1:0]         m_resp_id,
    input  wire [511:0]          m_resp_data
);
    wire [NSLICE-1:0] grant;
    wire [SW-1:0]     gidx;
    wire              any;

    rigel_rr_arb #(.N(NSLICE), .IW(SW)) u_arb (
        .clk(clk), .rst(rst), .req(s_valid), .advance(m_ready),
        .grant(grant), .grant_idx(gidx), .any(any)
    );

    assign m_valid = any;
    assign m_we    = s_we[gidx];
    assign m_line  = s_line[gidx*34 +: 34];
    assign m_wdata = s_wdata[gidx*512 +: 512];
    assign m_id    = gidx;
    assign s_ready = grant & {NSLICE{m_ready}};

    genvar k;
    generate
        for (k = 0; k < NSLICE; k = k + 1) begin : g_r
            assign s_resp_valid[k] = m_resp_valid && (m_resp_id == k);
        end
    endgenerate
    assign s_resp_data = m_resp_data;
endmodule
