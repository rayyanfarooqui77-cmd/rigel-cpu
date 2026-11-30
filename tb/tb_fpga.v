// ============================================================================
// tb_fpga: simulates the FPGA build (fpga/rigel_fpga_top.v) the way a board
// sees it: a clock, a reset button, a UART line and LEDs. A UART receiver
// model decodes the serial console like a USB-serial adapter would.
//
// Compile-time: -DHEXFILE=\"path/program.hex\" -DFPGA_NCORE=2
// Plusargs:     +max_cycles=<n>
// ============================================================================
`timescale 1ns/1ps
`ifndef HEXFILE
 `define HEXFILE "program.hex"
`endif
`ifndef FPGA_NCORE
 `define FPGA_NCORE 1
`endif

module tb_fpga;
    localparam CLK_HZ = 1_000_000;          // fast UART for simulation:
    localparam BAUD   = 100_000;            // 10 clock cycles per bit
    localparam BIT    = CLK_HZ / BAUD;

    reg clk = 1'b0;
    always #5 clk = ~clk;
    reg rst_n = 1'b0;

    wire       tx;
    wire [7:0] led;

    rigel_fpga_top #(
        .CLK_HZ(CLK_HZ), .BAUD(BAUD), .NCORE(`FPGA_NCORE), .MEM_KB(128), .HEX(`HEXFILE)
    ) dut (
        .clk(clk), .rst_n(rst_n), .uart_tx(tx), .led(led)
    );

    // ------------------------------------------------------------------
    // UART receiver model (8N1)
    // ------------------------------------------------------------------
    integer nchars = 0;
    always begin : rx
        integer i;
        reg [7:0] ch;
        @(negedge tx);
        repeat (BIT + BIT / 2) @(posedge clk);
        for (i = 0; i < 8; i = i + 1) begin
            ch[i] = tx;
            repeat (BIT) @(posedge clk);
        end
        if (tx !== 1'b1) $display("\n[uart] framing error");
        $write("%c", ch);
        if (ch == 8'h0A) $fflush;
        nchars = nchars + 1;
    end

    // ------------------------------------------------------------------
    // run until the program exits and the UART has drained
    // ------------------------------------------------------------------
    integer max_cycles;
    integer cycle = 0;
    integer idle = 0;
    initial begin
        if (!$value$plusargs("max_cycles=%d", max_cycles)) max_cycles = 2_000_000;
        repeat (10) @(posedge clk);
        rst_n = 1'b1;                       // release the reset button
    end

    always @(posedge clk) begin
        cycle <= cycle + 1;
        idle  <= (led[2] || led[3]) && !dut.uart_busy ? idle + 1 : 0;
        if (idle == 4 * 10 * BIT) begin
            $display("");
            $display("==================== Rigel-1.1 FPGA build ====================");
            $display(" cycles          : %0d", cycle);
            $display(" UART characters : %0d", nchars);
            $display(" LEDs            : %b (pass=%b fail=%b)", led, led[2], led[3]);
            if (led[2]) $display(" RESULT          : PASS");
            else        $display(" RESULT          : FAIL (exit code %0d)", led[7:4]);
            $display("===============================================================");
            $finish;
        end
        if (cycle >= max_cycles) begin
            $display("\n RESULT          : TIMEOUT after %0d cycles (LEDs %b)", cycle, led);
            $finish;
        end
    end
endmodule
