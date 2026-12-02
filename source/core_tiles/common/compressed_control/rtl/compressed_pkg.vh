`ifndef COMPRESSED_PKG_VH
`define COMPRESSED_PKG_VH
`include "riscv_pkg.vh"

// Core-neutral description of the 32-bit instruction that an RV32C parcel
// expands to. compressed_control produces it; each core maps it to its own
// decode controls.
package compressed_pkg;
    import riscv_pkg::*;

    // Major opcode of the expansion.
    typedef enum logic [2:0] {
        COMPRESSED_OP_IMM, // rd = rs1 op imm: c.addi4spn, c.addi, c.li, c.addi16sp, shifts, c.andi
        COMPRESSED_OP,     // rd = rs1 op rs2: c.mv, c.add, c.sub, c.xor, c.or, c.and
        COMPRESSED_LUI,    // rd = imm: c.lui
        COMPRESSED_LOAD,   // LW: c.lw, c.lwsp
        COMPRESSED_STORE,  // SW: c.sw, c.swsp
        COMPRESSED_JAL,    // c.j (rd = x0), c.jal (rd = x1)
        COMPRESSED_JALR,   // c.jr (rd = x0), c.jalr (rd = x1); imm is zero
        COMPRESSED_BRANCH  // BEQ/BNE of rs1 with rs2 = x0: c.beqz, c.bnez
    } compressed_opcode_t;

    // With illegal or ebreak set, the other fields are don't-care. rs1 and
    // rs2 are meaningful for opcodes that read them, rd for opcodes that write
    // it. imm is the expansion's sign- or zero-extended immediate, except that
    // a shift carries only its amount, in imm[4:0].
    typedef struct packed {
        logic illegal; // Reserved encoding, or x16-x31 under E
        logic ebreak; // c.ebreak
        compressed_opcode_t opcode;
        logic [2:0] funct3; // The expansion's funct3: ALU operation, BEQ/BNE, or LW/SW width
        logic alternate; // The expansion's bit 30: SUB rather than ADD, SRAI rather than SRLI
        regidx_t rd;
        regidx_t rs1;
        regidx_t rs2;
        word_t imm;
    } compressed_decode_t;
endpackage
`endif
