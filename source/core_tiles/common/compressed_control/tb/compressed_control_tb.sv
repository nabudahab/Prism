`timescale 1ns/1ps
`include "riscv_pkg.vh"
`include "compressed_pkg.vh"

// compressed_control trials, one DUT each: E_EXTENSION=0 (RV32C) and
// E_EXTENSION=1 (RV32EC). The reference is expand(), a bench-local RV32C
// expansion that returns 32'h0 for a reserved parcel, and reference(), which
// reads the expected opcode, funct3, bit 30, registers and immediate from
// that 32-bit expansion.
// assembler_pairs: GNU as encodings that set every immediate bit of each
// format; expand() must give the assembler's expansion.
// all_parcels: every parcel with [1:0] != 2'b11 against reference(). Each
// check compares illegal and ebreak; for any other legal parcel it also
// compares opcode and every field the expansion uses (shift immediates in
// bits [4:0] only). The illegal parcel count matches Spike's: 20329 under
// RV32C and 27481 under RV32EC.
// Case files beside this bench use compressed_control_tb_<case>.svh.
// Cases: parcels across parameter trials.
// Run: make sim source/core_tiles/common/compressed_control/component.toml BENCH=compressed_control_tb
module compressed_control_tb;
    import riscv_pkg::*;
    import compressed_pkg::*;
    localparam int TRIALS = 2;
    bit [TRIALS-1:0] done;

    function automatic word_t i_type(input logic [11:0] imm12, input regidx_t source1,
            input logic [2:0] funct3, input regidx_t destination, input logic [6:0] opcode);
        return {imm12, source1, funct3, destination, opcode};
    endfunction

    function automatic word_t r_type(input logic [6:0] funct7, input regidx_t source2,
            input regidx_t source1, input logic [2:0] funct3, input regidx_t destination);
        return {funct7, source2, source1, funct3, destination, 7'h33};
    endfunction

    function automatic word_t s_type(input logic [11:0] imm12, input regidx_t source2,
            input regidx_t source1);
        return {imm12[11:5], source2, source1, 3'b010, imm12[4:0], 7'h23};
    endfunction

    function automatic word_t b_type(input logic [12:0] offset, input regidx_t source1,
            input logic [2:0] funct3);
        return {offset[12], offset[10:5], 5'd0, source1, funct3, offset[4:1], offset[11], 7'h63};
    endfunction

    function automatic word_t j_type(input logic [20:0] offset, input regidx_t destination);
        return {offset[20], offset[10:1], offset[11], offset[19:12], destination, 7'h6f};
    endfunction

    // RV32C expansion written from the specification's field tables; 32'h0
    // for a reserved parcel. Under E, reference() rejects x16-x31 operands.
    function automatic word_t expand(input logic [15:0] c);
        regidx_t full_rd;
        regidx_t full_rs2;
        regidx_t rd_prime;
        regidx_t rs1_prime;
        logic [11:0] ci_imm;
        logic [9:0] nzuimm;
        logic [6:0] word_offset;
        logic [11:0] jump_offset;
        logic [9:0] sp_adjust;
        logic [8:0] branch_offset;
        logic [7:0] sp_offset;
        word_t expansion;

        full_rd = c[11:7];
        full_rs2 = c[6:2];
        rd_prime = {2'b01, c[4:2]};
        rs1_prime = {2'b01, c[9:7]};
        ci_imm = {{7{c[12]}}, c[6:2]};

        nzuimm = '0;
        nzuimm[5:4] = c[12:11];
        nzuimm[9:6] = c[10:7];
        nzuimm[2] = c[6];
        nzuimm[3] = c[5];

        word_offset = '0;
        word_offset[5:3] = c[12:10];
        word_offset[2] = c[6];
        word_offset[6] = c[5];

        jump_offset = '0;
        jump_offset[11] = c[12];
        jump_offset[4] = c[11];
        jump_offset[9:8] = c[10:9];
        jump_offset[10] = c[8];
        jump_offset[6] = c[7];
        jump_offset[7] = c[6];
        jump_offset[3:1] = c[5:3];
        jump_offset[5] = c[2];

        sp_adjust = '0;
        sp_adjust[9] = c[12];
        sp_adjust[4] = c[6];
        sp_adjust[6] = c[5];
        sp_adjust[8:7] = c[4:3];
        sp_adjust[5] = c[2];

        branch_offset = '0;
        branch_offset[8] = c[12];
        branch_offset[4:3] = c[11:10];
        branch_offset[7:6] = c[6:5];
        branch_offset[2:1] = c[4:3];
        branch_offset[5] = c[2];

        expansion = 32'h0;
        case ({c[1:0], c[15:13]})
            5'b00_000: begin
                if (nzuimm != 0) begin
                    expansion = i_type({2'b0, nzuimm}, 5'd2, 3'b000, rd_prime, 7'h13);
                end
            end

            5'b00_010: begin
                expansion = i_type({5'b0, word_offset}, rs1_prime, 3'b010, rd_prime, 7'h03);
            end

            5'b00_110: begin
                expansion = s_type({5'b0, word_offset}, rd_prime, rs1_prime);
            end

            5'b01_000: begin
                expansion = i_type(ci_imm, full_rd, 3'b000, full_rd, 7'h13);
            end

            5'b01_001: begin
                expansion = j_type({{9{jump_offset[11]}}, jump_offset}, 5'd1);
            end

            5'b01_010: begin
                expansion = i_type(ci_imm, 5'd0, 3'b000, full_rd, 7'h13);
            end

            5'b01_011: begin
                if (full_rd == 2 && sp_adjust != 0) begin
                    expansion = i_type({{2{sp_adjust[9]}}, sp_adjust}, 5'd2, 3'b000, 5'd2, 7'h13);
                end
                else if (full_rd != 2 && ci_imm != 0) begin
                    expansion = {{15{c[12]}}, c[6:2], full_rd, 7'h37};
                end
            end

            5'b01_100: begin
                case (c[11:10])
                    2'b00: begin
                        if (!c[12]) begin
                            expansion = i_type({7'b0000000, c[6:2]}, rs1_prime, 3'b101, rs1_prime, 7'h13);
                        end
                    end

                    2'b01: begin
                        if (!c[12]) begin
                            expansion = i_type({7'b0100000, c[6:2]}, rs1_prime, 3'b101, rs1_prime, 7'h13);
                        end
                    end

                    2'b10: begin
                        expansion = i_type(ci_imm, rs1_prime, 3'b111, rs1_prime, 7'h13);
                    end

                    default: begin
                        if (!c[12]) begin
                            case (c[6:5])
                                2'b00: begin
                                    expansion = r_type(7'b0100000, rd_prime, rs1_prime, 3'b000, rs1_prime);
                                end

                                2'b01: begin
                                    expansion = r_type(7'b0000000, rd_prime, rs1_prime, 3'b100, rs1_prime);
                                end

                                2'b10: begin
                                    expansion = r_type(7'b0000000, rd_prime, rs1_prime, 3'b110, rs1_prime);
                                end

                                default: begin
                                    expansion = r_type(7'b0000000, rd_prime, rs1_prime, 3'b111, rs1_prime);
                                end
                            endcase
                        end
                    end
                endcase
            end

            5'b01_101: begin
                expansion = j_type({{9{jump_offset[11]}}, jump_offset}, 5'd0);
            end

            5'b01_110: begin
                expansion = b_type({{4{branch_offset[8]}}, branch_offset}, rs1_prime, 3'b000);
            end

            5'b01_111: begin
                expansion = b_type({{4{branch_offset[8]}}, branch_offset}, rs1_prime, 3'b001);
            end

            5'b10_000: begin
                if (!c[12]) begin
                    expansion = i_type({7'b0000000, c[6:2]}, full_rd, 3'b001, full_rd, 7'h13);
                end
            end

            5'b10_010: begin
                sp_offset = '0;
                sp_offset[5] = c[12];
                sp_offset[4:2] = c[6:4];
                sp_offset[7:6] = c[3:2];
                if (full_rd != 0) begin
                    expansion = i_type({4'b0, sp_offset}, 5'd2, 3'b010, full_rd, 7'h03);
                end
            end

            5'b10_100: begin
                if (!c[12] && full_rs2 == 0 && full_rd != 0) begin
                    expansion = i_type(12'd0, full_rd, 3'b000, 5'd0, 7'h67);
                end
                else if (!c[12] && full_rs2 != 0) begin
                    expansion = r_type(7'b0000000, full_rs2, 5'd0, 3'b000, full_rd);
                end
                else if (c[12] && full_rs2 == 0 && full_rd == 0) begin
                    expansion = 32'h00100073; // ebreak
                end
                else if (c[12] && full_rs2 == 0) begin
                    expansion = i_type(12'd0, full_rd, 3'b000, 5'd1, 7'h67);
                end
                else if (c[12]) begin
                    expansion = r_type(7'b0000000, full_rs2, full_rd, 3'b000, full_rd);
                end
            end

            5'b10_110: begin
                sp_offset = '0;
                sp_offset[5:2] = c[12:9];
                sp_offset[7:6] = c[8:7];
                expansion = s_type({4'b0, sp_offset}, full_rs2, 5'd2);
            end

            default: begin
                ;
            end
        endcase
        return expansion;
    endfunction

    typedef struct packed {
        logic reads_rs1;
        logic reads_rs2;
        logic writes_rd;
        logic uses_funct3;
        logic uses_alternate;
        logic shift;
        compressed_decode_t decode;
    } reference_t;

    // Expected decode of a parcel from its expansion. Under E an expansion
    // operand in x16-x31 makes the parcel illegal.
    function automatic reference_t reference(input word_t expansion, input bit e_extension);
        reference_t expected;
        expected = '0;
        expected.decode.rd = expansion[11:7];
        expected.decode.rs1 = expansion[19:15];
        expected.decode.rs2 = expansion[24:20];
        expected.decode.funct3 = expansion[14:12];
        expected.decode.alternate = expansion[30];
        expected.uses_funct3 = 1'b1;
        case (expansion[6:0])
            7'h13: begin
                expected.decode.opcode = COMPRESSED_OP_IMM;
                expected.reads_rs1 = 1'b1;
                expected.writes_rd = 1'b1;
                expected.shift = expansion[13:12] == 2'b01;
                expected.uses_alternate = expected.shift;
                expected.decode.imm = {{20{expansion[31]}}, expansion[31:20]};
            end

            7'h33: begin
                expected.decode.opcode = COMPRESSED_OP;
                expected.reads_rs1 = 1'b1;
                expected.reads_rs2 = 1'b1;
                expected.writes_rd = 1'b1;
                expected.uses_alternate = 1'b1;
            end

            7'h37: begin
                expected.decode.opcode = COMPRESSED_LUI;
                expected.writes_rd = 1'b1;
                expected.uses_funct3 = 1'b0;
                expected.decode.imm = {expansion[31:12], 12'b0};
            end

            7'h03: begin
                expected.decode.opcode = COMPRESSED_LOAD;
                expected.reads_rs1 = 1'b1;
                expected.writes_rd = 1'b1;
                expected.decode.imm = {{20{expansion[31]}}, expansion[31:20]};
            end

            7'h23: begin
                expected.decode.opcode = COMPRESSED_STORE;
                expected.reads_rs1 = 1'b1;
                expected.reads_rs2 = 1'b1;
                expected.decode.imm = {{20{expansion[31]}}, expansion[31:25], expansion[11:7]};
            end

            7'h6f: begin
                expected.decode.opcode = COMPRESSED_JAL;
                expected.writes_rd = 1'b1;
                expected.uses_funct3 = 1'b0;
                expected.decode.imm = {{12{expansion[31]}}, expansion[19:12], expansion[20],
                    expansion[30:21], 1'b0};
            end

            7'h67: begin
                expected.decode.opcode = COMPRESSED_JALR;
                expected.reads_rs1 = 1'b1;
                expected.writes_rd = 1'b1;
                expected.decode.imm = {{20{expansion[31]}}, expansion[31:20]};
            end

            7'h63: begin
                expected.decode.opcode = COMPRESSED_BRANCH;
                expected.reads_rs1 = 1'b1;
                expected.reads_rs2 = 1'b1;
                expected.decode.imm = {{19{expansion[31]}}, expansion[31], expansion[7],
                    expansion[30:25], expansion[11:8], 1'b0};
            end

            default: begin
                expected.decode.ebreak = expansion == 32'h00100073;
                expected.decode.illegal = !expected.decode.ebreak;
            end
        endcase
        if (e_extension && ((expected.reads_rs1 && expected.decode.rs1[4]) ||
                (expected.reads_rs2 && expected.decode.rs2[4]) ||
                (expected.writes_rd && expected.decode.rd[4]))) begin
            expected.decode.illegal = 1'b1;
        end
        return expected;
    endfunction

    typedef struct packed {
        logic [15:0] parcel;
        word_t expansion;
    } assembler_pair_t;

    // Encodings from GNU as with -march=rv32ic and -march=rv32i.
    localparam assembler_pair_t ASSEMBLER_PAIRS[58] = '{
        '{16'h1fe0, 32'h3fc10413}, // c.addi4spn s0, sp, 1020 = addi s0, sp, 1020
        '{16'h0adc, 32'h15410793}, // c.addi4spn a5, sp, 340 = addi a5, sp, 340
        '{16'h152c, 32'h2a810593}, // c.addi4spn a1, sp, 680 = addi a1, sp, 680
        '{16'h5fe8, 32'h07c7a503}, // c.lw a0, 124(a5) = lw a0, 124(a5)
        '{16'h4864, 32'h05442483}, // c.lw s1, 84(s0) = lw s1, 84(s0)
        '{16'h5698, 32'h0286a703}, // c.lw a4, 40(a3) = lw a4, 40(a3)
        '{16'hdfe8, 32'h06a7ae23}, // c.sw a0, 124(a5) = sw a0, 124(a5)
        '{16'hc864, 32'h04942a23}, // c.sw s1, 84(s0) = sw s1, 84(s0)
        '{16'hd698, 32'h02e6a423}, // c.sw a4, 40(a3) = sw a4, 40(a3)
        '{16'h0001, 32'h00000013}, // c.nop = addi x0, x0, 0
        '{16'h1501, 32'hfe050513}, // c.addi a0, -32 = addi a0, a0, -32
        '{16'h02d5, 32'h01528293}, // c.addi t0, 21 = addi t0, t0, 21
        '{16'h1fa9, 32'hfeaf8f93}, // c.addi t6, -22 = addi t6, t6, -22
        '{16'h3001, 32'h801ff0ef}, // c.jal .-2048 = jal ra, .-2048
        '{16'h2ffd, 32'h7fe000ef}, // c.jal .+2046 = jal ra, .+2046
        '{16'h2b91, 32'h554000ef}, // c.jal .+1364 = jal ra, .+1364
        '{16'h346d, 32'haabff0ef}, // c.jal .-1366 = jal ra, .-1366
        '{16'h5501, 32'hfe000513}, // c.li a0, -32 = addi a0, x0, -32
        '{16'h4655, 32'h01500613}, // c.li a2, 21 = addi a2, x0, 21
        '{16'h7101, 32'he0010113}, // c.addi16sp sp, -512 = addi sp, sp, -512
        '{16'h617d, 32'h1f010113}, // c.addi16sp sp, 496 = addi sp, sp, 496
        '{16'h6171, 32'h15010113}, // c.addi16sp sp, 336 = addi sp, sp, 336
        '{16'h710d, 32'hea010113}, // c.addi16sp sp, -352 = addi sp, sp, -352
        '{16'h7501, 32'hfffe0537}, // c.lui a0, 0xfffe0 = lui a0, 0xfffe0
        '{16'h6355, 32'h00015337}, // c.lui t1, 0x15 = lui t1, 0x15
        '{16'h7da9, 32'hfffeadb7}, // c.lui s11, 0xfffea = lui s11, 0xfffea
        '{16'h817d, 32'h01f55513}, // c.srli a0, 31 = srli a0, a0, 31
        '{16'h84d5, 32'h4154d493}, // c.srai s1, 21 = srai s1, s1, 21
        '{16'h87a9, 32'h40a7d793}, // c.srai a5, 10 = srai a5, a5, 10
        '{16'h9ba9, 32'hfea7f793}, // c.andi a5, -22 = andi a5, a5, -22
        '{16'h8ad5, 32'h0156f693}, // c.andi a3, 21 = andi a3, a3, 21
        '{16'h8c1d, 32'h40f40433}, // c.sub s0, a5 = sub s0, s0, a5
        '{16'h8db1, 32'h00c5c5b3}, // c.xor a1, a2 = xor a1, a1, a2
        '{16'h8ec5, 32'h0096e6b3}, // c.or a3, s1 = or a3, a3, s1
        '{16'h8f69, 32'h00a77733}, // c.and a4, a0 = and a4, a4, a0
        '{16'hb001, 32'h801ff06f}, // c.j .-2048 = jal x0, .-2048
        '{16'haffd, 32'h7fe0006f}, // c.j .+2046 = jal x0, .+2046
        '{16'hab91, 32'h5540006f}, // c.j .+1364 = jal x0, .+1364
        '{16'hb46d, 32'haabff06f}, // c.j .-1366 = jal x0, .-1366
        '{16'hd001, 32'hf00400e3}, // c.beqz s0, .-256 = beq s0, x0, .-256
        '{16'hcffd, 32'h0e078f63}, // c.beqz a5, .+254 = beq a5, x0, .+254
        '{16'he54d, 32'h0a051563}, // c.bnez a0, .+170 = bne a0, x0, .+170
        '{16'hf8b1, 32'hf4049ae3}, // c.bnez s1, .-172 = bne s1, x0, .-172
        '{16'h057e, 32'h01f51513}, // c.slli a0, 31 = slli a0, a0, 31
        '{16'h0fd6, 32'h015f9f93}, // c.slli t6, 21 = slli t6, t6, 21
        '{16'h557e, 32'h0fc12503}, // c.lwsp a0, 252(sp) = lw a0, 252(sp)
        '{16'h5daa, 32'h0a812d83}, // c.lwsp s11, 168(sp) = lw s11, 168(sp)
        '{16'h40d6, 32'h05412083}, // c.lwsp ra, 84(sp) = lw ra, 84(sp)
        '{16'h8502, 32'h00050067}, // c.jr a0 = jalr x0, 0(a0)
        '{16'h8f82, 32'h000f8067}, // c.jr t6 = jalr x0, 0(t6)
        '{16'h9282, 32'h000280e7}, // c.jalr t0 = jalr ra, 0(t0)
        '{16'h857e, 32'h01f00533}, // c.mv a0, t6 = add a0, x0, t6
        '{16'h942e, 32'h00b40433}, // c.add s0, a1 = add s0, s0, a1
        '{16'h9f7e, 32'h01ff0f33}, // c.add t5, t6 = add t5, t5, t6
        '{16'h9002, 32'h00100073}, // c.ebreak = ebreak
        '{16'hdfaa, 32'h0ea12e23}, // c.swsp a0, 252(sp) = sw a0, 252(sp)
        '{16'hd57e, 32'h0bf12423}, // c.swsp t6, 168(sp) = sw t6, 168(sp)
        '{16'hca86, 32'h04112a23}  // c.swsp ra, 84(sp) = sw ra, 84(sp)
    };

    for (genvar trial = 0; trial < TRIALS; trial++) begin : trials
        `include "compressed_control_tb_parcels.svh"
    end

    initial begin
        wait (&done);
        $display("PASS compressed_control_tb: all trials");
        $finish;
    end
endmodule
