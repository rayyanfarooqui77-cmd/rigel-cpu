// ============================================================================
// rigel_core: one Rigel-1 core = 2 hardware threads (harts) sharing a
// 5-stage in-order pipeline (F D X M W) with fine-grained multithreading.
//
//  * Every cycle the fetch stage picks a runnable thread (round robin).
//  * The pipeline never stalls. An instruction that cannot proceed is
//    "replayed": it and the younger instructions of the SAME thread are
//    squashed, the thread's PC is rewound, and (if it must wait for
//    something) the thread sleeps. The other thread keeps the pipeline busy.
//  * Long-latency operations (cache-miss loads, atomics, IO reads, mul/div)
//    put the thread to sleep and write their result later through a separate
//    register-file port. The thread then resumes at the next instruction.
//  * Branches: backward branches and JAL are predicted taken in D; all
//    branches/jumps are resolved in X.
//
// ISA: RV64IMA + Zicsr + Zifencei, machine mode only, with CLINT interrupts.
// ============================================================================
`include "rigel_defs.vh"
module rigel_core #(
    parameter        CORE_ID   = 0,
    parameter        L1I_SETS  = 32,
    parameter        L1I_WAYS  = 2,
    parameter        L1D_SETS  = 32,
    parameter        L1D_WAYS  = 2,
    parameter        SB_N      = 4,
    parameter        NSLICE    = 4,
    parameter [63:0] RESET_PC  = 64'h0000_0000_8000_0000,
    parameter [63:0] DRAM_BASE = 64'h0000_0000_8000_0000,
    parameter [63:0] DRAM_SIZE = 64'h0000_0000_0100_0000
) (
    input  wire                 clk,
    input  wire                 rst,
    // memory port towards the private L2
    output wire                 l2_req_valid,
    input  wire                 l2_req_ready,
    output reg  [2:0]           l2_req_type,
    output reg  [39:0]          l2_req_addr,
    output reg  [511:0]         l2_req_data,
    output reg  [63:0]          l2_req_mask,
    output reg  [4:0]           l2_req_amo,
    output reg                  l2_req_size,
    output reg  [2:0]           l2_req_src,
    input  wire                 l2_resp_valid,
    input  wire [2:0]           l2_resp_src,
    input  wire [511:0]         l2_resp_data,
    // coherence invalidations (one port per L3 slice)
    input  wire [NSLICE-1:0]    inv_valid,
    input  wire [NSLICE*34-1:0] inv_line,
    // interrupts and time from the CLINT
    input  wire [1:0]           msip,
    input  wire [1:0]           mtip,
    input  wire [63:0]          mtime,
    // debug
    output wire [127:0]         dbg_instret,
    output wire [11:0]          dbg_wait
);
    `include "rigel_funcs.vh"

    localparam [63:0] HART_BASE = CORE_ID * 2;

    localparam ALU_ADD = 4'd0, ALU_SUB = 4'd1, ALU_SLL = 4'd2, ALU_SLT = 4'd3,
               ALU_SLTU = 4'd4, ALU_XOR = 4'd5, ALU_SRL = 4'd6, ALU_SRA = 4'd7,
               ALU_OR = 4'd8, ALU_AND = 4'd9;

    localparam DM_LOAD = 2'd0, DM_AMO = 2'd1, DM_IORD = 2'd2;

    function f_is_dram;
        input [63:0] a;
        begin
            f_is_dram = (a >= DRAM_BASE) && (a < (DRAM_BASE + DRAM_SIZE));
        end
    endfunction

    function f_is_io;
        input [63:0] a;
        begin
            f_is_io = (a[63:16] == 48'h0000_0000_0200) ||      // CLINT
                      (a[63:12] == 52'h0_0000_0001_0000);      // SYSCTRL
        end
    endfunction

    function [63:0] alu_f;
        input [3:0]  op;
        input        w;
        input [63:0] a;
        input [63:0] b;
        reg   [63:0] r;
        reg   [5:0]  sh;
        begin
            sh = w ? {1'b0, b[4:0]} : b[5:0];
            case (op)
                ALU_ADD:  r = a + b;
                ALU_SUB:  r = a - b;
                ALU_SLL:  r = a << sh;
                ALU_SLT:  r = {63'd0, ($signed(a) < $signed(b))};
                ALU_SLTU: r = {63'd0, (a < b)};
                ALU_XOR:  r = a ^ b;
                ALU_SRL:  begin
                    if (w) r = {32'd0, a[31:0]} >> sh;
                    else   r = a >> sh;
                end
                ALU_SRA:  begin
                    if (w) r = $signed({{32{a[31]}}, a[31:0]}) >>> sh;
                    else   r = $signed(a) >>> sh;
                end
                ALU_OR:   r = a | b;
                ALU_AND:  r = a & b;
                default:  r = a + b;
            endcase
            alu_f = w ? {{32{r[31]}}, r[31:0]} : r;
        end
    endfunction

    function inv_hits;
        input [33:0]          ln;
        input [NSLICE-1:0]    iv;
        input [NSLICE*34-1:0] il;
        integer p;
        begin
            inv_hits = 1'b0;
            for (p = 0; p < NSLICE; p = p + 1)
                if (iv[p] && (il[p*34 +: 34] == ln)) inv_hits = 1'b1;
        end
    endfunction

    // ======================================================================
    // Thread state
    // ======================================================================
    reg  [63:0] pc0, pc1;
    reg  [1:0]  w_imiss, w_resp, w_sbsp, w_sbem, w_mdu, w_irq;
    wire [1:0]  runnable = ~(w_imiss | w_resp | w_sbsp | w_sbem | w_mdu | w_irq);
    reg         last_tid;

    assign dbg_wait = {w_irq, w_mdu, w_sbem, w_sbsp, w_resp, w_imiss};

    // forward declarations of stage registers
    reg         f_valid, f_tid, f_fault;
    reg  [63:0] f_pc;
    reg         d_valid, d_tid, d_fault;
    reg  [63:0] d_pc;
    reg  [31:0] d_instr;
    reg         x_valid, x_tid, x_fault, x_ill, x_pred;
    reg  [63:0] x_pc, x_imm, x_rs1v, x_rs2v;
    reg  [31:0] x_instr;
    reg  [4:0]  x_rd, x_rs1, x_rs2;
    reg         x_wen, x_aw, x_apc, x_azero, x_bimm, x_use1, x_use2;
    reg  [3:0]  x_alu;
    reg         x_load, x_store, x_amo, x_br, x_jal, x_jalr, x_csr, x_mdu;
    reg         x_fence, x_fencei, x_ecall, x_ebreak, x_mret, x_wfi;
    reg         m_valid, m_tid, m_wen, m_load, m_store, m_amo, m_io, m_fence, m_fencei;
    reg  [63:0] m_pc, m_result, m_addr, m_sdata, m_rs2;
    reg  [31:0] m_instr;
    reg  [4:0]  m_rd;
    reg  [7:0]  m_smask;
    reg         w_valid, w_tid, w_wen;
    reg  [63:0] w_pc, w_data;
    reg  [31:0] w_instr;
    reg  [4:0]  w_rd;

    // ======================================================================
    // Fetch request (thread select). Uses registered state only.
    // ======================================================================
    wire        ic_ready, dc_ready;                 // cache reset sweeps done
    wire        fq_valid = (|runnable) && !rst && ic_ready && dc_ready;
    wire        fq_tid   = (runnable == 2'b11) ? ~last_tid : runnable[1];
    wire [63:0] fq_pc    = fq_tid ? pc1 : pc0;

    // ======================================================================
    // L1 instruction cache
    // ======================================================================
    wire        ic_hit;
    wire [31:0] ic_instr;
    wire [1:0]  ic_mreq_valid;
    wire [67:0] ic_mreq_line;
    wire [1:0]  ic_mreq_sent;
    wire        ic_flush;
    wire        f_ev;
    wire        rsp_if, rsp_dm, rsp_sb;
    wire        rsp_t = l2_resp_src[0];
    wire [63:0] stat_imiss;

    rigel_l1i #(.SETS(L1I_SETS), .WAYS(L1I_WAYS)) u_l1i (
        .clk        (clk),
        .rst        (rst),
        .lk_pc      (fq_pc),
        .f_hit      (ic_hit),
        .f_instr    (ic_instr),
        .miss_valid (f_ev),
        .miss_tid   (f_tid),
        .miss_pc    (f_pc),
        .mreq_valid (ic_mreq_valid),
        .mreq_line  (ic_mreq_line),
        .mreq_sent  (ic_mreq_sent),
        .fill_valid (rsp_if),
        .fill_tid   (rsp_t),
        .fill_data  (l2_resp_data),
        .flush      (ic_flush),
        .ready      (ic_ready),
        .stat_miss  (stat_imiss)
    );

    // ======================================================================
    // Stage events. Older stages win: M > X > D > F.
    // ======================================================================
    wire        m_ev;  wire [63:0] m_tgt;
    wire        x_ev;  wire [63:0] x_tgt;
    wire        d_ev;  wire [63:0] d_tgt;

    wire [1:0] ev_m = {m_ev &  m_tid, m_ev & ~m_tid};
    wire [1:0] ev_x = {x_ev &  x_tid, x_ev & ~x_tid};
    wire [1:0] ev_d = {d_ev &  d_tid, d_ev & ~d_tid};
    wire [1:0] ev_f = {f_ev &  f_tid, f_ev & ~f_tid};
    wire [1:0] redir = ev_m | ev_x | ev_d | ev_f;
    wire [1:0] kill_f_t = ev_m | ev_x | ev_d;

    wire [63:0] rpc0 = ev_m[0] ? m_tgt : ev_x[0] ? x_tgt : ev_d[0] ? d_tgt : f_pc;
    wire [63:0] rpc1 = ev_m[1] ? m_tgt : ev_x[1] ? x_tgt : ev_d[1] ? d_tgt : f_pc;

    // ======================================================================
    // F stage
    // ======================================================================
    wire f_kill = kill_f_t[f_tid];
    wire f_live = f_valid && !f_kill;
    assign f_ev = f_live && !f_fault && !ic_hit;          // I-cache miss

    // ======================================================================
    // D stage: decode
    // ======================================================================
    wire [6:0]  op   = d_instr[6:0];
    wire [4:0]  drd  = d_instr[11:7];
    wire [2:0]  df3  = d_instr[14:12];
    wire [4:0]  drs1 = d_instr[19:15];
    wire [4:0]  drs2 = d_instr[24:20];
    wire [6:0]  df7  = d_instr[31:25];
    wire [4:0]  df5  = d_instr[31:27];
    wire [63:0] imm_i = {{52{d_instr[31]}}, d_instr[31:20]};
    wire [63:0] imm_s = {{52{d_instr[31]}}, d_instr[31:25], d_instr[11:7]};
    wire [63:0] imm_b = {{51{d_instr[31]}}, d_instr[31], d_instr[7], d_instr[30:25], d_instr[11:8], 1'b0};
    wire [63:0] imm_u = {{32{d_instr[31]}}, d_instr[31:12], 12'd0};
    wire [63:0] imm_j = {{43{d_instr[31]}}, d_instr[31], d_instr[19:12], d_instr[20], d_instr[30:21], 1'b0};

    reg        dc_ill, dc_wen, dc_use1, dc_use2, dc_aw, dc_apc, dc_azero, dc_bimm;
    reg [3:0]  dc_alu;
    reg [63:0] dc_imm;
    reg        dc_load, dc_store, dc_amo, dc_br, dc_jal, dc_jalr, dc_csr, dc_mdu;
    reg        dc_fence, dc_fencei, dc_ecall, dc_ebreak, dc_mret, dc_wfi;

    wire amo_f5_ok = (df5 == `AMO_ADD) || (df5 == `AMO_SWAP) || (df5 == `AMO_LR) ||
                     (df5 == `AMO_SC)  || (df5 == `AMO_XOR)  || (df5 == `AMO_OR) ||
                     (df5 == `AMO_AND) || (df5 == `AMO_MIN)  || (df5 == `AMO_MAX) ||
                     (df5 == `AMO_MINU)|| (df5 == `AMO_MAXU);

    always @(*) begin
        dc_ill = 1'b0; dc_wen = 1'b0; dc_use1 = 1'b0; dc_use2 = 1'b0;
        dc_aw = 1'b0; dc_apc = 1'b0; dc_azero = 1'b0; dc_bimm = 1'b0;
        dc_alu = ALU_ADD; dc_imm = 64'd0;
        dc_load = 1'b0; dc_store = 1'b0; dc_amo = 1'b0; dc_br = 1'b0;
        dc_jal = 1'b0; dc_jalr = 1'b0; dc_csr = 1'b0; dc_mdu = 1'b0;
        dc_fence = 1'b0; dc_fencei = 1'b0; dc_ecall = 1'b0; dc_ebreak = 1'b0;
        dc_mret = 1'b0; dc_wfi = 1'b0;
        case (op)
            7'b0110111: begin                                   // LUI
                dc_wen = 1'b1; dc_azero = 1'b1; dc_bimm = 1'b1; dc_imm = imm_u;
            end
            7'b0010111: begin                                   // AUIPC
                dc_wen = 1'b1; dc_apc = 1'b1; dc_bimm = 1'b1; dc_imm = imm_u;
            end
            7'b1101111: begin                                   // JAL
                dc_wen = 1'b1; dc_jal = 1'b1; dc_imm = imm_j;
            end
            7'b1100111: begin                                   // JALR
                if (df3 == 3'b000) begin
                    dc_wen = 1'b1; dc_jalr = 1'b1; dc_use1 = 1'b1; dc_imm = imm_i;
                end else dc_ill = 1'b1;
            end
            7'b1100011: begin                                   // BRANCH
                if (df3 == 3'b010 || df3 == 3'b011) dc_ill = 1'b1;
                else begin
                    dc_br = 1'b1; dc_use1 = 1'b1; dc_use2 = 1'b1; dc_imm = imm_b;
                end
            end
            7'b0000011: begin                                   // LOAD
                if (df3 == 3'b111) dc_ill = 1'b1;
                else begin
                    dc_load = 1'b1; dc_wen = 1'b1; dc_use1 = 1'b1; dc_imm = imm_i;
                end
            end
            7'b0100011: begin                                   // STORE
                if (df3[2]) dc_ill = 1'b1;
                else begin
                    dc_store = 1'b1; dc_use1 = 1'b1; dc_use2 = 1'b1; dc_imm = imm_s;
                end
            end
            7'b0010011: begin                                   // OP-IMM
                dc_wen = 1'b1; dc_use1 = 1'b1; dc_bimm = 1'b1; dc_imm = imm_i;
                case (df3)
                    3'b000: dc_alu = ALU_ADD;
                    3'b010: dc_alu = ALU_SLT;
                    3'b011: dc_alu = ALU_SLTU;
                    3'b100: dc_alu = ALU_XOR;
                    3'b110: dc_alu = ALU_OR;
                    3'b111: dc_alu = ALU_AND;
                    3'b001: begin
                        dc_alu = ALU_SLL;
                        if (d_instr[31:26] != 6'b000000) dc_ill = 1'b1;
                    end
                    default: begin                              // 3'b101
                        if (d_instr[31:26] == 6'b000000)      dc_alu = ALU_SRL;
                        else if (d_instr[31:26] == 6'b010000) dc_alu = ALU_SRA;
                        else dc_ill = 1'b1;
                    end
                endcase
            end
            7'b0011011: begin                                   // OP-IMM-32
                dc_wen = 1'b1; dc_use1 = 1'b1; dc_bimm = 1'b1; dc_imm = imm_i; dc_aw = 1'b1;
                case (df3)
                    3'b000: dc_alu = ALU_ADD;
                    3'b001: begin
                        dc_alu = ALU_SLL;
                        if (df7 != 7'b0000000) dc_ill = 1'b1;
                    end
                    3'b101: begin
                        if (df7 == 7'b0000000)      dc_alu = ALU_SRL;
                        else if (df7 == 7'b0100000) dc_alu = ALU_SRA;
                        else dc_ill = 1'b1;
                    end
                    default: dc_ill = 1'b1;
                endcase
            end
            7'b0110011: begin                                   // OP
                dc_wen = 1'b1; dc_use1 = 1'b1; dc_use2 = 1'b1;
                if (df7 == 7'b0000001) dc_mdu = 1'b1;
                else if (df7 == 7'b0000000) begin
                    case (df3)
                        3'b000: dc_alu = ALU_ADD;
                        3'b001: dc_alu = ALU_SLL;
                        3'b010: dc_alu = ALU_SLT;
                        3'b011: dc_alu = ALU_SLTU;
                        3'b100: dc_alu = ALU_XOR;
                        3'b101: dc_alu = ALU_SRL;
                        3'b110: dc_alu = ALU_OR;
                        default: dc_alu = ALU_AND;
                    endcase
                end else if (df7 == 7'b0100000) begin
                    if (df3 == 3'b000)      dc_alu = ALU_SUB;
                    else if (df3 == 3'b101) dc_alu = ALU_SRA;
                    else dc_ill = 1'b1;
                end else dc_ill = 1'b1;
            end
            7'b0111011: begin                                   // OP-32
                dc_wen = 1'b1; dc_use1 = 1'b1; dc_use2 = 1'b1; dc_aw = 1'b1;
                if (df7 == 7'b0000001) begin
                    if (df3 == 3'b000 || df3[2]) dc_mdu = 1'b1;
                    else dc_ill = 1'b1;
                end else if (df7 == 7'b0000000) begin
                    if (df3 == 3'b000)      dc_alu = ALU_ADD;
                    else if (df3 == 3'b001) dc_alu = ALU_SLL;
                    else if (df3 == 3'b101) dc_alu = ALU_SRL;
                    else dc_ill = 1'b1;
                end else if (df7 == 7'b0100000) begin
                    if (df3 == 3'b000)      dc_alu = ALU_SUB;
                    else if (df3 == 3'b101) dc_alu = ALU_SRA;
                    else dc_ill = 1'b1;
                end else dc_ill = 1'b1;
            end
            7'b0001111: begin                                   // MISC-MEM
                if (df3 == 3'b000)      dc_fence  = 1'b1;
                else if (df3 == 3'b001) dc_fencei = 1'b1;
                else dc_ill = 1'b1;
            end
            7'b1110011: begin                                   // SYSTEM
                if (df3 == 3'b000) begin
                    if (d_instr == 32'h0000_0073)      dc_ecall  = 1'b1;
                    else if (d_instr == 32'h0010_0073) dc_ebreak = 1'b1;
                    else if (d_instr == 32'h3020_0073) dc_mret   = 1'b1;
                    else if (d_instr == 32'h1050_0073) dc_wfi    = 1'b1;
                    else dc_ill = 1'b1;
                end else if (df3 == 3'b100) dc_ill = 1'b1;
                else begin
                    dc_csr = 1'b1; dc_wen = 1'b1; dc_use1 = ~df3[2];
                end
            end
            7'b0101111: begin                                   // AMO
                if ((df3 == 3'b010 || df3 == 3'b011) && amo_f5_ok &&
                    !((df5 == `AMO_LR) && (drs2 != 5'd0))) begin
                    dc_amo = 1'b1; dc_wen = 1'b1; dc_use1 = 1'b1;
                    dc_use2 = (df5 != `AMO_LR);
                end else dc_ill = 1'b1;
            end
            default: dc_ill = 1'b1;
        endcase
        if (drd == 5'd0) dc_wen = 1'b0;
    end

    // register file: 2 threads x 32 registers, 2 read / 3 write ports
    reg  [63:0] rf [0:63];
    wire        w_wr  = w_valid && w_wen && (w_rd != 5'd0);
    wire [63:0] rf_r1 = (drs1 == 5'd0) ? 64'd0 :
                        (w_wr && (w_tid == d_tid) && (w_rd == drs1)) ? w_data : rf[{d_tid, drs1}];
    wire [63:0] rf_r2 = (drs2 == 5'd0) ? 64'd0 :
                        (w_wr && (w_tid == d_tid) && (w_rd == drs2)) ? w_data : rf[{d_tid, drs2}];

    // hazards and early redirects
    wire d_kill   = ev_m[d_tid] | ev_x[d_tid];
    wire d_live   = d_valid && !d_kill;
    wire x_memrd  = x_valid && (x_load || x_amo) && (x_rd != 5'd0);
    wire d_lu     = x_memrd && (x_tid == d_tid) &&
                    ((dc_use1 && (drs1 == x_rd)) || (dc_use2 && (drs2 == x_rd)));
    wire d_replay   = d_live && d_lu;
    wire d_pred_jal = d_live && !d_lu && !d_fault && dc_jal;
    wire d_pred_br  = d_live && !d_lu && !d_fault && dc_br && imm_b[63];
    assign d_ev  = d_replay || d_pred_jal || d_pred_br;
    assign d_tgt = d_replay ? d_pc : (d_pred_jal ? (d_pc + imm_j) : (d_pc + imm_b));

    // ======================================================================
    // X stage: execute
    // ======================================================================
    wire [2:0]  x_f3 = x_instr[14:12];
    wire [4:0]  x_f5 = x_instr[31:27];
    wire        x_kill = ev_m[x_tid];
    wire        x_live = x_valid && !x_kill;

    wire fw1_m = m_valid && (m_tid == x_tid) && m_wen && (m_rd == x_rs1);
    wire fw1_w = w_valid && (w_tid == x_tid) && w_wen && (w_rd == x_rs1);
    wire fw2_m = m_valid && (m_tid == x_tid) && m_wen && (m_rd == x_rs2);
    wire fw2_w = w_valid && (w_tid == x_tid) && w_wen && (w_rd == x_rs2);
    wire [63:0] xa = (x_rs1 == 5'd0) ? 64'd0 : fw1_m ? m_result : fw1_w ? w_data : x_rs1v;
    wire [63:0] xb = (x_rs2 == 5'd0) ? 64'd0 : fw2_m ? m_result : fw2_w ? w_data : x_rs2v;

    wire [63:0] alu_a = x_apc ? x_pc : (x_azero ? 64'd0 : xa);
    wire [63:0] alu_b = x_bimm ? x_imm : xb;
    wire [63:0] alu_y = alu_f(x_alu, x_aw, alu_a, alu_b);

    reg br_take;
    always @(*) begin
        case (x_f3)
            3'b000:  br_take = (xa == xb);
            3'b001:  br_take = (xa != xb);
            3'b100:  br_take = ($signed(xa) <  $signed(xb));
            3'b101:  br_take = ($signed(xa) >= $signed(xb));
            3'b110:  br_take = (xa <  xb);
            3'b111:  br_take = (xa >= xb);
            default: br_take = 1'b0;
        endcase
    end
    wire [63:0] x_pc4    = x_pc + 64'd4;
    wire [63:0] br_tgt   = x_pc + x_imm;
    wire [63:0] jalr_tgt = (xa + x_imm) & ~64'd1;

    // memory address and checks
    wire [63:0] ea      = xa + x_imm;
    wire        ea_dram = f_is_dram(ea);
    wire        ea_io   = f_is_io(ea);
    wire [1:0]  msz     = x_amo ? {1'b1, x_f3[0]} : x_f3[1:0];
    wire        mis     = ((msz == 2'd1) && ea[0]) ||
                          ((msz == 2'd2) && (ea[1:0] != 2'd0)) ||
                          ((msz == 2'd3) && (ea[2:0] != 3'd0));

    // CSRs (per thread)
    reg  [1:0]  st_mie, st_mpie, ie_msie, ie_mtie, ie_meie;
    reg  [63:0] r_mtvec    [0:1];
    reg  [63:0] r_mscratch [0:1];
    reg  [63:0] r_mepc     [0:1];
    reg  [63:0] r_mcause   [0:1];
    reg  [63:0] r_mtval    [0:1];
    reg  [63:0] r_mcycle   [0:1];
    reg  [63:0] r_minstret [0:1];

    assign dbg_instret = {r_minstret[1], r_minstret[0]};

    wire [11:0] csr_a     = x_instr[31:20];
    wire [63:0] mstatus_v = {51'd0, 2'b11, 3'd0, st_mpie[x_tid], 3'd0, st_mie[x_tid], 3'd0};
    wire [63:0] mie_v     = {52'd0, ie_meie[x_tid], 3'd0, ie_mtie[x_tid], 3'd0, ie_msie[x_tid], 3'd0};
    wire [63:0] mip_v     = {52'd0, 1'b0, 3'd0, mtip[x_tid], 3'd0, msip[x_tid], 3'd0};

    reg [63:0] csr_rv;
    reg        csr_ok;
    always @(*) begin
        csr_ok = 1'b1;
        case (csr_a)
            12'h300: csr_rv = mstatus_v;
            12'h301: csr_rv = 64'h8000_0000_0000_1101;       // misa: RV64 I M A
            12'h304: csr_rv = mie_v;
            12'h305: csr_rv = r_mtvec[x_tid];
            12'h340: csr_rv = r_mscratch[x_tid];
            12'h341: csr_rv = r_mepc[x_tid];
            12'h342: csr_rv = r_mcause[x_tid];
            12'h343: csr_rv = r_mtval[x_tid];
            12'h344: csr_rv = mip_v;
            12'hB00: csr_rv = r_mcycle[x_tid];
            12'hB02: csr_rv = r_minstret[x_tid];
            12'hC00: csr_rv = r_mcycle[x_tid];
            12'hC01: csr_rv = mtime;
            12'hC02: csr_rv = r_minstret[x_tid];
            12'hF11: csr_rv = 64'd0;                         // mvendorid
            12'hF12: csr_rv = 64'd0;                         // marchid
            12'hF13: csr_rv = 64'd1;                         // mimpid: generation 1
            12'hF14: csr_rv = HART_BASE + x_tid;             // mhartid
            12'hF15: csr_rv = 64'd0;                         // mconfigptr
            default: begin csr_rv = 64'd0; csr_ok = 1'b0; end
        endcase
    end
    wire        csr_we  = x_csr && ((x_f3[1:0] == 2'b01) || (x_rs1 != 5'd0));
    wire [63:0] csr_src = x_f3[2] ? {59'd0, x_rs1} : xa;
    wire [63:0] csr_nv  = (x_f3[1:0] == 2'b01) ? csr_src :
                          (x_f3[1:0] == 2'b10) ? (csr_rv | csr_src) : (csr_rv & ~csr_src);
    wire        csr_ill = x_csr && (!csr_ok || (csr_we && (csr_a[11:10] == 2'b11)));

    // interrupts
    wire [1:0]  pend_msi = msip & ie_msie;
    wire [1:0]  pend_mti = mtip & ie_mtie;
    wire [1:0]  pend_any = pend_msi | pend_mti;
    wire        x_irq    = st_mie[x_tid] && pend_any[x_tid];
    wire [63:0] irq_cause = pend_msi[x_tid] ? {1'b1, 63'd3} : {1'b1, 63'd7};

    // trap selection
    reg        x_trap;
    reg [63:0] x_cause, x_tval;
    always @(*) begin
        x_trap = 1'b1; x_cause = 64'd0; x_tval = 64'd0;
        if (x_irq)                                     x_cause = irq_cause;
        else if (x_fault)                     begin x_cause = 64'd1;  x_tval = x_pc;  end
        else if (x_ill || csr_ill)            begin x_cause = 64'd2;  x_tval = {32'd0, x_instr}; end
        else if (x_ecall)                              x_cause = 64'd11;
        else if (x_ebreak)                    begin x_cause = 64'd3;  x_tval = x_pc;  end
        else if (x_jal && br_tgt[1])          begin x_cause = 64'd0;  x_tval = br_tgt; end
        else if (x_jalr && jalr_tgt[1])       begin x_cause = 64'd0;  x_tval = jalr_tgt; end
        else if (x_br && br_take && br_tgt[1]) begin x_cause = 64'd0; x_tval = br_tgt; end
        else if (x_load && mis)               begin x_cause = 64'd4;  x_tval = ea; end
        else if (x_load && !ea_dram && !ea_io) begin x_cause = 64'd5; x_tval = ea; end
        else if ((x_store || x_amo) && mis)   begin x_cause = 64'd6;  x_tval = ea; end
        else if (x_store && !ea_dram && !ea_io) begin x_cause = 64'd7; x_tval = ea; end
        else if (x_amo && !ea_dram)           begin x_cause = 64'd7;  x_tval = ea; end
        else x_trap = 1'b0;
    end

    // multiply / divide unit
    wire        mdu_busy, mdu_rv, mdu_rt;
    wire [4:0]  mdu_rrd;
    wire [63:0] mdu_rdata;

    // X-stage events
    reg        x_ev_r, x_self, x_set_resp, x_set_mdu, x_set_irq, x_mdu_go;
    reg [63:0] x_tgt_r;
    always @(*) begin
        x_ev_r = 1'b0; x_self = 1'b0; x_set_resp = 1'b0; x_set_mdu = 1'b0;
        x_set_irq = 1'b0; x_mdu_go = 1'b0; x_tgt_r = x_pc4;
        if (x_trap) begin
            x_ev_r = 1'b1; x_self = 1'b1; x_tgt_r = r_mtvec[x_tid];
        end else if (x_mret) begin
            x_ev_r = 1'b1; x_tgt_r = r_mepc[x_tid];
        end else if (x_mdu) begin
            x_ev_r = 1'b1; x_self = 1'b1;
            if (!mdu_busy) begin x_mdu_go = 1'b1; x_set_resp = 1'b1; x_tgt_r = x_pc4; end
            else           begin x_set_mdu = 1'b1; x_tgt_r = x_pc; end
        end else if (x_jalr) begin
            x_ev_r = 1'b1; x_tgt_r = jalr_tgt;
        end else if (x_br && (br_take != x_pred)) begin
            x_ev_r = 1'b1; x_tgt_r = br_take ? br_tgt : x_pc4;
        end else if (x_wfi && !pend_any[x_tid]) begin
            x_ev_r = 1'b1; x_set_irq = 1'b1; x_tgt_r = x_pc4;
        end
    end
    assign x_ev  = x_live && x_ev_r;
    assign x_tgt = x_tgt_r;

    wire mdu_go = x_live && x_mdu_go;

    rigel_mdu u_mdu (
        .clk        (clk),
        .rst        (rst),
        .req_valid  (mdu_go),
        .req_f3     (x_f3),
        .req_w      (x_aw),
        .req_a      (xa),
        .req_b      (xb),
        .req_tid    (x_tid),
        .req_rd     (x_rd),
        .busy       (mdu_busy),
        .resp_valid (mdu_rv),
        .resp_tid   (mdu_rt),
        .resp_rd    (mdu_rrd),
        .resp_data  (mdu_rdata)
    );

    wire csr_wr_live = x_live && !x_trap && x_csr && csr_we;

    // ======================================================================
    // M stage: data cache, store buffers, atomics, IO
    // ======================================================================
    wire [2:0]  m_f3    = m_instr[14:12];
    wire [4:0]  m_f5    = m_instr[31:27];
    wire [7:0]   m_lmask = rg_size_mask(m_f3[1:0], m_addr[2:0]);
    // store data and byte mask positioned inside the 64-byte line
    wire [511:0] m_ldata = {448'd0, m_sdata} << {m_addr[5:3], 6'd0};
    wire [63:0]  m_lsmask = {56'd0, m_smask} << {m_addr[5:3], 3'd0};

    // L1 data cache
    wire        dc_hit;
    wire [63:0] dc_dword;
    wire        dc_fill;
    wire         dc_upd, dc_upd_inval;
    wire [39:0]  dc_upd_addr;
    wire [511:0] dc_upd_data;
    wire [63:0]  dc_upd_mask;

    // D-MSHRs (one per thread)
    reg  [1:0]  dm_v, dm_sent, dm_pois;
    reg  [1:0]  dm_type0, dm_type1;
    reg  [63:0] dm_addr0, dm_addr1;
    reg  [4:0]  dm_rd0, dm_rd1;
    reg  [2:0]  dm_f30, dm_f31;
    reg  [4:0]  dm_f50, dm_f51;
    reg  [63:0] dm_wd0, dm_wd1;
    reg  [63:0] dm_pc0, dm_pc1;
    reg  [31:0] dm_ins0, dm_ins1;

    wire [63:0] rt_addr = rsp_t ? dm_addr1 : dm_addr0;
    wire [1:0]  rt_type = rsp_t ? dm_type1 : dm_type0;
    wire [2:0]  rt_f3   = rsp_t ? dm_f31   : dm_f30;
    wire [4:0]  lw_rd   = rsp_t ? dm_rd1   : dm_rd0;
    wire [63:0] rsp_dw  = l2_resp_data[rt_addr[5:3]*64 +: 64];
    wire [63:0] lw_data = (rt_type == DM_LOAD) ? rg_load_format(rsp_dw, rt_addr[2:0], rt_f3) :
                          (rt_type == DM_IORD) ? rg_load_format(l2_resp_data[63:0], rt_addr[2:0], rt_f3) :
                          l2_resp_data[63:0];
    wire        lw_valid = rsp_dm;
    wire        rt_inv_now = inv_hits(rt_addr[39:6], inv_valid, inv_line);
    assign      dc_fill  = rsp_dm && (rt_type == DM_LOAD) && !dm_pois[rsp_t] && !rt_inv_now;

    // store buffers (one per thread)
    wire [1:0]  sb_cok, sb_fmatch, sb_fcover, sb_empty, sb_full, sb_mreq_valid, sb_head_io, sb_head_pois;
    wire [63:0] sb_fdata0, sb_fdata1;
    wire [2:0]  sb_mt0, sb_mt1;
    wire [39:0] sb_ma0, sb_ma1;
    wire [511:0] sb_md0, sb_md1;
    wire [63:0]  sb_mm0, sb_mm1;
    wire [1:0]  sb_sent;
    wire [1:0]  sb_ack = {rsp_sb & rsp_t, rsp_sb & ~rsp_t};
    reg         m_push;

    rigel_sb #(.N(SB_N), .NSLICE(NSLICE)) u_sb0 (
        .clk(clk), .rst(rst),
        .c_addr(m_addr[39:0]), .c_mask(m_lsmask), .c_data(m_ldata), .c_io(m_io),
        .c_ok(sb_cok[0]), .push(m_push && !m_tid),
        .f_addr(m_addr[39:0]), .f_mask(m_lmask),
        .f_match(sb_fmatch[0]), .f_cover(sb_fcover[0]), .f_data(sb_fdata0),
        .empty(sb_empty[0]), .full(sb_full[0]),
        .mreq_valid(sb_mreq_valid[0]), .mreq_type(sb_mt0), .mreq_addr(sb_ma0),
        .mreq_data(sb_md0), .mreq_mask(sb_mm0), .mreq_sent(sb_sent[0]),
        .ack(sb_ack[0]), .head_io(sb_head_io[0]), .head_poison(sb_head_pois[0]),
        .inv_valid(inv_valid), .inv_line(inv_line)
    );
    rigel_sb #(.N(SB_N), .NSLICE(NSLICE)) u_sb1 (
        .clk(clk), .rst(rst),
        .c_addr(m_addr[39:0]), .c_mask(m_lsmask), .c_data(m_ldata), .c_io(m_io),
        .c_ok(sb_cok[1]), .push(m_push && m_tid),
        .f_addr(m_addr[39:0]), .f_mask(m_lmask),
        .f_match(sb_fmatch[1]), .f_cover(sb_fcover[1]), .f_data(sb_fdata1),
        .empty(sb_empty[1]), .full(sb_full[1]),
        .mreq_valid(sb_mreq_valid[1]), .mreq_type(sb_mt1), .mreq_addr(sb_ma1),
        .mreq_data(sb_md1), .mreq_mask(sb_mm1), .mreq_sent(sb_sent[1]),
        .ack(sb_ack[1]), .head_io(sb_head_io[1]), .head_poison(sb_head_pois[1]),
        .inv_valid(inv_valid), .inv_line(inv_line)
    );

    assign dc_upd       = rsp_sb && !sb_head_io[rsp_t];
    assign dc_upd_inval = sb_head_pois[rsp_t];
    assign dc_upd_addr  = rsp_t ? sb_ma1 : sb_ma0;
    assign dc_upd_data  = rsp_t ? sb_md1 : sb_md0;
    assign dc_upd_mask  = rsp_t ? sb_mm1 : sb_mm0;

    rigel_l1d #(.SETS(L1D_SETS), .WAYS(L1D_WAYS), .NSLICE(NSLICE)) u_l1d (
        .clk        (clk),
        .rst        (rst),
        .lk_addr    (ea[39:0]),
        .m_hit      (dc_hit),
        .m_dword    (dc_dword),
        .fill_valid (dc_fill),
        .fill_line  (rt_addr[39:6]),
        .fill_data  (l2_resp_data),
        .upd_valid  (dc_upd),
        .upd_inval  (dc_upd_inval),
        .upd_addr   (dc_upd_addr),
        .upd_data   (dc_upd_data),
        .upd_mask   (dc_upd_mask),
        .inv_valid  (inv_valid),
        .inv_line   (inv_line),
        .ready      (dc_ready)
    );

    // values for the M-stage thread
    wire        s_cok    = sb_cok[m_tid];
    wire        s_fmatch = sb_fmatch[m_tid];
    wire        s_fcover = sb_fcover[m_tid];
    wire [63:0] s_fdata  = m_tid ? sb_fdata1 : sb_fdata0;
    wire        s_empty  = sb_empty[m_tid];

    // LR reservation, tracked per thread in the core (the L3 tracks writers)
    reg  [1:0]  lr_v;
    reg  [33:0] lr_line0, lr_line1;
    wire [33:0] m_lr_line = m_tid ? lr_line1 : lr_line0;

    // M-stage events
    reg        m_ev_r, m_self, m_set_resp, m_set_sbsp, m_set_sbem;
    reg        m_dm_alloc, m_fencei_go, m_lr_set, m_lr_clr, m_sc_fail;
    reg [1:0]  m_dm_type;
    reg [63:0] m_ld_val, m_tgt_r;
    always @(*) begin
        m_ev_r = 1'b0; m_self = 1'b0; m_set_resp = 1'b0; m_set_sbsp = 1'b0; m_set_sbem = 1'b0;
        m_push = 1'b0; m_dm_alloc = 1'b0; m_dm_type = DM_LOAD; m_fencei_go = 1'b0;
        m_lr_set = 1'b0; m_lr_clr = 1'b0; m_sc_fail = 1'b0;
        m_ld_val = 64'd0; m_tgt_r = m_pc + 64'd4;
        if (m_valid) begin
            if (m_load && !m_io) begin
                if (s_fmatch && !s_fcover) begin
                    m_ev_r = 1'b1; m_self = 1'b1; m_set_sbem = 1'b1; m_tgt_r = m_pc;
                end else if (s_fmatch) begin
                    m_ld_val = rg_load_format(s_fdata, m_addr[2:0], m_f3);
                end else if (dc_hit) begin
                    m_ld_val = rg_load_format(dc_dword, m_addr[2:0], m_f3);
                end else begin
                    m_ev_r = 1'b1; m_self = 1'b1; m_set_resp = 1'b1;
                    m_dm_alloc = 1'b1; m_dm_type = DM_LOAD;
                end
            end else if (m_load) begin                       // uncached IO load
                if (!s_empty) begin
                    m_ev_r = 1'b1; m_self = 1'b1; m_set_sbem = 1'b1; m_tgt_r = m_pc;
                end else begin
                    m_ev_r = 1'b1; m_self = 1'b1; m_set_resp = 1'b1;
                    m_dm_alloc = 1'b1; m_dm_type = DM_IORD;
                end
            end else if (m_store) begin
                if (s_cok) m_push = 1'b1;
                else begin
                    m_ev_r = 1'b1; m_self = 1'b1; m_set_sbsp = 1'b1; m_tgt_r = m_pc;
                end
            end else if (m_amo) begin
                if (!s_empty) begin
                    m_ev_r = 1'b1; m_self = 1'b1; m_set_sbem = 1'b1; m_tgt_r = m_pc;
                end else if ((m_f5 == `AMO_SC) && !(lr_v[m_tid] && (m_lr_line == m_addr[39:6]))) begin
                    m_sc_fail = 1'b1; m_lr_clr = 1'b1;                // SC fails locally
                end else begin
                    m_ev_r = 1'b1; m_self = 1'b1; m_set_resp = 1'b1;
                    m_dm_alloc = 1'b1; m_dm_type = DM_AMO;
                    if (m_f5 == `AMO_LR) m_lr_set = 1'b1;
                    if (m_f5 == `AMO_SC) m_lr_clr = 1'b1;
                end
            end else if (m_fence || m_fencei) begin
                if (!s_empty) begin
                    m_ev_r = 1'b1; m_self = 1'b1; m_set_sbem = 1'b1; m_tgt_r = m_pc;
                end else if (m_fencei) begin
                    m_ev_r = 1'b1; m_fencei_go = 1'b1;            // refetch after FENCE.I
                end
            end
        end
    end
    assign m_ev     = m_ev_r;
    assign m_tgt    = m_tgt_r;
    assign ic_flush = m_fencei_go;

    // ======================================================================
    // Core memory arbiter: 2 I-misses, 2 D-MSHRs, 2 store buffers -> L2
    // ======================================================================
    wire [5:0] arb_req = {sb_mreq_valid[1], sb_mreq_valid[0],
                          dm_v[1] & ~dm_sent[1], dm_v[0] & ~dm_sent[0],
                          ic_mreq_valid[1], ic_mreq_valid[0]};
    wire [5:0] arb_gnt;
    wire [2:0] arb_idx;
    wire       arb_any;
    rigel_rr_arb #(.N(6)) u_arb (
        .clk(clk), .rst(rst), .req(arb_req), .advance(l2_req_ready),
        .grant(arb_gnt), .grant_idx(arb_idx), .any(arb_any)
    );
    assign l2_req_valid = arb_any;
    wire [5:0] sent = arb_gnt & {6{l2_req_ready}};
    assign ic_mreq_sent = sent[1:0];
    assign sb_sent      = sent[5:4];

    always @(*) begin
        l2_req_type = `RQ_RDLINE; l2_req_addr = 40'd0; l2_req_data = 512'd0;
        l2_req_mask = {64{1'b1}}; l2_req_amo = 5'd0; l2_req_size = 1'b1; l2_req_src = 3'd0;
        case (arb_idx)
            3'd0: begin l2_req_addr = {ic_mreq_line[33:0], 6'd0};  l2_req_src = {`SRC_IF, 1'b0}; end
            3'd1: begin l2_req_addr = {ic_mreq_line[67:34], 6'd0}; l2_req_src = {`SRC_IF, 1'b1}; end
            3'd2: begin
                l2_req_src  = {`SRC_DM, 1'b0};
                l2_req_type = (dm_type0 == DM_LOAD) ? `RQ_RDLINE : (dm_type0 == DM_AMO) ? `RQ_AMO : `RQ_IORD;
                l2_req_addr = (dm_type0 == DM_LOAD) ? {dm_addr0[39:6], 6'd0} :
                              (dm_type0 == DM_AMO)  ? dm_addr0[39:0] : {dm_addr0[39:3], 3'd0};
                l2_req_data = {448'd0, dm_wd0}; l2_req_amo = dm_f50; l2_req_size = dm_f30[0];
            end
            3'd3: begin
                l2_req_src  = {`SRC_DM, 1'b1};
                l2_req_type = (dm_type1 == DM_LOAD) ? `RQ_RDLINE : (dm_type1 == DM_AMO) ? `RQ_AMO : `RQ_IORD;
                l2_req_addr = (dm_type1 == DM_LOAD) ? {dm_addr1[39:6], 6'd0} :
                              (dm_type1 == DM_AMO)  ? dm_addr1[39:0] : {dm_addr1[39:3], 3'd0};
                l2_req_data = {448'd0, dm_wd1}; l2_req_amo = dm_f51; l2_req_size = dm_f31[0];
            end
            3'd4: begin
                l2_req_src = {`SRC_SB, 1'b0}; l2_req_type = sb_mt0; l2_req_addr = sb_ma0;
                l2_req_data = sb_md0; l2_req_mask = sb_mm0;
            end
            default: begin
                l2_req_src = {`SRC_SB, 1'b1}; l2_req_type = sb_mt1; l2_req_addr = sb_ma1;
                l2_req_data = sb_md1; l2_req_mask = sb_mm1;
            end
        endcase
    end

    assign rsp_if = l2_resp_valid && (l2_resp_src[2:1] == `SRC_IF);
    assign rsp_dm = l2_resp_valid && (l2_resp_src[2:1] == `SRC_DM);
    assign rsp_sb = l2_resp_valid && (l2_resp_src[2:1] == `SRC_SB);

    // ======================================================================
    // Sequential state
    // ======================================================================
    wire [1:0] ret_w  = {w_valid & w_tid, w_valid & ~w_tid};
    wire [1:0] ret_lw = {lw_valid & rsp_t, lw_valid & ~rsp_t};
    wire [1:0] ret_md = {mdu_rv & mdu_rt, mdu_rv & ~mdu_rt};
    wire [1:0] wake_resp = ret_lw | ret_md;
    wire [1:0] wake_if   = {rsp_if & rsp_t, rsp_if & ~rsp_t};

    reg [63:0] md_pc0, md_pc1;
    reg [31:0] md_ins0, md_ins1;

    always @(posedge clk) begin : seq
        integer t;
        if (rst) begin
            pc0 <= RESET_PC; pc1 <= RESET_PC;
            w_imiss <= 2'b00; w_resp <= 2'b00; w_sbsp <= 2'b00;
            w_sbem <= 2'b00; w_mdu <= 2'b00; w_irq <= 2'b00;
            last_tid <= 1'b1;
            f_valid <= 1'b0; d_valid <= 1'b0; x_valid <= 1'b0; m_valid <= 1'b0; w_valid <= 1'b0;
            f_tid <= 1'b0; d_tid <= 1'b0; x_tid <= 1'b0; m_tid <= 1'b0; w_tid <= 1'b0;
            f_fault <= 1'b0; f_pc <= RESET_PC;
            dm_v <= 2'b00; dm_sent <= 2'b00; dm_pois <= 2'b00;
            lr_v <= 2'b00;
            st_mie <= 2'b00; st_mpie <= 2'b00; ie_msie <= 2'b00; ie_mtie <= 2'b00; ie_meie <= 2'b00;
            for (t = 0; t < 2; t = t + 1) begin
                r_mtvec[t] <= 64'd0; r_mscratch[t] <= 64'd0; r_mepc[t] <= 64'd0;
                r_mcause[t] <= 64'd0; r_mtval[t] <= 64'd0; r_mcycle[t] <= 64'd0; r_minstret[t] <= 64'd0;
            end
        end else begin
            // ---------------- PCs and thread select ----------------
            if (redir[0])                pc0 <= rpc0;
            else if (fq_valid && !fq_tid) pc0 <= pc0 + 64'd4;
            if (redir[1])                pc1 <= rpc1;
            else if (fq_valid && fq_tid)  pc1 <= pc1 + 64'd4;
            if (fq_valid) last_tid <= fq_tid;

            // ---------------- F ----------------
            f_valid <= fq_valid && !redir[fq_tid];
            f_tid   <= fq_tid;
            f_pc    <= fq_pc;
            f_fault <= !f_is_dram(fq_pc);

            // ---------------- D ----------------
            d_valid <= f_live && !f_ev;
            d_tid   <= f_tid;
            d_pc    <= f_pc;
            d_fault <= f_fault;
            d_instr <= f_fault ? 32'h0000_0013 : ic_instr;

            // ---------------- X ----------------
            x_valid  <= d_live && !d_replay;
            x_tid    <= d_tid;   x_pc   <= d_pc;   x_instr <= d_instr;
            x_fault  <= d_fault; x_ill  <= dc_ill; x_pred  <= d_pred_br;
            x_rd     <= drd;     x_rs1  <= drs1;   x_rs2   <= drs2;
            x_rs1v   <= rf_r1;   x_rs2v <= rf_r2;  x_imm   <= dc_imm;
            x_wen    <= dc_wen;  x_aw   <= dc_aw;  x_apc   <= dc_apc;
            x_azero  <= dc_azero; x_bimm <= dc_bimm; x_alu <= dc_alu;
            x_use1   <= dc_use1;  x_use2 <= dc_use2;
            x_load   <= dc_load; x_store <= dc_store; x_amo <= dc_amo; x_br <= dc_br;
            x_jal    <= dc_jal;  x_jalr <= dc_jalr; x_csr  <= dc_csr; x_mdu <= dc_mdu;
            x_fence  <= dc_fence; x_fencei <= dc_fencei; x_ecall <= dc_ecall;
            x_ebreak <= dc_ebreak; x_mret <= dc_mret; x_wfi <= dc_wfi;

            // ---------------- M ----------------
            m_valid  <= x_live && !x_self;
            m_tid    <= x_tid;   m_pc  <= x_pc;  m_instr <= x_instr;
            m_rd     <= x_rd;    m_wen <= x_wen;
            m_result <= (x_jal || x_jalr) ? x_pc4 : (x_csr ? csr_rv : alu_y);
            m_load   <= x_load;  m_store <= x_store; m_amo <= x_amo;
            m_io     <= ea_io;   m_fence <= x_fence; m_fencei <= x_fencei;
            m_addr   <= ea;
            m_sdata  <= xb << {ea[2:0], 3'b000};
            m_smask  <= rg_size_mask(x_f3[1:0], ea[2:0]);
            m_rs2    <= xb;

            // ---------------- W ----------------
            w_valid <= m_valid && !m_self;
            w_tid   <= m_tid;  w_pc <= m_pc;  w_instr <= m_instr;
            w_rd    <= m_rd;   w_wen <= m_wen;
            w_data  <= m_load ? m_ld_val : (m_sc_fail ? 64'd1 : m_result);

            // ---------------- D-MSHRs ----------------
            if (m_dm_alloc) begin
                dm_v[m_tid] <= 1'b1; dm_sent[m_tid] <= 1'b0; dm_pois[m_tid] <= 1'b0;
                if (m_tid) begin
                    dm_type1 <= m_dm_type; dm_addr1 <= m_addr; dm_rd1 <= m_rd; dm_f31 <= m_f3;
                    dm_f51 <= m_f5; dm_wd1 <= m_rs2; dm_pc1 <= m_pc; dm_ins1 <= m_instr;
                end else begin
                    dm_type0 <= m_dm_type; dm_addr0 <= m_addr; dm_rd0 <= m_rd; dm_f30 <= m_f3;
                    dm_f50 <= m_f5; dm_wd0 <= m_rs2; dm_pc0 <= m_pc; dm_ins0 <= m_instr;
                end
            end
            if (sent[2]) dm_sent[0] <= 1'b1;
            if (sent[3]) dm_sent[1] <= 1'b1;
            if (dm_v[0] && (dm_type0 == DM_LOAD) && inv_hits(dm_addr0[39:6], inv_valid, inv_line)) dm_pois[0] <= 1'b1;
            if (dm_v[1] && (dm_type1 == DM_LOAD) && inv_hits(dm_addr1[39:6], inv_valid, inv_line)) dm_pois[1] <= 1'b1;
            if (rsp_dm) begin
                dm_v[rsp_t] <= 1'b0; dm_sent[rsp_t] <= 1'b0;
            end

            // ---------------- LR reservation ----------------
            if (m_lr_set) begin
                lr_v[m_tid] <= 1'b1;
                if (m_tid) lr_line1 <= m_addr[39:6]; else lr_line0 <= m_addr[39:6];
            end else if (m_lr_clr) begin
                lr_v[m_tid] <= 1'b0;
            end

            // ---------------- MDU bookkeeping (trace) ----------------
            if (mdu_go) begin
                if (x_tid) begin md_pc1 <= x_pc; md_ins1 <= x_instr; end
                else       begin md_pc0 <= x_pc; md_ins0 <= x_instr; end
            end

            // ---------------- wait / wake ----------------
            for (t = 0; t < 2; t = t + 1) begin
                w_imiss[t] <= ev_f[t] ? 1'b1 : (wake_if[t] ? 1'b0 : w_imiss[t]);
                w_resp[t]  <= ((ev_m[t] && m_set_resp) || (ev_x[t] && x_set_resp)) ? 1'b1 :
                              (wake_resp[t] ? 1'b0 : w_resp[t]);
                w_sbsp[t]  <= (ev_m[t] && m_set_sbsp) ? 1'b1 : (!sb_full[t] ? 1'b0 : w_sbsp[t]);
                w_sbem[t]  <= (ev_m[t] && m_set_sbem) ? 1'b1 : (sb_empty[t] ? 1'b0 : w_sbem[t]);
                w_mdu[t]   <= (ev_x[t] && x_set_mdu) ? 1'b1 : (!mdu_busy ? 1'b0 : w_mdu[t]);
                w_irq[t]   <= (ev_x[t] && x_set_irq) ? 1'b1 : (pend_any[t] ? 1'b0 : w_irq[t]);
            end

            // ---------------- CSRs ----------------
            for (t = 0; t < 2; t = t + 1) begin
                if (csr_wr_live && (x_tid == t) && (csr_a == 12'hB00)) r_mcycle[t] <= csr_nv;
                else r_mcycle[t] <= r_mcycle[t] + 64'd1;
                if (csr_wr_live && (x_tid == t) && (csr_a == 12'hB02)) r_minstret[t] <= csr_nv;
                else r_minstret[t] <= r_minstret[t] + ret_w[t] + ret_lw[t] + ret_md[t];
            end
            if (x_live) begin
                if (x_trap) begin
                    r_mepc[x_tid]   <= x_pc;
                    r_mcause[x_tid] <= x_cause;
                    r_mtval[x_tid]  <= x_tval;
                    st_mpie[x_tid]  <= st_mie[x_tid];
                    st_mie[x_tid]   <= 1'b0;
                end else if (x_mret) begin
                    st_mie[x_tid]  <= st_mpie[x_tid];
                    st_mpie[x_tid] <= 1'b1;
                end else if (x_csr && csr_we) begin
                    case (csr_a)
                        12'h300: begin st_mie[x_tid] <= csr_nv[3]; st_mpie[x_tid] <= csr_nv[7]; end
                        12'h304: begin
                            ie_msie[x_tid] <= csr_nv[3]; ie_mtie[x_tid] <= csr_nv[7]; ie_meie[x_tid] <= csr_nv[11];
                        end
                        12'h305: r_mtvec[x_tid]    <= {csr_nv[63:2], 2'b00};
                        12'h340: r_mscratch[x_tid] <= csr_nv;
                        12'h341: r_mepc[x_tid]     <= {csr_nv[63:2], 2'b00};
                        12'h342: r_mcause[x_tid]   <= csr_nv;
                        12'h343: r_mtval[x_tid]    <= csr_nv;
                        default: ;
                    endcase
                end
            end
        end
    end

    // register file write ports
    always @(posedge clk) begin : rfw
        integer i;
        if (rst) begin
            for (i = 0; i < 64; i = i + 1) rf[i] <= 64'd0;
        end else begin
            if (w_wr) rf[{w_tid, w_rd}] <= w_data;
            if (lw_valid && (lw_rd != 5'd0)) rf[{rsp_t, lw_rd}] <= lw_data;
            if (mdu_rv && (mdu_rrd != 5'd0)) rf[{mdu_rt, mdu_rrd}] <= mdu_rdata;
        end
    end

`ifndef SYNTHESIS
    // ----------------------------------------------------------------------
    // Simulation-only: retire trace and sanity checks
    // ----------------------------------------------------------------------
    reg trace_on;
    initial trace_on = $test$plusargs("trace");
    always @(posedge clk) begin
        if (!rst) begin
            if (trace_on) begin
                if (w_valid)
                    $display("R %0d %016h %08h %0d %016h", HART_BASE + w_tid, w_pc, w_instr,
                             w_wr ? w_rd : 5'd0, w_wr ? w_data : 64'd0);
                if (lw_valid)
                    $display("R %0d %016h %08h %0d %016h", HART_BASE + rsp_t,
                             rsp_t ? dm_pc1 : dm_pc0, rsp_t ? dm_ins1 : dm_ins0,
                             lw_rd, (lw_rd != 5'd0) ? lw_data : 64'd0);
                if (mdu_rv)
                    $display("R %0d %016h %08h %0d %016h", HART_BASE + mdu_rt,
                             mdu_rt ? md_pc1 : md_pc0, mdu_rt ? md_ins1 : md_ins0,
                             mdu_rrd, (mdu_rrd != 5'd0) ? mdu_rdata : 64'd0);
            end
            if (x_live && ((fw1_m && x_use1 && x_rs1 != 0) || (fw2_m && x_use2 && x_rs2 != 0)) && (m_load || m_amo))
                $display("ASSERT core%0d: forwarding from an M-stage memory op at pc %h", CORE_ID, x_pc);
            if (lw_valid && mdu_rv && (rsp_t == mdu_rt))
                $display("ASSERT core%0d: two late writebacks for one thread", CORE_ID);
            if (w_wr && lw_valid && (lw_rd != 0) && (rsp_t == w_tid))
                $display("ASSERT core%0d: W and late writeback collide", CORE_ID);
        end
    end
`endif
endmodule
