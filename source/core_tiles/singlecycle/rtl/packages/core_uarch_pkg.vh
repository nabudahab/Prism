`ifndef CORE_UARCH_PKG_VH
`define CORE_UARCH_PKG_VH
`include "riscv_pkg.vh"
`include "core_memory_pkg.vh"
`include "core_config.vh"

// Singlecycle implementation parameters and decode types.
package core_uarch_pkg;
    import riscv_pkg::*;
    // E restricts integer operands to x0-x15.
    parameter bit E_EXTENSION = `PRISM_ISA_E;
    parameter bit A_EXTENSION = `PRISM_ISA_A;
    parameter bit C_EXTENSION = `PRISM_ISA_C;
    localparam int REGISTER_COUNT = E_EXTENSION ? 16 : 32;
    // LR/SC reservation set: the naturally aligned block of this many bytes
    // that holds the LR's word, a power of two of at least 4. Spike
    // comparison reads this value and reserves the same block.
    parameter int RESERVATION_BYTES = `PRISM_CORE_RESERVATION_BYTES;
    // MISA.A/C/E/I are bits 0/2/4/8.
    localparam logic [25:0] ISA_EXTENSIONS = (E_EXTENSION ? (26'd1 << 4) : (26'd1 << 8)) |
        26'(A_EXTENSION) | (26'(C_EXTENSION) << 2);
    localparam string ISA_MARCH = {"rv32", E_EXTENSION ? "e" : "i", A_EXTENSION ? "a" : "",
        C_EXTENSION ? "c" : "", "_zicsr_zifencei"};
    localparam string ISA_CUSTOM_EXTENSIONS = "";

    // Low PC bits that instruction alignment keeps zero: 2-byte alignment
    // with C, 4-byte alignment otherwise.
    localparam int PC_ZERO_BITS = C_EXTENSION ? 1 : 2;

    // Zero denotes a word access.
    typedef core_memory_pkg::access_size_t access_size_t;
    localparam access_size_t ACCESS_WORD = core_memory_pkg::ACCESS_WORD;
    localparam access_size_t ACCESS_BYTE = core_memory_pkg::ACCESS_BYTE;
    localparam access_size_t ACCESS_HALF = core_memory_pkg::ACCESS_HALF;

    // ALU operation encoding width.
    parameter AOP_W     = 4;

    typedef enum logic [AOP_W-1:0] {
        ALU_SLL     = 4'b0000,
        ALU_SRL     = 4'b0001,
        ALU_SRA     = 4'b0010,
        ALU_ADD     = 4'b0011,
        ALU_SUB     = 4'b0100,
        ALU_AND     = 4'b0101,
        ALU_OR      = 4'b0110,
        ALU_XOR     = 4'b0111,
        ALU_SLT     = 4'b1010,
        ALU_SLTU    = 4'b1011,
        // AMO operations: MIN/MAX select an operand by the signed or
        // unsigned SUB comparison; PASS_B returns port_b for AMOSWAP.
        ALU_MIN     = 4'b1100,
        ALU_MAX     = 4'b1101,
        ALU_MINU    = 4'b1110,
        ALU_MAXU    = 4'b1111,
        ALU_PASS_B  = 4'b1000
    } aluop_t;

endpackage
`endif // CORE_UARCH_PKG_VH
