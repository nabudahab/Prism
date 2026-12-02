`ifndef ALU
`define ALU
`include "core_uarch_pkg.vh"

`include "alu_if.vh"

// Combinational RV32 integer ALU implementing alu_if.vh.
module alu (
    alu_if.alu aluif
);
    import core_uarch_pkg::*;

    always_comb begin
        case (aluif.op)
            ALU_SLL: begin
                aluif.port_out = aluif.port_a << aluif.port_b[4:0];
            end

            ALU_SRL: begin
                aluif.port_out = aluif.port_a >> aluif.port_b[4:0];
            end

            // Unsigned operands require explicit sign fill for arithmetic shift.
            ALU_SRA: begin
                aluif.port_out = (aluif.port_a >> aluif.port_b[4:0]) | ({32{aluif.port_a[31]}} << (32 - aluif.port_b[4:0]));
            end

            ALU_ADD: begin
                aluif.port_out = aluif.port_a + aluif.port_b;
            end

            ALU_SUB: begin
                aluif.port_out = aluif.port_a + ~aluif.port_b + 1;
            end

            ALU_AND: begin
                aluif.port_out = aluif.port_a & aluif.port_b;
            end

            ALU_OR: begin
                aluif.port_out = aluif.port_a | aluif.port_b;
            end

            ALU_XOR: begin
                aluif.port_out = aluif.port_a ^ aluif.port_b;
            end

            ALU_SLT: begin
                aluif.port_out = {31'b0, (aluif.port_a[31] != aluif.port_b[31]) ? aluif.port_a[31] : aluif.port_a < aluif.port_b};
            end

            ALU_SLTU: begin
                aluif.port_out = {31'b0, aluif.port_a < aluif.port_b};
            end

            default: begin
                aluif.port_out = 32'b0;
            end
        endcase
    end

endmodule
`endif
