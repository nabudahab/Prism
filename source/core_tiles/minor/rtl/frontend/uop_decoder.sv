`ifndef UOP_DECODER
`define UOP_DECODER
`include "riscv_pkg.vh"
`include "trap_causes_pkg.vh"
`include "core_uarch_pkg.vh"
`include "pipeline_pkg.vh"
`include "compressed_pkg.vh"
`include "frontend_pkg.vh"
`include "compressed_control.sv"

// Combinational decode of one fetched instruction into a micro-op (gem5
// decodes RV32IMC one-to-one). Encoding legality follows Base's control.sv,
// except that CSR address legality is left to the system unit; an illegal
// encoding becomes KIND_FAULT with cause 2 and the encoding as mtval (a
// 16-bit parcel zero-extended). A fetch fault becomes KIND_FAULT with cause 1
// and any_unit; fetch2 supplies its mtval in the instruction field.
//
// Timing fields follow gem5's instruction flags and OpClass
// (src/arch/riscv/isa/decoder.isa; an instruction without an explicit
// OpClass is IntAlu, MemRead for a load, MemWrite for a store):
//   IntAlu  -> FU_INT: OP, OP-IMM, LUI, AUIPC, branches, JAL, JALR, MRET,
//     and c.addi4spn with immediate 0, the all-zero parcel among them, which
//     traps when it executes
//   IntMult -> FU_MUL; IntDiv -> FU_DIV; MemRead, MemWrite -> FU_MEM
//   No_OpClass -> no_cost: FENCE, FENCE.I, CSR*, ECALL, EBREAK, WFI, and
//     other illegal encodings
// serialize_after is gem5's IsSerializeAfter or IsSquashAfter: FENCE.I,
// CSR*, ECALL, EBREAK, c.ebreak, WFI and MRET. is_call and is_return are the
// predictor's flags (frontend_pkg::control_flags), so MRET is a return; an
// illegal encoding that gem5 predicts keeps them, and serialize_after for the
// SYSTEM ones, so its trap updates the predictor as in gem5.
// tried_predict, the prediction and the stream numbers pass through from
// fetch2.
module uop_decoder (
    input  pipeline_pkg::fetched_instruction_t fetched,
    output pipeline_pkg::uop_t uop
);
    import riscv_pkg::*;
    import core_uarch_pkg::*;
    import pipeline_pkg::*;
    import frontend_pkg::*;

    word_t instruction;
    word_t word_immediate;
    compressed_pkg::compressed_decode_t parcel;
    control_flags_t flags;
    logic compressed;
    logic zero_addi4spn; // illegal, with an ALU operation's timing
    regidx_t rd;
    regidx_t rs1;
    regidx_t rs2;
    logic [2:0] funct3;
    logic [6:0] funct7;

    assign instruction = fetched.instruction;
    assign compressed = is_compressed(instruction[15:0]);
    assign rd = instruction[11:7];
    assign rs1 = instruction[19:15];
    assign rs2 = instruction[24:20];
    assign funct3 = instruction[14:12];
    assign funct7 = instruction[31:25];
    assign flags = control_flags(instruction);
    assign zero_addi4spn = compressed && instruction[15:5] == '0 && instruction[1:0] == 2'b00;

    compressed_control #(.E_EXTENSION(E_EXTENSION)) compressed_control_inst(
        .parcel(instruction[15:0]), .decode(parcel));
    assign word_immediate = immediate(instruction);

    // Sign-extended immediate of a 32-bit encoding; J and B immediates have
    // an implied zero bit 0. CSR forms take the rs1 field instead (decode).
    function automatic word_t immediate(input word_t encoding);
        case (opcode_t'(encoding[6:0]))
            ITYPE, LOAD, JALR: begin
                return {{20{encoding[31]}}, encoding[31:20]};
            end

            JAL: begin
                return {{12{encoding[31]}}, encoding[19:12], encoding[20], encoding[30:21], 1'b0};
            end

            BTYPE: begin
                return {{20{encoding[31]}}, encoding[7], encoding[30:25], encoding[11:8], 1'b0};
            end

            STYPE: begin
                return {{20{encoding[31]}}, encoding[31:25], encoding[11:7]};
            end

            LUI, AUIPC: begin
                return {encoding[31:12], 12'b0};
            end

            default: begin
                return '0;
            end
        endcase
    endfunction

    // ALU operation of an OP or OP-IMM funct3; alternate is instruction bit
    // 30 (SUB, SRA, SRAI). OP-IMM passes alternate only for shifts.
    function automatic aluop_t alu_operation(input logic [2:0] operation, input logic alternate);
        case (operation)
            3'b000: begin
                return alternate ? ALU_SUB : ALU_ADD;
            end

            3'b001: begin
                return ALU_SLL;
            end

            3'b010: begin
                return ALU_SLT;
            end

            3'b011: begin
                return ALU_SLTU;
            end

            3'b100: begin
                return ALU_XOR;
            end

            3'b101: begin
                return alternate ? ALU_SRA : ALU_SRL;
            end

            3'b110: begin
                return ALU_OR;
            end

            default: begin
                return ALU_AND;
            end
        endcase
    endfunction

    logic illegal;
    logic uses_rs1; // the encoding reads rs1 (before the x0 rule)
    logic uses_rs2;
    logic writes_rd;

    always_comb begin : decode
        uop = '0;
        uop.valid = fetched.valid;
        uop.pc = fetched.pc;
        uop.instruction = instruction;
        uop.compressed = compressed;
        uop.stream = fetched.stream;
        uop.prediction = fetched.prediction;
        uop.tried_predict = fetched.tried_predict;
        uop.predicted_taken = fetched.predicted_taken;
        uop.predicted_target = fetched.predicted_target;
        uop.predictor_id = fetched.predictor_id;
        uop.fu_class = FU_INT;
        uop.kind = KIND_ALU;
        uop.alu_op = ALU_ADD;
        uop.alu_a = A_RS1;
        uop.is_call = flags.is_call;
        uop.is_return = flags.is_return;
        uop.size = ACCESS_WORD;
        illegal = 1'b1;
        uses_rs1 = 1'b0;
        uses_rs2 = 1'b0;
        writes_rd = 1'b0;

        if (compressed) begin
            uop.rd = parcel.rd;
            uop.rs1 = parcel.rs1;
            uop.rs2 = parcel.rs2;
            uop.imm = parcel.imm;
            illegal = parcel.illegal;
            if (parcel.ebreak) begin
                uop.kind = KIND_EBREAK;
                uop.no_cost = 1'b1;
                uop.serialize_after = 1'b1;
            end
            else begin
                case (parcel.opcode)
                    compressed_pkg::COMPRESSED_OP_IMM: begin
                        uop.alu_op = alu_operation(parcel.funct3, parcel.alternate);
                        uop.alu_b_imm = 1'b1;
                        uses_rs1 = 1'b1;
                        writes_rd = 1'b1;
                    end

                    compressed_pkg::COMPRESSED_OP: begin
                        uop.alu_op = alu_operation(parcel.funct3, parcel.alternate);
                        uses_rs1 = 1'b1;
                        uses_rs2 = 1'b1;
                        writes_rd = 1'b1;
                    end

                    compressed_pkg::COMPRESSED_LUI: begin
                        uop.alu_a = A_ZERO;
                        uop.alu_b_imm = 1'b1;
                        writes_rd = 1'b1;
                    end

                    compressed_pkg::COMPRESSED_LOAD: begin
                        uop.kind = KIND_LOAD;
                        uop.fu_class = FU_MEM;
                        uop.alu_b_imm = 1'b1;
                        uses_rs1 = 1'b1;
                        writes_rd = 1'b1;
                    end

                    compressed_pkg::COMPRESSED_STORE: begin
                        uop.kind = KIND_STORE;
                        uop.fu_class = FU_MEM;
                        uop.alu_b_imm = 1'b1;
                        uses_rs1 = 1'b1;
                        uses_rs2 = 1'b1;
                    end

                    compressed_pkg::COMPRESSED_JAL: begin
                        uop.kind = KIND_JAL;
                        writes_rd = 1'b1;
                    end

                    compressed_pkg::COMPRESSED_JALR: begin
                        uop.kind = KIND_JALR;
                        uop.alu_b_imm = 1'b1;
                        uses_rs1 = 1'b1;
                        writes_rd = 1'b1;
                    end

                    // c.beqz, c.bnez: funct3 bit 0 selects BNE.
                    default: begin
                        uop.kind = KIND_BRANCH;
                        uop.condition = branch_condition_t'(parcel.funct3);
                        uses_rs1 = 1'b1;
                        uses_rs2 = 1'b1;
                    end
                endcase
            end
        end
        else begin
            uop.rd = rd;
            uop.rs1 = rs1;
            uop.rs2 = rs2;
            uop.imm = word_immediate;
            case (opcode_t'(instruction[6:0]))
                RTYPE: begin
                    uses_rs1 = 1'b1;
                    uses_rs2 = 1'b1;
                    writes_rd = 1'b1;
                    if (funct7 == 7'h01) begin
                        illegal = !M_EXTENSION;
                        if (funct3[2]) begin
                            uop.kind = KIND_DIV;
                            uop.fu_class = FU_DIV;
                            uop.div_op = divop_t'(funct3[1:0]);
                        end
                        else begin
                            uop.kind = KIND_MUL;
                            uop.fu_class = FU_MUL;
                            uop.mul_op = mulop_t'(funct3[1:0]);
                        end
                    end
                    else begin
                        // funct7 0x20 is legal only for SUB and SRA.
                        illegal = !(funct7 == 7'h00 || (funct7 == 7'h20 && (funct3 == 3'b000 || funct3 == 3'b101)));
                        uop.alu_op = alu_operation(funct3, instruction[30]);
                    end
                end

                ITYPE: begin
                    uses_rs1 = 1'b1;
                    writes_rd = 1'b1;
                    uop.alu_b_imm = 1'b1;
                    uop.alu_op = alu_operation(funct3, funct3 == 3'b101 && instruction[30]);
                    case (funct3)
                        3'b001: begin
                            illegal = funct7 != 7'h00;
                        end

                        3'b101: begin
                            illegal = !(funct7 == 7'h00 || funct7 == 7'h20);
                        end

                        default: begin
                            illegal = 1'b0;
                        end
                    endcase
                end

                LUI: begin
                    illegal = 1'b0;
                    writes_rd = 1'b1;
                    uop.alu_a = A_ZERO;
                    uop.alu_b_imm = 1'b1;
                end

                AUIPC: begin
                    illegal = 1'b0;
                    writes_rd = 1'b1;
                    uop.alu_a = A_PC;
                    uop.alu_b_imm = 1'b1;
                end

                LOAD: begin
                    illegal = !(funct3 inside {3'b000, 3'b001, 3'b010, 3'b100, 3'b101});
                    uses_rs1 = 1'b1;
                    writes_rd = 1'b1;
                    uop.kind = KIND_LOAD;
                    uop.fu_class = FU_MEM;
                    uop.alu_b_imm = 1'b1;
                    uop.load_unsigned = funct3[2];
                    uop.size = funct3[1:0] == 2'b00 ? ACCESS_BYTE :
                        (funct3[1:0] == 2'b01 ? ACCESS_HALF : ACCESS_WORD);
                end

                STYPE: begin
                    illegal = !(funct3 inside {3'b000, 3'b001, 3'b010});
                    uses_rs1 = 1'b1;
                    uses_rs2 = 1'b1;
                    uop.kind = KIND_STORE;
                    uop.fu_class = FU_MEM;
                    uop.alu_b_imm = 1'b1;
                    uop.size = funct3[1:0] == 2'b00 ? ACCESS_BYTE :
                        (funct3[1:0] == 2'b01 ? ACCESS_HALF : ACCESS_WORD);
                end

                // funct3 010 and 011 are reserved.
                BTYPE: begin
                    illegal = funct3[2:1] == 2'b01;
                    uses_rs1 = 1'b1;
                    uses_rs2 = 1'b1;
                    uop.kind = KIND_BRANCH;
                    uop.condition = branch_condition_t'(funct3);
                end

                JAL: begin
                    illegal = 1'b0;
                    writes_rd = 1'b1;
                    uop.kind = KIND_JAL;
                end

                JALR: begin
                    illegal = funct3 != 3'b000;
                    uses_rs1 = 1'b1;
                    writes_rd = 1'b1;
                    uop.kind = KIND_JALR;
                    uop.alu_b_imm = 1'b1;
                end

                // MISC-MEM: FENCE (funct3 000) ignores its other fields, as
                // Base's decode does; FENCE.I is funct3 001.
                7'b0001111: begin
                    illegal = !(funct3 inside {3'b000, 3'b001});
                    uop.kind = funct3[0] ? KIND_FENCE_I : KIND_FENCE;
                    uop.no_cost = 1'b1;
                    uop.serialize_after = funct3[0];
                end

                SYSTEM: begin
                    uop.no_cost = 1'b1;
                    uop.serialize_after = 1'b1;
                    if (funct3 == 3'b000) begin
                        case (instruction)
                            32'h00000073: begin
                                illegal = 1'b0;
                                uop.kind = KIND_ECALL;
                            end

                            32'h00100073: begin
                                illegal = 1'b0;
                                uop.kind = KIND_EBREAK;
                            end

                            // MRET is timed as IntAlu (gem5 gives it no
                            // No_OpClass).
                            32'h30200073: begin
                                illegal = 1'b0;
                                uop.kind = KIND_MRET;
                                uop.no_cost = 1'b0;
                            end

                            32'h10500073: begin
                                illegal = 1'b0;
                                uop.kind = KIND_WFI;
                            end

                            default: begin
                            end
                        endcase
                    end
                    // funct3 100 is reserved. CSRRW/CSRRS/CSRRC have
                    // funct3[1:0] 01/10/11 and read rs1; funct3[2] selects
                    // the immediate forms, whose operand is the rs1 field.
                    else if (funct3 != 3'b100) begin
                        illegal = 1'b0;
                        uop.kind = KIND_CSR;
                        uop.csr_op = funct3[1:0] == 2'b01 ? CSR_WRITE :
                            (funct3[1:0] == 2'b10 ? CSR_SET : CSR_CLEAR);
                        uop.csr_immediate = funct3[2];
                        uop.csr_address = instruction[31:20];
                        uop.imm = {27'b0, rs1};
                        uses_rs1 = !funct3[2];
                        writes_rd = 1'b1;
                        // CSRRW does not read the CSR with rd = x0; CSRRS
                        // and CSRRC do not write it with a zero rs1 field.
                        uop.csr_read = funct3[1:0] != 2'b01 || rd != 5'd0;
                        uop.csr_write = funct3[1:0] == 2'b01 || rs1 != 5'd0;
                    end
                end

                default: begin
                end
            endcase

            if (E_EXTENSION && ((uses_rs1 && rs1[4]) || (uses_rs2 && rs2[4]) || (writes_rd && rd[4]))) begin
                illegal = 1'b1;
            end
        end

        uop.read_rs1 = uses_rs1 && uop.rs1 != 5'd0;
        uop.read_rs2 = uses_rs2 && uop.rs2 != 5'd0;
        uop.write_rd = writes_rd && uop.rd != 5'd0;

        // A faulting micro-op keeps no operands or destination. With a fetch
        // fault the instruction field holds an address, so flags means nothing.
        if (fetched.access_fault || illegal) begin
            uop.kind = KIND_FAULT;
            uop.fu_class = FU_INT;
            uop.no_cost = !fetched.access_fault && !zero_addi4spn;
            uop.any_unit = fetched.access_fault;
            uop.read_rs1 = 1'b0;
            uop.read_rs2 = 1'b0;
            uop.write_rd = 1'b0;
            uop.is_call = flags.is_call && !fetched.access_fault;
            uop.is_return = flags.is_return && !fetched.access_fault;
            uop.serialize_after = flags.predicted && instruction[6:0] == SYSTEM && !fetched.access_fault;
            uop.csr_read = 1'b0;
            uop.csr_write = 1'b0;
            uop.imm = instruction;
            uop.fault_cause = fetched.access_fault ? trap_causes_pkg::INSTRUCTION_ACCESS_FAULT[7:0] :
                trap_causes_pkg::ILLEGAL_INSTRUCTION[7:0];
            if (fetched.access_fault) begin
                uop.instruction = '0;
                uop.compressed = 1'b0;
            end
        end
    end
endmodule
`endif // UOP_DECODER
