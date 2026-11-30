// ============================================================================
// Rigel-1 shared helper functions. Include this file INSIDE a module body.
// ============================================================================

// Extract and sign/zero-extend a load result from the 64-bit dword that
// contains it. f3 is the load funct3: [1:0] = log2(size), [2] = unsigned.
function [63:0] rg_load_format;
    input [63:0] dw;
    input [2:0]  off;
    input [2:0]  f3;
    reg   [63:0] sh;
    begin
        sh = dw >> {off, 3'b000};
        case (f3)
            3'b000:  rg_load_format = {{56{sh[7]}},  sh[7:0]};
            3'b001:  rg_load_format = {{48{sh[15]}}, sh[15:0]};
            3'b010:  rg_load_format = {{32{sh[31]}}, sh[31:0]};
            3'b100:  rg_load_format = {56'd0, sh[7:0]};
            3'b101:  rg_load_format = {48'd0, sh[15:0]};
            3'b110:  rg_load_format = {32'd0, sh[31:0]};
            default: rg_load_format = sh;
        endcase
    end
endfunction

// Byte-enable mask for an access of 2^size bytes at byte offset off.
function [7:0] rg_size_mask;
    input [1:0] size;
    input [2:0] off;
    begin
        case (size)
            2'd0:    rg_size_mask = 8'h01 << off;
            2'd1:    rg_size_mask = 8'h03 << off;
            2'd2:    rg_size_mask = 8'h0F << off;
            default: rg_size_mask = 8'hFF;
        endcase
    end
endfunction

// Merge bytes of 'nw' into 'old' where mask bit is set.
function [63:0] rg_merge64;
    input [63:0] old;
    input [63:0] nw;
    input [7:0]  mask;
    integer b;
    begin
        rg_merge64 = old;
        for (b = 0; b < 8; b = b + 1)
            if (mask[b]) rg_merge64[b*8 +: 8] = nw[b*8 +: 8];
    end
endfunction
