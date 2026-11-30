// ============================================================================
// rigel_uart_tx: UART transmitter (8 data bits, no parity, 1 stop bit) with a
// byte FIFO in front of it. Feeds the Rigel console to a USB-serial adapter.
// ============================================================================
module rigel_uart_tx #(
    parameter CLK_HZ  = 25_000_000,
    parameter BAUD    = 115_200,
    parameter FIFO_LG = 8                     // FIFO depth = 2^FIFO_LG bytes
) (
    input  wire       clk,
    input  wire       rst,
    input  wire       wr_valid,
    input  wire [7:0] wr_data,
    output wire       wr_ready,               // room for at least two more bytes
    output reg        tx,
    output wire       busy                    // FIFO or shifter not empty
);
    localparam DIV   = CLK_HZ / BAUD;
    localparam DEPTH = 1 << FIFO_LG;

    reg [7:0]         fifo [0:DEPTH-1];
    reg [FIFO_LG-1:0] head, tail;
    reg [FIFO_LG:0]   count;

    reg [9:0]  shreg;                         // {stop, data, start}
    reg [3:0]  nbits;
    reg [31:0] tick;

    assign wr_ready = (count <= DEPTH - 2);
    assign busy     = (count != 0) || (nbits != 0);

    wire push = wr_valid && (count != DEPTH);
    wire pop  = (nbits == 0) && (count != 0);

    always @(posedge clk) begin
        if (rst) begin
            head  <= {FIFO_LG{1'b0}};
            tail  <= {FIFO_LG{1'b0}};
            count <= {(FIFO_LG+1){1'b0}};
            nbits <= 4'd0;
            tick  <= 32'd0;
            tx    <= 1'b1;
        end else begin
            if (push) begin
                fifo[tail] <= wr_data;
                tail       <= tail + 1'b1;
            end
            if (pop) begin
                shreg <= {1'b1, fifo[head], 1'b0};
                head  <= head + 1'b1;
                nbits <= 4'd10;
                tick  <= 32'd0;
            end else if (nbits != 0) begin
                if (tick == 0) tx <= shreg[0];
                if (tick == DIV - 1) begin
                    tick  <= 32'd0;
                    shreg <= {1'b1, shreg[9:1]};
                    nbits <= nbits - 4'd1;
                end else begin
                    tick <= tick + 32'd1;
                end
            end
            count <= count + (push ? 1'b1 : 1'b0) - (pop ? 1'b1 : 1'b0);
        end
    end
endmodule
