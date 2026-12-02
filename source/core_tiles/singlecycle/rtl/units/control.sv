`include "control_if.vh"

// Combinational opcode/funct decoder. The datapath gates decoded side
// effects with retirement and checks illegal before issuing data accesses.
// E_EXTENSION rejects upper integer operands while preserving immediate fields.
// A_EXTENSION decodes LR.W, SC.W and the AMO*.W group; without it they are illegal.
module control(control_if.c cif);
    import core_uarch_pkg::*;
    import control_types_pkg::*;
    logic [6:0] opcode;
    logic [6:0] funct7;
    logic [4:0] funct5; // atomic operation; bits 26:25 are aq/rl
    logic [2:0] funct3;
    logic read_rs1;
    logic read_rs2;
    assign opcode = cif.instruction[6:0];
    assign funct3 = cif.instruction[14:12];
    assign funct7 = cif.instruction[31:25];
    assign funct5 = cif.instruction[31:27];

    always_comb begin
        cif.control = '0;
        cif.control.alu_op = ALU_ADD;
        cif.control.reg_src = ALU_OUT;
        cif.control.pc_src = CONTINUE;
        cif.control.size = ACCESS_WORD;
        read_rs1 = 1'b0;
        read_rs2 = 1'b0;
        case (opcode)
            7'h37: begin
                // LUI
                cif.control.reg_write = 1;
                cif.control.reg_src = R_IMMEDIATE;
            end

            7'h17: begin
                // AUIPC
                cif.control.reg_write = 1;
                cif.control.alu_src_a_pc = 1;
                cif.control.alu_src_b_imm = 1;
            end

            7'h6f: begin
                // JAL
                cif.control.reg_write = 1;
                cif.control.reg_src = RETURN_ADDRESS;
                cif.control.pc_src = BRANCH;
            end

            7'h67: begin
                // JALR
                read_rs1 = 1'b1;
                cif.control.reg_write = 1;
                cif.control.reg_src = RETURN_ADDRESS;
                cif.control.alu_src_b_imm = 1;
                cif.control.pc_src = PC_JALR;
                cif.control.illegal = funct3 != 0;
            end

            // Equality/signed branches compare SUB flags; unsigned branches
            // use the zero flag of the SLTU result (see branch_control.sv).
            7'h63: begin
                read_rs1 = 1'b1;
                read_rs2 = 1'b1;
                cif.control.pc_src = BRANCH;
                cif.control.alu_op = ALU_SUB;
                case (funct3)
                    0, 1, 4, 5: begin // BEQ, BNE, BLT, BGE keep SUB
                        ;
                    end

                    6, 7: begin
                        cif.control.alu_op = ALU_SLTU;
                    end

                    default: begin
                        cif.control.illegal = 1;
                    end
                endcase
            end

            7'h13, 7'h33: begin // Immediate/register integer ALU
                read_rs1 = 1'b1;
                read_rs2 = opcode == 7'h33;
                cif.control.reg_write = 1;
                cif.control.alu_src_b_imm = opcode == 7'h13;
                case (funct3)
                    0: begin
                        cif.control.alu_op = opcode == 7'h33 && funct7 == 7'h20 ? ALU_SUB : ALU_ADD;
                    end

                    1: begin
                        cif.control.alu_op = ALU_SLL;
                    end

                    2: begin
                        cif.control.alu_op = ALU_SLT;
                    end

                    3: begin
                        cif.control.alu_op = ALU_SLTU;
                    end

                    4: begin
                        cif.control.alu_op = ALU_XOR;
                    end

                    5: begin
                        cif.control.alu_op = funct7 == 7'h20 ? ALU_SRA : ALU_SRL;
                    end

                    6: begin
                        cif.control.alu_op = ALU_OR;
                    end

                    7: begin
                        cif.control.alu_op = ALU_AND;
                    end
                endcase
                if (opcode == 7'h33) begin
                    cif.control.illegal = funct7 != 0 && !(funct7 == 7'h20 && (funct3 == 0 || funct3 == 5));
                end
                else if (funct3 == 1) begin
                    cif.control.illegal = funct7 != 0;
                end
                else if (funct3 == 5) begin
                    cif.control.illegal = funct7 != 0 && funct7 != 7'h20;
                end
            end

            7'h03: begin // Loads
                read_rs1 = 1'b1;
                cif.control.mem_read = 1;
                cif.control.reg_write = 1;
                cif.control.reg_src = MEM_DATA;
                cif.control.alu_src_b_imm = 1;
                cif.control.load_unsigned = funct3[2];
                case (funct3)
                    0, 4: begin
                        cif.control.size = ACCESS_BYTE;
                    end

                    1, 5: begin
                        cif.control.size = ACCESS_HALF;
                    end

                    2: begin
                        cif.control.size = ACCESS_WORD;
                    end

                    default: begin
                        cif.control.illegal = 1;
                    end
                endcase
            end

            7'h23: begin // Stores
                read_rs1 = 1'b1;
                read_rs2 = 1'b1;
                cif.control.mem_write = 1;
                cif.control.alu_src_b_imm = 1;
                case (funct3)
                    0: begin
                        cif.control.size = ACCESS_BYTE;
                    end

                    1: begin
                        cif.control.size = ACCESS_HALF;
                    end

                    2: begin
                        cif.control.size = ACCESS_WORD;
                    end

                    default: begin
                        cif.control.illegal = 1;
                    end
                endcase
            end

            // Atomics address rs1 without an offset and write rd from the memory
            // result: the loaded word, the SC code or the AMO's old value. aq/rl
            // need no action because every access completes before the next
            // instruction issues.
            7'h2f: begin
                if (A_EXTENSION) begin
                    read_rs1 = 1'b1;
                    read_rs2 = funct5 != 5'h02;
                    cif.control.atomic = 1;
                    cif.control.reg_write = 1;
                    cif.control.reg_src = MEM_DATA;
                    // An AMO reads, then writes the ALU result of the old value and rs2.
                    cif.control.mem_read = 1;
                    cif.control.mem_write = 1;
                    case (funct5)
                        5'h02: begin // LR.W; its rs2 field must be zero
                            cif.control.mem_write = 0;
                            cif.control.illegal = cif.instruction[24:20] != 0;
                        end

                        5'h03: begin // SC.W
                            cif.control.mem_read = 0;
                        end

                        5'h01: begin // AMOSWAP.W
                            cif.control.alu_op = ALU_PASS_B;
                        end

                        5'h00: begin // AMOADD.W
                            cif.control.alu_op = ALU_ADD;
                        end

                        5'h04: begin // AMOXOR.W
                            cif.control.alu_op = ALU_XOR;
                        end

                        5'h0c: begin // AMOAND.W
                            cif.control.alu_op = ALU_AND;
                        end

                        5'h08: begin // AMOOR.W
                            cif.control.alu_op = ALU_OR;
                        end

                        5'h10: begin // AMOMIN.W
                            cif.control.alu_op = ALU_MIN;
                        end

                        5'h14: begin // AMOMAX.W
                            cif.control.alu_op = ALU_MAX;
                        end

                        5'h18: begin // AMOMINU.W
                            cif.control.alu_op = ALU_MINU;
                        end

                        5'h1c: begin // AMOMAXU.W
                            cif.control.alu_op = ALU_MAXU;
                        end

                        default: begin
                            cif.control.illegal = 1;
                        end
                    endcase
                    // RV32 has only the word forms.
                    if (funct3 != 3'h2) begin
                        cif.control.illegal = 1;
                    end
                end
                else begin
                    cif.control.illegal = 1;
                end
            end

            // Both fences clean data; FENCE.I also invalidates instruction state.
            7'h0f: begin
                cif.control.fence = funct3 == 0 || funct3 == 1;
                cif.control.fence_i = funct3 == 1;
                cif.control.illegal = funct3 != 0 && funct3 != 1;
            end

            7'h73: begin // Machine control and CSR operations
                if (funct3 == 0) begin
                    case (cif.instruction)
                        32'h00000073: begin // ECALL
                            cif.control.ecall = 1;
                        end

                        32'h00100073: begin // EBREAK
                            cif.control.ebreak = 1;
                        end

                        32'h30200073: begin // MRET
                            cif.control.mret = 1;
                        end

                        32'h10500073: begin // WFI
                            cif.control.wfi = 1;
                        end

                        default: begin
                            cif.control.illegal = 1;
                        end
                    endcase
                end
                else begin
                    // funct3 4 is reserved. Address existence and read-only
                    // writes are checked by csr_file through the datapath.
                    cif.control.csr = 1;
                    read_rs1 = !funct3[2];
                    cif.control.reg_write = 1;
                    cif.control.illegal = funct3 == 4;
                end
            end

            default: begin
                cif.control.illegal = 1;
            end
        endcase

        if (E_EXTENSION &&
            ((read_rs1 && cif.instruction[19]) ||
            (read_rs2 && cif.instruction[24]) ||
            (cif.control.reg_write && cif.instruction[11]))) begin
            cif.control.illegal = 1'b1;
        end
    end
endmodule
