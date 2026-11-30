// ============================================================================
// rigel_io: uncached IO block.
//
//   CLINT   0x0200_0000  msip[h]      (4 bytes per hart)
//           0x0200_4000  mtimecmp[h]  (8 bytes per hart)
//           0x0200_BFF8  mtime
//   SYSCTRL 0x1000_0000  +0x00 EXIT (W)       +0x08 CONSOLE (W, one byte)
//                        +0x10 NUM_HARTS (R)  +0x18 NUM_CORES (R)
//                        +0x20 SIGNATURE (W)  +0x28 L1I bytes/core (R)
//                        +0x30 L1D bytes/core +0x38 L2 bytes/core (R)
//                        +0x40 L3 bytes total +0x48 L3 slices (R)
//                        +0x50 turbo target MHz (R)
// ============================================================================
`include "rigel_defs.vh"
module rigel_io #(
    parameter        NCORE      = 24,
    parameter        CW         = (NCORE > 1) ? $clog2(NCORE) : 1,
    parameter [63:0] INFO_L1I   = 64'd0,
    parameter [63:0] INFO_L1D   = 64'd0,
    parameter [63:0] INFO_L2    = 64'd0,
    parameter [63:0] INFO_L3    = 64'd0,
    parameter [63:0] INFO_SLICE = 64'd0,
    parameter [63:0] INFO_MHZ   = 64'd7000
) (
    input  wire              clk,
    input  wire              rst,
    input  wire              req_valid,
    output wire              req_ready,
    input  wire [2:0]        req_type,
    input  wire [39:0]       req_addr,
    input  wire [63:0]       req_data,
    input  wire [7:0]        req_mask,
    input  wire [CW-1:0]     req_core,
    input  wire              req_tid,
    output reg               resp_valid,
    output reg  [CW-1:0]     resp_core,
    output reg  [63:0]       resp_data,
    output wire [2*NCORE-1:0] msip,
    output wire [2*NCORE-1:0] mtip,
    output reg  [63:0]       mtime,
    output reg               con_valid,
    output reg  [7:0]        con_data,
    input  wire              con_ready,      // console can take a byte (UART FIFO)
    output reg               exit_valid,
    output reg  [63:0]       exit_code,
    output reg               sig_valid,
    output reg  [63:0]       sig_data
);
    `include "rigel_funcs.vh"

    localparam NH = 2 * NCORE;

    reg [NH-1:0] msip_r;
    reg [63:0]   mtcmp [0:NH-1];

    // IO requests wait while the console cannot take another byte
    assign req_ready = con_ready;
    assign msip      = msip_r;

    genvar g;
    generate
        for (g = 0; g < NH; g = g + 1) begin : g_mtip
            assign mtip[g] = (mtime >= mtcmp[g]);
        end
    endgenerate

    wire        is_clint = (req_addr[39:16] == 24'h000200);
    wire        is_sys   = (req_addr[39:12] == 28'h0010000);
    wire [15:0] coff     = req_addr[15:0];
    wire [11:0] soff     = {req_addr[11:3], 3'b000};
    wire        wr       = (req_type == `RQ_IOWR);

    // CLINT decode
    wire        c_msip   = is_clint && (coff < 16'h4000);
    wire [12:0] c_pair   = coff[15:3];                    // two harts per dword
    wire        c_mtcmp  = is_clint && (coff >= 16'h4000) && (coff < 16'hBFF8);
    wire [12:0] c_hart   = coff[15:3] - 13'h0800;
    wire        c_mtime  = is_clint && (coff[15:3] == 13'h17FF);

    reg [63:0] rdata;
    always @(*) begin
        rdata = 64'd0;
        if (c_msip) begin
            if ({c_pair, 1'b0} < NH)     rdata[0]  = msip_r[{c_pair, 1'b0}];
            if ({c_pair, 1'b1} < NH)     rdata[32] = msip_r[{c_pair, 1'b1}];
        end else if (c_mtcmp) begin
            if (c_hart < NH)             rdata = mtcmp[c_hart];
        end else if (c_mtime) begin
            rdata = mtime;
        end else if (is_sys) begin
            case (soff)
                12'h010: rdata = NH;
                12'h018: rdata = NCORE;
                12'h028: rdata = INFO_L1I;
                12'h030: rdata = INFO_L1D;
                12'h038: rdata = INFO_L2;
                12'h040: rdata = INFO_L3;
                12'h048: rdata = INFO_SLICE;
                12'h050: rdata = INFO_MHZ;
                12'h058: rdata = mtime;
                default: rdata = 64'd0;
            endcase
        end
    end

    always @(posedge clk) begin : seq
        integer h;
        resp_valid <= 1'b0;
        con_valid  <= 1'b0;
        exit_valid <= 1'b0;
        sig_valid  <= 1'b0;
        if (rst) begin
            mtime  <= 64'd0;
            msip_r <= {NH{1'b0}};
            for (h = 0; h < NH; h = h + 1) mtcmp[h] <= {64{1'b1}};
        end else begin
            mtime <= mtime + 64'd1;
            if (req_valid && req_ready) begin
                resp_valid <= 1'b1;
                resp_core  <= req_core;
                resp_data  <= rdata;
                if (wr) begin
                    if (c_msip) begin
                        if (req_mask[0] && ({c_pair, 1'b0} < NH)) msip_r[{c_pair, 1'b0}] <= req_data[0];
                        if (req_mask[4] && ({c_pair, 1'b1} < NH)) msip_r[{c_pair, 1'b1}] <= req_data[32];
                    end else if (c_mtcmp) begin
                        if (c_hart < NH) mtcmp[c_hart] <= rg_merge64(mtcmp[c_hart], req_data, req_mask);
                    end else if (c_mtime) begin
                        mtime <= rg_merge64(mtime, req_data, req_mask);
                    end else if (is_sys) begin
                        case (soff)
                            12'h000: begin exit_valid <= 1'b1; exit_code <= rg_merge64(64'd0, req_data, req_mask); end
                            12'h008: if (req_mask[0]) begin con_valid <= 1'b1; con_data <= req_data[7:0]; end
                            12'h020: begin sig_valid <= 1'b1; sig_data <= rg_merge64(64'd0, req_data, req_mask); end
                            default: ;
                        endcase
                    end
                end
            end
        end
    end
endmodule
