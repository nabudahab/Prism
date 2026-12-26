// uop_decoder_tb case integer: integer computation of RV32I and M, with its reserved encodings.
// Run: make sim source/core_tiles/minor/core.toml BENCH=uop_decoder_tb

task automatic check_integer();
    logic [2:0] funct3;

    decode("add x3, x1, x2", r_type(7'h00, 2, 1, 3'b000, 3, 7'b0110011));
    expect_class(KIND_ALU, FU_INT, 1'b0, 1'b0);
    expect_registers(3, 1, 2);
    expect_alu(ALU_ADD, A_RS1, 1'b0);
    decode("sub x3, x1, x2", r_type(7'h20, 2, 1, 3'b000, 3, 7'b0110011));
    expect_alu(ALU_SUB, A_RS1, 1'b0);
    decode("sll x3, x1, x2", r_type(7'h00, 2, 1, 3'b001, 3, 7'b0110011));
    expect_alu(ALU_SLL, A_RS1, 1'b0);
    decode("slt x3, x1, x2", r_type(7'h00, 2, 1, 3'b010, 3, 7'b0110011));
    expect_alu(ALU_SLT, A_RS1, 1'b0);
    decode("sltu x3, x1, x2", r_type(7'h00, 2, 1, 3'b011, 3, 7'b0110011));
    expect_alu(ALU_SLTU, A_RS1, 1'b0);
    decode("xor x3, x1, x2", r_type(7'h00, 2, 1, 3'b100, 3, 7'b0110011));
    expect_alu(ALU_XOR, A_RS1, 1'b0);
    decode("srl x3, x1, x2", r_type(7'h00, 2, 1, 3'b101, 3, 7'b0110011));
    expect_alu(ALU_SRL, A_RS1, 1'b0);
    decode("sra x3, x1, x2", r_type(7'h20, 2, 1, 3'b101, 3, 7'b0110011));
    expect_alu(ALU_SRA, A_RS1, 1'b0);
    decode("or x3, x1, x2", r_type(7'h00, 2, 1, 3'b110, 3, 7'b0110011));
    expect_alu(ALU_OR, A_RS1, 1'b0);
    decode("and x3, x1, x2", r_type(7'h00, 2, 1, 3'b111, 3, 7'b0110011));
    expect_alu(ALU_AND, A_RS1, 1'b0);
    decode("add x0, x0, x2", r_type(7'h00, 2, 0, 3'b000, 0, 7'b0110011));
    expect_class(KIND_ALU, FU_INT, 1'b0, 1'b0);
    expect_registers(0, 0, 2);
    decode("reserved: OP funct7 0x20 funct3 001", r_type(7'h20, 2, 1, 3'b001, 3, 7'b0110011));
    expect_illegal();
    decode("reserved: OP funct7 0x02", r_type(7'h02, 2, 1, 3'b000, 3, 7'b0110011));
    expect_illegal();

    decode("addi x4, x5, -3", i_type(-3, 5, 3'b000, 4, 7'b0010011));
    expect_class(KIND_ALU, FU_INT, 1'b0, 1'b0);
    expect_registers(4, 5, -1);
    expect_alu(ALU_ADD, A_RS1, 1'b1);
    expect_immediate(-32'sd3);
    decode("slti x4, x5, 7", i_type(7, 5, 3'b010, 4, 7'b0010011));
    expect_alu(ALU_SLT, A_RS1, 1'b1);
    decode("sltiu x4, x5, 7", i_type(7, 5, 3'b011, 4, 7'b0010011));
    expect_alu(ALU_SLTU, A_RS1, 1'b1);
    decode("xori x4, x5, -1", i_type(-1, 5, 3'b100, 4, 7'b0010011));
    expect_alu(ALU_XOR, A_RS1, 1'b1);
    decode("ori x4, x5, 0x123", i_type('h123, 5, 3'b110, 4, 7'b0010011));
    expect_alu(ALU_OR, A_RS1, 1'b1);
    expect_immediate(32'h123);
    decode("andi x4, x5, 0x7ff", i_type('h7ff, 5, 3'b111, 4, 7'b0010011));
    expect_alu(ALU_AND, A_RS1, 1'b1);
    decode("slli x4, x5, 31", i_type(31, 5, 3'b001, 4, 7'b0010011));
    expect_alu(ALU_SLL, A_RS1, 1'b1);
    decode("srli x4, x5, 7", i_type(7, 5, 3'b101, 4, 7'b0010011));
    expect_alu(ALU_SRL, A_RS1, 1'b1);
    decode("srai x4, x5, 7", i_type('h407, 5, 3'b101, 4, 7'b0010011));
    expect_alu(ALU_SRA, A_RS1, 1'b1);
    decode("reserved: slli with imm[11:5] 0x20", i_type('h407, 5, 3'b001, 4, 7'b0010011));
    expect_illegal();
    decode("reserved: srli with imm[11:5] 0x10", i_type('h207, 5, 3'b101, 4, 7'b0010011));
    expect_illegal();
    decode("reserved: slli with shamt[5] set", i_type('h020, 5, 3'b001, 4, 7'b0010011));
    expect_illegal();

    decode("lui x6, 0xfffff", {20'hfffff, 5'd6, 7'b0110111});
    expect_class(KIND_ALU, FU_INT, 1'b0, 1'b0);
    expect_registers(6, -1, -1);
    expect_alu(ALU_ADD, A_ZERO, 1'b1);
    expect_immediate(32'hfffff000);
    decode("auipc x6, 0x12345", {20'h12345, 5'd6, 7'b0010111});
    expect_registers(6, -1, -1);
    expect_alu(ALU_ADD, A_PC, 1'b1);
    expect_immediate(32'h12345000);

    for (int index = 0; index < 8; index++) begin
        funct3 = 3'(index);
        decode($sformatf("M funct3 %0d x7, x8, x9", index), r_type(7'h01, 9, 8, funct3, 7, 7'b0110011));
        if (!M_EXTENSION) begin
            expect_illegal();
        end
        else if (funct3[2]) begin
            expect_registers(7, 8, 9);
            expect_class(KIND_DIV, FU_DIV, 1'b0, 1'b0);
            if (uop.div_op !== divop_t'(funct3[1:0])) begin
                fail("div_op differs from funct3[1:0]");
            end
        end
        else begin
            expect_registers(7, 8, 9);
            expect_class(KIND_MUL, FU_MUL, 1'b0, 1'b0);
            if (uop.mul_op !== mulop_t'(funct3[1:0])) begin
                fail("mul_op differs from funct3[1:0]");
            end
        end
    end
endtask
