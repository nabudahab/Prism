// uop_decoder_tb case compressed: every RV32C instruction of the three quadrants.
// Run: make sim source/core_tiles/minor/core.toml BENCH=uop_decoder_tb

task automatic check_compressed();
    decode("c.addi4spn x9, x2, 1020", 16'h1fe4);
    expect_class(KIND_ALU, FU_INT, 1'b0, 1'b0);
    expect_registers(9, 2, -1);
    expect_alu(ALU_ADD, A_RS1, 1'b1);
    expect_immediate(32'd1020);
    decode("c.lw x10, 124(x11)", 16'h5de8);
    expect_class(KIND_LOAD, FU_MEM, 1'b0, 1'b0);
    expect_registers(10, 11, -1);
    expect_immediate(32'd124);
    expect_memory(ACCESS_WORD, 1'b0);
    decode("c.sw x10, 124(x11)", 16'hdde8);
    expect_class(KIND_STORE, FU_MEM, 1'b0, 1'b0);
    expect_registers(0, 11, 10);
    expect_immediate(32'd124);
    decode("c.nop", 16'h0001);
    expect_class(KIND_ALU, FU_INT, 1'b0, 1'b0);
    expect_registers(0, 0, -1);
    decode("c.addi x15, -32", 16'h1781);
    expect_registers(15, 15, -1);
    expect_alu(ALU_ADD, A_RS1, 1'b1);
    expect_immediate(-32'sd32);
    decode("c.jal -2048", 16'h3001);
    expect_class(KIND_JAL, FU_INT, 1'b0, 1'b0);
    expect_registers(1, -1, -1);
    expect_immediate(-32'sd2048);
    expect_link(1'b1, 1'b0);
    decode("c.li x15, 31", 16'h47fd);
    expect_registers(15, 0, -1);
    expect_immediate(32'd31);
    decode("c.addi16sp 496", 16'h617d);
    expect_registers(2, 2, -1);
    expect_immediate(32'd496);
    decode("c.lui x15, 0x1f", 16'h67fd);
    expect_registers(15, -1, -1);
    expect_alu(ALU_ADD, A_ZERO, 1'b1);
    expect_immediate(32'h1f000);
    decode("c.srli x8, 31", 16'h807d);
    expect_registers(8, 8, -1);
    expect_alu(ALU_SRL, A_RS1, 1'b1);
    decode("c.srai x8, 31", 16'h847d);
    expect_alu(ALU_SRA, A_RS1, 1'b1);
    decode("c.andi x8, -1", 16'h987d);
    expect_alu(ALU_AND, A_RS1, 1'b1);
    expect_immediate(32'hffffffff);
    decode("c.sub x8, x9", 16'h8c05);
    expect_registers(8, 8, 9);
    expect_alu(ALU_SUB, A_RS1, 1'b0);
    decode("c.xor x8, x9", 16'h8c25);
    expect_alu(ALU_XOR, A_RS1, 1'b0);
    decode("c.or x8, x9", 16'h8c45);
    expect_alu(ALU_OR, A_RS1, 1'b0);
    decode("c.and x8, x9", 16'h8c65);
    expect_alu(ALU_AND, A_RS1, 1'b0);
    decode("c.j 2046", 16'haffd);
    expect_class(KIND_JAL, FU_INT, 1'b0, 1'b0);
    expect_registers(0, -1, -1);
    expect_immediate(32'd2046);
    expect_link(1'b0, 1'b0);
    decode("c.beqz x8, -256", 16'hd001);
    expect_class(KIND_BRANCH, FU_INT, 1'b0, 1'b0);
    expect_registers(0, 8, 0);
    expect_immediate(-32'sd256);
    if (uop.condition !== CONDITION_EQ) begin
        fail("c.beqz condition");
    end
    decode("c.bnez x15, 254", 16'heffd);
    expect_registers(0, 15, 0);
    expect_immediate(32'd254);
    if (uop.condition !== CONDITION_NE) begin
        fail("c.bnez condition");
    end
    decode("c.slli x31, 31", 16'h0ffe);
    if (E_EXTENSION) begin
        expect_illegal();
        decode("c.slli x15, 31", 16'h07fe);
    end
    expect_registers(REGISTER_COUNT - 1, REGISTER_COUNT - 1, -1);
    expect_alu(ALU_SLL, A_RS1, 1'b1);
    decode("c.lwsp x31, 252(x2)", 16'h5ffe);
    if (E_EXTENSION) begin
        expect_illegal();
        decode("c.lwsp x15, 252(x2)", 16'h57fe);
    end
    expect_class(KIND_LOAD, FU_MEM, 1'b0, 1'b0);
    expect_registers(REGISTER_COUNT - 1, 2, -1);
    expect_immediate(32'd252);
    decode("c.jr x1", 16'h8082);
    expect_class(KIND_JALR, FU_INT, 1'b0, 1'b0);
    expect_registers(0, 1, -1);
    expect_link(1'b0, 1'b1);
    decode("c.jr x5", 16'h8282);
    expect_link(1'b0, 1'b1);
    decode("c.jr x6", 16'h8302);
    expect_link(1'b0, 1'b0);
    decode("c.mv x10, x11", 16'h852e);
    expect_class(KIND_ALU, FU_INT, 1'b0, 1'b0);
    expect_registers(10, 0, 11);
    expect_alu(ALU_ADD, A_RS1, 1'b0);
    decode("c.ebreak", 16'h9002);
    expect_class(KIND_EBREAK, FU_INT, 1'b1, 1'b1);
    expect_registers(0, 0, 0);
    decode("c.jalr x6", 16'h9302);
    expect_class(KIND_JALR, FU_INT, 1'b0, 1'b0);
    expect_registers(1, 6, -1);
    expect_link(1'b1, 1'b0);
    decode("c.jalr x5", 16'h9282);
    expect_link(1'b1, 1'b1);
    decode("c.jalr x1", 16'h9082);
    expect_link(1'b1, 1'b0);
    decode("c.add x10, x11", 16'h952e);
    expect_registers(10, 10, 11);
    expect_alu(ALU_ADD, A_RS1, 1'b0);
    decode("c.swsp x31, 252(x2)", 16'hdffe);
    if (E_EXTENSION) begin
        expect_illegal();
        decode("c.swsp x15, 252(x2)", 16'hdfbe);
    end
    expect_class(KIND_STORE, FU_MEM, 1'b0, 1'b0);
    expect_registers(0, 2, REGISTER_COUNT - 1);
    expect_immediate(32'd252);
endtask
