`ifndef SINGLECYCLE_CONTROL_TYPES_PKG_VH
`define SINGLECYCLE_CONTROL_TYPES_PKG_VH
`include "core_uarch_pkg.vh"

// Combinational decode selections; the datapath qualifies effects at retirement.
package control_types_pkg;
    import core_uarch_pkg::*;
    // RETURN_ADDRESS is the sequential PC: pc+2 after a 16-bit instruction,
    // pc+4 otherwise.
    typedef enum logic [1:0] {ALU_OUT, MEM_DATA, RETURN_ADDRESS, R_IMMEDIATE} reg_src_t;
    // CONTINUE advances to the sequential PC. BRANCH selects PC+imm for
    // JAL/taken branches; PC_JALR selects the ALU target with bit 0 cleared.
    // The mret control selects mepc instead.
    typedef enum logic [1:0] {CONTINUE, BRANCH, PC_JALR} pc_src_t;
    typedef struct packed {
        aluop_t alu_op;
        reg_src_t reg_src;
        pc_src_t pc_src;
        logic alu_src_a_pc;
        logic alu_src_b_imm;
        logic reg_write;
        logic mem_read;
        logic mem_write;
        // LR with mem_read, SC with mem_write, AMO with both; rs1 is the
        // address.
        logic atomic;
        access_size_t size;
        logic load_unsigned;
        logic csr;
        logic mret;
        logic wfi;
        logic fence;
        logic fence_i;
        logic illegal;
        logic ecall;
        logic ebreak;
    } decode_control_t;
endpackage
`endif
