`ifndef AMO_ALU
`define AMO_ALU
`include "riscv_pkg.vh"
`include "core_uarch_pkg.vh"

// Combinational AMO write value for the MEM stage: op combines the word the
// AMO read (loaded) with rs2 (operand). The datapath sends AMO_SWAP's rs2
// around this unit, so its result is zero here.
module amo_alu
    import riscv_pkg::*;
    import core_uarch_pkg::*;
(
    input amo_op_t op,
    input word_t loaded,
    input word_t operand,
    output word_t result
);
    logic operand_less_signed; // signed(operand) < signed(loaded)
    logic operand_less_unsigned; // operand < loaded

    assign operand_less_signed = $signed(operand) < $signed(loaded);
    assign operand_less_unsigned = operand < loaded;

    always_comb begin
        case (op)
            AMO_ADD: begin
                result = loaded + operand;
            end

            AMO_XOR: begin
                result = loaded ^ operand;
            end

            AMO_AND: begin
                result = loaded & operand;
            end

            AMO_OR: begin
                result = loaded | operand;
            end

            AMO_MIN: begin
                result = operand_less_signed ? operand : loaded;
            end

            AMO_MAX: begin
                result = operand_less_signed ? loaded : operand;
            end

            AMO_MINU: begin
                result = operand_less_unsigned ? operand : loaded;
            end

            AMO_MAXU: begin
                result = operand_less_unsigned ? loaded : operand;
            end

            default: begin
                result = '0;
            end
        endcase
    end
endmodule
`endif
