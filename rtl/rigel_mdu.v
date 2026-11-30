// ============================================================================
// rigel_mdu: multiply / divide unit for the RISC-V "M" extension (RV64).
// Shared by the two threads of a core; one operation at a time.
//   * multiply : 3-cycle latency (operand latch, product, select)
//   * divide   : radix-2 restoring divider, 32 (W) or 64 iterations
// The result is returned through a dedicated register-file write port.
// ============================================================================
module rigel_mdu (
    input  wire        clk,
    input  wire        rst,
    input  wire        req_valid,
    input  wire [2:0]  req_f3,
    input  wire        req_w,
    input  wire [63:0] req_a,
    input  wire [63:0] req_b,
    input  wire        req_tid,
    input  wire [4:0]  req_rd,
    output wire        busy,
    output reg         resp_valid,
    output reg         resp_tid,
    output reg  [4:0]  resp_rd,
    output reg  [63:0] resp_data
);
    localparam S_IDLE = 2'd0, S_MUL = 2'd1, S_MUL2 = 2'd2, S_DIV = 2'd3;

    reg [1:0]   st;
    reg [2:0]   f3;
    reg         w;
    reg         tid;
    reg [4:0]   rd;

    // multiply datapath
    reg [64:0]  ma, mb;
    reg [129:0] prod;

    // divide datapath
    reg [63:0]  dvsr;
    reg [64:0]  rem;
    reg [63:0]  quo;
    reg [6:0]   cnt;
    reg         q_neg, r_neg, div0;
    reg [63:0]  a_x;

    assign busy = (st != S_IDLE);

    // operand preparation for divide
    wire        d_signed = ~req_f3[0];
    wire [63:0] ax = req_w ? (d_signed ? {{32{req_a[31]}}, req_a[31:0]} : {32'd0, req_a[31:0]}) : req_a;
    wire [63:0] bx = req_w ? (d_signed ? {{32{req_b[31]}}, req_b[31:0]} : {32'd0, req_b[31:0]}) : req_b;
    wire        a_neg = d_signed & ax[63];
    wire        b_neg = d_signed & bx[63];
    wire [63:0] a_mag = a_neg ? (~ax + 64'd1) : ax;
    wire [63:0] b_mag = b_neg ? (~bx + 64'd1) : bx;

    // one restoring-division step
    wire [64:0] rs     = {rem[63:0], quo[63]};
    wire        ge     = (rs >= {1'b0, dvsr});
    wire [64:0] rs_sub = rs - {1'b0, dvsr};

    // final divide result
    wire [63:0] q_fin  = q_neg ? (~quo + 64'd1) : quo;
    wire [63:0] r_fin  = r_neg ? (~rem[63:0] + 64'd1) : rem[63:0];
    wire [63:0] d_res  = div0 ? (f3[1] ? a_x : {64{1'b1}}) : (f3[1] ? r_fin : q_fin);
    wire [63:0] d_out  = w ? {{32{d_res[31]}}, d_res[31:0]} : d_res;

    // final multiply result
    wire [63:0] m_lo   = prod[63:0];
    wire [63:0] m_res  = (f3 == 3'b000) ? (w ? {{32{m_lo[31]}}, m_lo[31:0]} : m_lo) : prod[127:64];

    always @(posedge clk) begin
        resp_valid <= 1'b0;
        if (rst) begin
            st <= S_IDLE;
        end else begin
            case (st)
                S_IDLE: if (req_valid) begin
                    f3  <= req_f3;
                    w   <= req_w;
                    tid <= req_tid;
                    rd  <= req_rd;
                    if (!req_f3[2]) begin
                        // MUL / MULH / MULHSU / MULHU / MULW
                        ma <= {((req_f3 == 3'b001) || (req_f3 == 3'b010)) & req_a[63], req_a};
                        mb <= {(req_f3 == 3'b001) & req_b[63], req_b};
                        st <= S_MUL;
                    end else begin
                        // DIV / DIVU / REM / REMU (+W)
                        a_x   <= ax;
                        div0  <= (bx == 64'd0);
                        q_neg <= a_neg ^ b_neg;
                        r_neg <= a_neg;
                        dvsr  <= req_w ? {32'd0, b_mag[31:0]} : b_mag;
                        quo   <= req_w ? {a_mag[31:0], 32'd0} : a_mag;
                        rem   <= 65'd0;
                        cnt   <= req_w ? 7'd32 : 7'd64;
                        st    <= S_DIV;
                    end
                end
                S_MUL: begin
                    prod <= $signed(ma) * $signed(mb);
                    st   <= S_MUL2;
                end
                S_MUL2: begin
                    resp_valid <= 1'b1;
                    resp_tid   <= tid;
                    resp_rd    <= rd;
                    resp_data  <= m_res;
                    st         <= S_IDLE;
                end
                S_DIV: begin
                    if (cnt != 7'd0) begin
                        rem <= ge ? rs_sub : rs;
                        quo <= {quo[62:0], ge};
                        cnt <= cnt - 7'd1;
                    end else begin
                        resp_valid <= 1'b1;
                        resp_tid   <= tid;
                        resp_rd    <= rd;
                        resp_data  <= d_out;
                        st         <= S_IDLE;
                    end
                end
            endcase
        end
    end
endmodule
