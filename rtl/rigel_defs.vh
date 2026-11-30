// ============================================================================
// Rigel-1 global definitions
// ----------------------------------------------------------------------------
// Rigel-1 is a 24-core / 48-thread RV64IMA processor. Every core runs two
// hardware threads (harts) and has private L1I, L1D and L2 caches. All cores
// share a sliced L3 cache that is the coherence point of the chip.
// ============================================================================
`ifndef RIGEL_DEFS_VH
`define RIGEL_DEFS_VH

`define RG_PA_W        40      // physical address bits used by caches and NoC
`define RG_LA_W        34      // line address bits (PA_W - 6): 64-byte lines

// Memory request types: core -> L2 -> NoC -> L3 slice / IO block
`define RQ_RDLINE      3'd0    // read one 64-byte line
`define RQ_WR          3'd1    // write-through store (<= 8 bytes, byte mask)
`define RQ_AMO         3'd2    // atomic (AMO*, LR, SC), performed at the L3
`define RQ_IORD        3'd3    // uncached IO read (one 64-bit dword)
`define RQ_IOWR        3'd4    // uncached IO write

// AMO funct5 encodings (RISC-V "A" extension)
`define AMO_ADD        5'b00000
`define AMO_SWAP       5'b00001
`define AMO_LR         5'b00010
`define AMO_SC         5'b00011
`define AMO_XOR        5'b00100
`define AMO_OR         5'b01000
`define AMO_AND        5'b01100
`define AMO_MIN        5'b10000
`define AMO_MAX        5'b10100
`define AMO_MINU       5'b11000
`define AMO_MAXU       5'b11100

// Requester IDs inside one core: {kind[1:0], tid}
`define SRC_IF         2'd0    // instruction-fetch miss
`define SRC_DM         2'd1    // data miss / AMO / IO read (D-MSHR)
`define SRC_SB         2'd2    // store-buffer drain

`endif
