// ============================================================================
// rigel_rr_arb: N-input round-robin arbiter (combinational grant).
// The priority pointer moves past the winner whenever 'advance' is high.
// ============================================================================
module rigel_rr_arb #(
    parameter N  = 4,
    parameter IW = (N > 1) ? $clog2(N) : 1
) (
    input  wire          clk,
    input  wire          rst,
    input  wire [N-1:0]  req,
    input  wire          advance,
    output reg  [N-1:0]  grant,
    output reg  [IW-1:0] grant_idx,
    output wire          any
);
    reg [IW-1:0] ptr;

    assign any = |req;

    always @(*) begin : pick
        integer i;
        reg     found;
        reg [IW:0] idx;
        grant     = {N{1'b0}};
        grant_idx = {IW{1'b0}};
        found     = 1'b0;
        for (i = 0; i < N; i = i + 1) begin
            idx = ptr + i;
            if (idx >= N) idx = idx - N;
            if (!found && req[idx]) begin
                found          = 1'b1;
                grant[idx]     = 1'b1;
                grant_idx      = idx[IW-1:0];
            end
        end
    end

    always @(posedge clk) begin
        if (rst)
            ptr <= {IW{1'b0}};
        else if (advance && any)
            ptr <= (grant_idx == N-1) ? {IW{1'b0}} : grant_idx + 1'b1;
    end
endmodule
