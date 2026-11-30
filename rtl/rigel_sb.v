// ============================================================================
// rigel_sb: per-thread write-combining store buffer (FIFO, N line entries,
// N = power of two).
//
// Each entry covers one 64-byte line with a 64-bit byte mask. Stores retire
// into the buffer in the M stage; a store to the same line as the youngest
// entry is merged into it, so sequential stores (memset, string building,
// function prologues) leave the core as a single line write. Entries drain
// in program order, one at a time, through the core's memory port; a store
// is globally visible once the L3 acknowledges it.
// Loads of the same thread check the buffer: the youngest entry that holds
// any of the requested bytes is forwarded if it holds all of them; any
// other overlap makes the load wait until the buffer has drained.
// IO stores are never merged and carry their data in the dword lane of
// their address.
// ============================================================================
`include "rigel_defs.vh"
module rigel_sb #(
    parameter N      = 4,
    parameter NSLICE = 4
) (
    input  wire                 clk,
    input  wire                 rst,
    // store candidate from the M stage (data/mask positioned in the line)
    input  wire [39:0]          c_addr,
    input  wire [63:0]          c_mask,
    input  wire [511:0]         c_data,
    input  wire                 c_io,
    output wire                 c_ok,
    input  wire                 push,
    // load forwarding check from the M stage
    input  wire [39:0]          f_addr,
    input  wire [7:0]           f_mask,     // bytes needed inside the dword
    output reg                  f_match,
    output reg                  f_cover,
    output reg  [63:0]          f_data,     // the dword at f_addr[5:3]
    // status
    output wire                 empty,
    output wire                 full,
    // drain request (head entry)
    output wire                 mreq_valid,
    output wire [2:0]           mreq_type,
    output wire [39:0]          mreq_addr,
    output wire [511:0]         mreq_data,
    output wire [63:0]          mreq_mask,
    input  wire                 mreq_sent,
    input  wire                 ack,
    output wire                 head_io,
    output wire                 head_poison,
    // coherence invalidations (poison the in-flight head)
    input  wire [NSLICE-1:0]    inv_valid,
    input  wire [NSLICE*34-1:0] inv_line
);
    localparam PW = (N > 1) ? $clog2(N) : 1;

    reg [33:0]   e_line [0:N-1];
    reg [2:0]    e_dw   [0:N-1];    // dword index (only used by IO entries)
    reg [63:0]   e_mask [0:N-1];
    reg          e_io   [0:N-1];
    // entry data lives in a small RAM: read port 0 = head (drain),
    // read port 1 = youngest overlapping entry (load forwarding)
    reg [PW-1:0] head;
    reg [PW:0]   count;
    reg          hsent, hpois;

    wire [PW-1:0] tail  = head + count[PW-1:0];
    wire [PW-1:0] young = head + count[PW-1:0] - 1'b1;

    assign empty = (count == 0);
    assign full  = (count == N);

    // merge into the youngest entry when it holds the same line and is not
    // travelling to memory (already sent, or being sent this very cycle)
    wire can_merge = (count != 0) && !c_io && !e_io[young] &&
                     (e_line[young] == c_addr[39:6]) &&
                     !((count == 1) && (hsent || mreq_sent));
    assign c_ok = can_merge || (count < N);

    // entry data RAM: writing only the stored bytes makes merge a plain write
    reg  [PW-1:0] fidx;
    wire [511:0]  head_line, fwd_line;
    rigel_lutram #(.DEPTH(N), .WIDTH(512), .NBE(64), .NRD(2)) u_data (
        .clk   (clk),
        .raddr ({fidx, head}),
        .rdata ({fwd_line, head_line}),
        .we    (push),
        .waddr (can_merge ? young : tail),
        .wdata (c_data),
        .wbe   (c_mask)
    );

    // head request
    assign mreq_valid = (count != 0) && !hsent;
    assign mreq_type  = e_io[head] ? `RQ_IOWR : `RQ_WR;
    assign mreq_addr  = e_io[head] ? {e_line[head], e_dw[head], 3'b000} : {e_line[head], 6'd0};
    assign mreq_data  = head_line;
    assign mreq_mask  = e_mask[head];
    assign head_io    = e_io[head];

    // invalidation hitting the head line this cycle
    reg inv_head;
    always @(*) begin : invh
        integer p;
        inv_head = 1'b0;
        for (p = 0; p < NSLICE; p = p + 1)
            if (inv_valid[p] && (inv_line[p*34 +: 34] == e_line[head]))
                inv_head = 1'b1;
    end
    assign head_poison = hpois | inv_head;

    // forwarding: youngest entry holding any of the requested bytes
    wire [2:0] f_dw = f_addr[5:3];
    always @(*) begin : fwd
        integer      k;
        reg [PW-1:0] idx;
        reg [7:0]    m;
        reg [63:0]   mk;
        f_match = 1'b0;
        f_cover = 1'b0;
        fidx    = head;
        for (k = 0; k < N; k = k + 1) begin
            idx = head + k;
            mk  = e_mask[idx];
            m   = mk[f_dw*8 +: 8];
            if ((k < count) && !e_io[idx] && (e_line[idx] == f_addr[39:6]) && ((m & f_mask) != 8'd0)) begin
                f_match = 1'b1;
                f_cover = ((m & f_mask) == f_mask);
                fidx    = idx;
            end
        end
        f_data = fwd_line[f_dw*64 +: 64];
    end

    wire do_new = push && !can_merge;

    always @(posedge clk) begin
        if (rst) begin
            head  <= {PW{1'b0}};
            count <= {(PW+1){1'b0}};
            hsent <= 1'b0;
            hpois <= 1'b0;
        end else begin
            if (push) begin                          // data goes to u_data
                if (can_merge) begin
                    e_mask[young] <= e_mask[young] | c_mask;
                end else begin
                    e_line[tail] <= c_addr[39:6];
                    e_dw[tail]   <= c_addr[5:3];
                    e_mask[tail] <= c_mask;
                    e_io[tail]   <= c_io;
                end
            end

            if (mreq_sent) begin
                hsent <= 1'b1;
                hpois <= inv_head;
            end else if (hsent && inv_head) begin
                hpois <= 1'b1;
            end

            if (ack) begin
                head  <= head + 1'b1;
                hsent <= 1'b0;
                hpois <= 1'b0;
            end

            count <= count + (do_new ? 1'b1 : 1'b0) - (ack ? 1'b1 : 1'b0);
        end
    end
endmodule
