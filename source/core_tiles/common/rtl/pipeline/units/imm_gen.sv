`ifndef IMM_GEN
`define IMM_GEN
`include "riscv_pkg.vh"

// Combinational RV32 immediate extraction; unsupported opcodes produce zero.
module imm_gen
    import riscv_pkg::*;
(
    input word_t instr,
    output word_t imm_ext
);

    opcode_t opcode;

    assign opcode = opcode_t'(instr[6:0]);

    always_comb begin
        case (opcode)
            ITYPE, LOAD, JALR: begin
                imm_ext =   {{20{instr[31]}}, instr[31:20]};
            end

            // J/B encodings scatter the displacement and imply a zero low bit.
            JAL: begin
                imm_ext =   {{12{instr[31]}}, // imm[31:20], sign from imm[20]
                            instr[19:12],     // imm[19:12]
                            instr[20],        // imm[11]
                            instr[30:21],     // imm[10:1]
                            1'b0};            // imm[0]
            end

            BTYPE: begin
                imm_ext =   {{19{instr[31]}}, // imm[31:13], sign from imm[12]
                            instr[31],        // imm[12]
                            instr[7],         // imm[11]
                            instr[30:25],     // imm[10:5]
                            instr[11:8],      // imm[4:1]
                            1'b0};
            end

            STYPE: begin
                imm_ext =   {{20{instr[31]}}, // imm[31:12], sign from imm[11]
                            instr[31:25],     // imm[11:5]
                            instr[11:7]};     // imm[4:0]
            end

            LUI, AUIPC: begin
                imm_ext =   {instr[31:12], 12'b0};
            end

            default: begin
                imm_ext = 32'b0;
            end
        endcase
    end

endmodule
`endif
