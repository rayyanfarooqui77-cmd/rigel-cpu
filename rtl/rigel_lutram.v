// ============================================================================
// rigel_lutram: small RAM with one synchronous write port (byte-lane enables)
// and NRD asynchronous (same-cycle) read ports. FPGA tools build it from
// distributed LUT RAM (one copy per read port); ASIC flows use a register
// file macro. Used where a value must be read in the same cycle it is
// looked up: store-buffer data and cache tags.
// ============================================================================
module rigel_lutram #(
    parameter DEPTH = 16,
    parameter WIDTH = 32,
    parameter NBE   = 1,                          // write-enable lanes
    parameter NRD   = 1,                          // read ports
    parameter AW    = (DEPTH > 1) ? $clog2(DEPTH) : 1
) (
    input  wire                 clk,
    input  wire [NRD*AW-1:0]    raddr,
    output wire [NRD*WIDTH-1:0] rdata,
    input  wire                 we,
    input  wire [AW-1:0]        waddr,
    input  wire [WIDTH-1:0]     wdata,
    input  wire [NBE-1:0]       wbe
);
    localparam LW = WIDTH / NBE;                  // bits per lane

    reg [WIDTH-1:0] mem [0:DEPTH-1];

    integer i;
    always @(posedge clk)
        if (we)
            for (i = 0; i < NBE; i = i + 1)
                if (wbe[i]) mem[waddr][i*LW +: LW] <= wdata[i*LW +: LW];

    genvar r;
    generate
        for (r = 0; r < NRD; r = r + 1) begin : g_rd
            assign rdata[r*WIDTH +: WIDTH] = mem[raddr[r*AW +: AW]];
        end
    endgenerate
endmodule
