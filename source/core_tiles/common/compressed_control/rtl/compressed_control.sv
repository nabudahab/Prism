`ifndef COMPRESSED_CONTROL
`define COMPRESSED_CONTROL
`include "riscv_pkg.vh"
`include "compressed_pkg.vh"

// Combinational RV32C decoder. For a 16-bit parcel (parcel[1:0] != 2'b11)
// decode describes the 32-bit instruction the parcel expands to
// (compressed_pkg.vh); a core maps it to its own controls beside its 32-bit
// decoder. decode is unused for parcel[1:0] == 2'b11. E_EXTENSION makes a
// 5-bit register field naming x16-x31 illegal; the 3-bit fields name x8-x15
// and are always legal.
module compressed_control #(
    parameter bit E_EXTENSION = 1'b0
) (
    input logic [15:0] parcel,
    output compressed_pkg::compressed_decode_t decode
);
    import riscv_pkg::*;
    import compressed_pkg::*;

    localparam regidx_t RA = 5'd1;
    localparam regidx_t SP = 5'd2;

    regidx_t full_rd; // parcel[11:7]: rd, rs1, or both
    regidx_t full_rs2; // parcel[6:2]
    regidx_t prime_rs1; // parcel[9:7] names x8-x15: rs1' and rd'
    regidx_t prime_rs2; // parcel[4:2] names x8-x15: rs2' and rd'
    logic [5:0] ci_value; // 6-bit immediate or shift amount of the CI format
    logic uses_full_rd; // full_rd is read or written
    logic uses_full_rs2; // full_rs2 is read

    assign full_rd = parcel[11:7];
    assign full_rs2 = parcel[6:2];
    assign prime_rs1 = {2'b01, parcel[9:7]};
    assign prime_rs2 = {2'b01, parcel[4:2]};
    assign ci_value = {parcel[12], parcel[6:2]};

    // The case key is {quadrant, funct3}. Each item names its expansion.
    always_comb begin
        decode = '0;
        decode.opcode = COMPRESSED_OP_IMM;
        decode.rs1 = full_rd;
        decode.rs2 = full_rs2;
        decode.rd = full_rd;
        decode.imm = {{27{parcel[12]}}, parcel[6:2]};
        uses_full_rd = 1'b0;
        uses_full_rs2 = 1'b0;
        case ({parcel[1:0], parcel[15:13]})
            // c.addi4spn: addi rd', x2, nzuimm. nzuimm = 0 includes the
            // all-zero parcel.
            5'b00_000: begin
                decode.illegal = parcel[12:5] == 0;
                decode.rs1 = SP;
                decode.rd = prime_rs2;
                decode.imm = {22'b0, parcel[10:7], parcel[12:11], parcel[5], parcel[6], 2'b00};
            end

            // c.lw: lw rd', uimm(rs1')
            5'b00_010: begin
                decode.opcode = COMPRESSED_LOAD;
                decode.funct3 = 3'b010;
                decode.rs1 = prime_rs1;
                decode.rd = prime_rs2;
                decode.imm = {25'b0, parcel[5], parcel[12:10], parcel[6], 2'b00};
            end

            // c.sw: sw rs2', uimm(rs1')
            5'b00_110: begin
                decode.opcode = COMPRESSED_STORE;
                decode.funct3 = 3'b010;
                decode.rs1 = prime_rs1;
                decode.rs2 = prime_rs2;
                decode.imm = {25'b0, parcel[5], parcel[12:10], parcel[6], 2'b00};
            end

            // c.addi: addi rd, rd, imm. rd = x0 is c.nop or a HINT.
            5'b01_000: begin
                uses_full_rd = 1'b1;
            end

            // c.jal: jal x1, offset
            5'b01_001: begin
                decode.opcode = COMPRESSED_JAL;
                decode.rd = RA;
                decode.imm = {{21{parcel[12]}}, parcel[8], parcel[10:9], parcel[6], parcel[7],
                    parcel[2], parcel[11], parcel[5:3], 1'b0};
            end

            // c.li: addi rd, x0, imm
            5'b01_010: begin
                decode.rs1 = 5'd0;
                uses_full_rd = 1'b1;
            end

            // rd = x2 is c.addi16sp: addi x2, x2, nzimm. Otherwise c.lui:
            // lui rd, nzimm. Both reserve a zero immediate.
            5'b01_011: begin
                decode.illegal = ci_value == 0;
                uses_full_rd = 1'b1;
                if (full_rd == SP) begin
                    decode.imm = {{23{parcel[12]}}, parcel[4:3], parcel[5], parcel[2], parcel[6], 4'b0};
                end
                else begin
                    decode.opcode = COMPRESSED_LUI;
                    decode.imm = {{15{parcel[12]}}, parcel[6:2], 12'b0};
                end
            end

            // parcel[11:10] selects c.srli, c.srai, c.andi or the register
            // group; all operate on rd' = rs1'. RV32C reserves shamt[5]
            // (parcel[12]) in the shifts and parcel[12] in the register group.
            5'b01_100: begin
                decode.rs1 = prime_rs1;
                decode.rd = prime_rs1;
                case (parcel[11:10])
                    // c.srli: srli rd', rd', shamt
                    2'b00: begin
                        decode.funct3 = 3'b101;
                        decode.illegal = parcel[12];
                    end

                    // c.srai: srai rd', rd', shamt
                    2'b01: begin
                        decode.funct3 = 3'b101;
                        decode.alternate = 1'b1;
                        decode.illegal = parcel[12];
                    end

                    // c.andi: andi rd', rd', imm
                    2'b10: begin
                        decode.funct3 = 3'b111;
                    end

                    // c.sub, c.xor, c.or and c.and by parcel[6:5]:
                    // sub/xor/or/and rd', rd', rs2'
                    default: begin
                        decode.opcode = COMPRESSED_OP;
                        decode.illegal = parcel[12];
                        decode.rs2 = prime_rs2;
                        case (parcel[6:5])
                            2'b00: begin
                                decode.alternate = 1'b1;
                            end

                            2'b01: begin
                                decode.funct3 = 3'b100;
                            end

                            2'b10: begin
                                decode.funct3 = 3'b110;
                            end

                            default: begin
                                decode.funct3 = 3'b111;
                            end
                        endcase
                    end
                endcase
            end

            // c.j: jal x0, offset
            5'b01_101: begin
                decode.opcode = COMPRESSED_JAL;
                decode.rd = 5'd0;
                decode.imm = {{21{parcel[12]}}, parcel[8], parcel[10:9], parcel[6], parcel[7],
                    parcel[2], parcel[11], parcel[5:3], 1'b0};
            end

            // c.beqz and c.bnez: beq/bne rs1', x0, offset. parcel[13] is
            // funct3 bit 0 of both.
            5'b01_110, 5'b01_111: begin
                decode.opcode = COMPRESSED_BRANCH;
                decode.funct3 = {2'b00, parcel[13]};
                decode.rs1 = prime_rs1;
                decode.rs2 = 5'd0;
                decode.imm = {{24{parcel[12]}}, parcel[6:5], parcel[2], parcel[11:10], parcel[4:3], 1'b0};
            end

            // c.slli: slli rd, rd, shamt. RV32C reserves shamt[5].
            5'b10_000: begin
                decode.funct3 = 3'b001;
                decode.illegal = parcel[12];
                uses_full_rd = 1'b1;
            end

            // c.lwsp: lw rd, uimm(x2); rd = x0 is reserved.
            5'b10_010: begin
                decode.opcode = COMPRESSED_LOAD;
                decode.funct3 = 3'b010;
                decode.illegal = full_rd == 0;
                decode.rs1 = SP;
                uses_full_rd = 1'b1;
                decode.imm = {24'b0, parcel[3:2], parcel[12], parcel[6:4], 2'b00};
            end

            // With rs2 = x0: c.jr (jalr x0, 0(rs1)), c.jalr (jalr x1, 0(rs1))
            // and c.ebreak; c.jr reserves rs1 = x0. Otherwise c.mv
            // (add rd, x0, rs2) and c.add (add rd, rd, rs2), where rd = x0
            // is a HINT. parcel[12] selects the second form of each pair.
            5'b10_100: begin
                uses_full_rd = 1'b1;
                if (full_rs2 == 0) begin
                    if (parcel[12] && full_rd == 0) begin
                        decode.ebreak = 1'b1;
                    end
                    else begin
                        decode.opcode = COMPRESSED_JALR;
                        decode.illegal = full_rd == 0;
                        decode.rd = {4'b0, parcel[12]};
                        decode.imm = '0;
                    end
                end
                else begin
                    decode.opcode = COMPRESSED_OP;
                    uses_full_rs2 = 1'b1;
                    if (!parcel[12]) begin
                        decode.rs1 = 5'd0;
                    end
                end
            end

            // c.swsp: sw rs2, uimm(x2)
            5'b10_110: begin
                decode.opcode = COMPRESSED_STORE;
                decode.funct3 = 3'b010;
                decode.rs1 = SP;
                uses_full_rs2 = 1'b1;
                decode.imm = {24'b0, parcel[8:7], parcel[12:9], 2'b00};
            end

            // The F and D loads and stores, and quadrant 0 funct3 100.
            default: begin
                decode.illegal = 1'b1;
            end
        endcase

        if (E_EXTENSION && ((uses_full_rd && full_rd[4]) || (uses_full_rs2 && full_rs2[4]))) begin
            decode.illegal = 1'b1;
        end
    end
endmodule
`endif
