// ============================================================================
// rigel_ram: simple dual-port RAM - one write port with byte-lane enables and
// one synchronous read port. This is the shape that FPGA tools infer as block
// RAM / LUT RAM and that ASIC flows map to an SRAM macro, so every large array
// in Rigel (cache data, L3 tags) is built from it.
// A read of an address that is written in the same cycle returns the OLD data.
// ============================================================================
module rigel_ram #(
    parameter DEPTH = 64,
    parameter WIDTH = 64,
    parameter NBE   = 1,                          // write-enable lanes
    parameter AW    = (DEPTH > 1) ? $clog2(DEPTH) : 1
) (
    input  wire             clk,
    input  wire             re,
    input  wire [AW-1:0]    raddr,
    output reg  [WIDTH-1:0] rdata,
    input  wire             we,
    input  wire [AW-1:0]    waddr,
    input  wire [WIDTH-1:0] wdata,
    input  wire [NBE-1:0]   wbe
);
    localparam LW = WIDTH / NBE;                  // bits per lane

    reg [WIDTH-1:0] mem [0:DEPTH-1];

    integer i;
    always @(posedge clk) begin
        if (we)
            for (i = 0; i < NBE; i = i + 1)
                if (wbe[i]) mem[waddr][i*LW +: LW] <= wdata[i*LW +: LW];
        if (re)
            rdata <= mem[raddr];
    end
endmodule
