// ============================================================================
// rigel_fpga_top: Rigel-1.1 on an FPGA board.
//
//   clk ------------------> rigel_soc (FPGA configuration, default 1 core =
//   rst_n (button) -> sync   2 hardware threads, small caches)
//                              | line requests
//                              v
//                     block-RAM main memory (MEM_KB, preloaded from HEX)
//   uart_tx <- UART <- console FIFO
//   led[7:0] <- heartbeat / running / pass / fail / exit code
//
// The default (1 core) fits a Lattice ECP5-85F (e.g. the ULX3S board) with
// room to spare; NCORE=2 needs a larger FPGA. See docs/FPGA.md. Programs are
// built with sw/common/link_fpga.ld.
// ============================================================================
module rigel_fpga_top #(
    parameter CLK_HZ   = 25_000_000,
    parameter BAUD     = 115_200,
    parameter NCORE    = 1,
    parameter MEM_KB   = 128,
    parameter HEX      = "build/fpga/program.hex"   // memory image (rigel.py fpga-synth)
) (
    input  wire       clk,
    input  wire       rst_n,          // active-low reset button
    output wire       uart_tx,
    output wire [7:0] led
);
    localparam MEM_WORDS = MEM_KB * 1024 / 8;
    localparam MW        = $clog2(MEM_WORDS);

    // ------------------------------------------------------------------
    // reset: synchronised button + power-on reset
    // ------------------------------------------------------------------
    reg [3:0] rst_sync = 4'h0;
    reg [7:0] por      = 8'd0;
    always @(posedge clk) begin
        rst_sync <= {rst_sync[2:0], rst_n};
        if (!rst_sync[3])       por <= 8'd0;
        else if (por != 8'hFF)  por <= por + 8'd1;
    end
    wire rst = (por != 8'hFF);

    // ------------------------------------------------------------------
    // the chip
    // ------------------------------------------------------------------
    wire         mem_req_valid, mem_req_we;
    wire         mem_req_ready;
    wire [33:0]  mem_req_line;
    wire [511:0] mem_req_wdata;
    wire [0:0]   mem_req_id;
    reg          mem_resp_valid;
    reg  [0:0]   mem_resp_id;
    reg  [511:0] mem_resp_data;
    wire         con_valid, con_ready, exit_valid, sig_valid;
    wire [7:0]   con_data;
    wire [63:0]  exit_code, sig_data;

    rigel_soc #(
        .NCORE(NCORE), .NSLICE(1),
        .L1I_SETS(32), .L1I_WAYS(2), .L1D_SETS(32), .L1D_WAYS(2),
        .L2_SETS(128), .L2_WAYS(2), .L3_SETS(256), .L3_WAYS(2),
        .DRAM_SIZE(MEM_KB * 1024)
    ) u_soc (
        .clk(clk), .rst(rst),
        .mem_req_valid(mem_req_valid), .mem_req_ready(mem_req_ready),
        .mem_req_we(mem_req_we), .mem_req_line(mem_req_line),
        .mem_req_wdata(mem_req_wdata), .mem_req_id(mem_req_id),
        .mem_resp_valid(mem_resp_valid), .mem_resp_id(mem_resp_id),
        .mem_resp_data(mem_resp_data),
        .con_valid(con_valid), .con_data(con_data), .con_ready(con_ready),
        .exit_valid(exit_valid), .exit_code(exit_code),
        .sig_valid(sig_valid), .sig_data(sig_data),
        .dbg_instret(), .dbg_wait()
    );

    // ------------------------------------------------------------------
    // block-RAM main memory: one 64-bit word per cycle, a line in 8 cycles
    // ------------------------------------------------------------------
    reg [63:0] mem [0:MEM_WORDS-1];
    initial $readmemh(HEX, mem);

    localparam M_IDLE = 2'd0, M_WRITE = 2'd1, M_READ = 2'd2, M_RESP = 2'd3;
    reg [1:0]    mst;
    reg [3:0]    mcnt;
    reg [MW-1:0] mbase;
    reg [511:0]  mline;
    reg          mid;
    reg [63:0]   mrdata;

    wire [39:0]  m_off  = {mem_req_line, 6'd0} - 40'h00_8000_0000;
    assign mem_req_ready = (mst == M_IDLE) && !rst;

    always @(posedge clk) begin
        if ((mst == M_WRITE) && (mcnt < 4'd8))
            mem[mbase + mcnt[2:0]] <= mline[mcnt[2:0]*64 +: 64];
        mrdata <= mem[mbase + mcnt[2:0]];
    end

    always @(posedge clk) begin
        mem_resp_valid <= 1'b0;
        if (rst) begin
            mst <= M_IDLE;
        end else begin
            case (mst)
                M_IDLE: if (mem_req_valid) begin
                    mbase <= m_off[MW+2:3];
                    mline <= mem_req_wdata;
                    mid   <= mem_req_id;
                    mcnt  <= 4'd0;
                    mst   <= mem_req_we ? M_WRITE : M_READ;
                end
                M_WRITE: begin
                    mcnt <= mcnt + 4'd1;
                    if (mcnt == 4'd7) mst <= M_IDLE;
                end
                M_READ: begin
                    // the read of word mcnt is issued this cycle and lands in
                    // mrdata next cycle: collect word mcnt-1 now
                    if (mcnt != 4'd0) mline[(mcnt-4'd1)*64 +: 64] <= mrdata;
                    mcnt <= mcnt + 4'd1;
                    if (mcnt == 4'd8) mst <= M_RESP;
                end
                M_RESP: begin
                    mem_resp_valid <= 1'b1;
                    mem_resp_id    <= mid;
                    mem_resp_data  <= mline;
                    mst            <= M_IDLE;
                end
            endcase
        end
    end

    // ------------------------------------------------------------------
    // console -> UART
    // ------------------------------------------------------------------
    wire uart_busy;
    rigel_uart_tx #(.CLK_HZ(CLK_HZ), .BAUD(BAUD)) u_uart (
        .clk(clk), .rst(rst),
        .wr_valid(con_valid), .wr_data(con_data), .wr_ready(con_ready),
        .tx(uart_tx), .busy(uart_busy)
    );

    // ------------------------------------------------------------------
    // LEDs: 0 heartbeat, 1 running, 2 pass, 3 fail, 7:4 exit code / activity
    // ------------------------------------------------------------------
    reg [25:0] hb = 26'd0;
    reg        done, pass;
    reg [3:0]  code;
    always @(posedge clk) begin
        hb <= hb + 26'd1;
        if (rst) begin
            done <= 1'b0; pass <= 1'b0; code <= 4'd0;
        end else if (exit_valid && !done) begin
            done <= 1'b1;
            pass <= (exit_code == 64'd0);
            code <= exit_code[3:0];
        end
    end
    assign led = {done ? code : {uart_busy, 3'b000}, done && !pass, done && pass, !done, hb[25]};
endmodule
