// uop_decoder_tb case control: jumps and conditional branches of RV32I, with the link-register
// hints that make a call or a return.
// Run: make sim source/core_tiles/minor/core.toml BENCH=uop_decoder_tb

task automatic check_control();
    logic [2:0] conditions [6] = '{3'b000, 3'b001, 3'b100, 3'b101, 3'b110, 3'b111};

    foreach (conditions[index]) begin
        decode($sformatf("branch funct3 %b x14, x15, -16", conditions[index]), b_type(-16, 15, 14, conditions[index]));
        expect_class(KIND_BRANCH, FU_INT, 1'b0, 1'b0);
        expect_registers(0, 14, 15);
        expect_immediate(-32'sd16);
        expect_link(1'b0, 1'b0);
        if (uop.condition !== branch_condition_t'(conditions[index])) begin
            fail("condition differs from funct3");
        end
    end
    decode("beq x14, x15, 4094", b_type(4094, 15, 14, 3'b000));
    expect_immediate(32'd4094);
    decode("reserved: branch funct3 010", b_type(8, 15, 14, 3'b010));
    expect_illegal();
    decode("reserved: branch funct3 011", b_type(8, 15, 14, 3'b011));
    expect_illegal();

    decode("jal x1, -2048", j_type(-2048, 1));
    expect_class(KIND_JAL, FU_INT, 1'b0, 1'b0);
    expect_registers(1, -1, -1);
    expect_immediate(-32'sd2048);
    expect_link(1'b1, 1'b0);
    decode("jal x5, 0x7fffe", j_type('h7fffe, 5));
    expect_immediate(32'h7fffe);
    expect_link(1'b1, 1'b0);
    decode("jal x0, 8", j_type(8, 0));
    expect_registers(0, -1, -1);
    expect_link(1'b0, 1'b0);
    decode("jal x2, 8", j_type(8, 2));
    expect_link(1'b0, 1'b0);

    decode("jalr x0, 0(x1)", i_type(0, 1, 3'b000, 0, 7'b1100111));
    expect_class(KIND_JALR, FU_INT, 1'b0, 1'b0);
    expect_registers(0, 1, -1);
    expect_alu(ALU_ADD, A_RS1, 1'b1);
    expect_link(1'b0, 1'b1);
    decode("jalr x0, 4(x5)", i_type(4, 5, 3'b000, 0, 7'b1100111));
    expect_immediate(32'd4);
    expect_link(1'b0, 1'b1);
    decode("jalr x1, 0(x6)", i_type(0, 6, 3'b000, 1, 7'b1100111));
    expect_registers(1, 6, -1);
    expect_link(1'b1, 1'b0);
    decode("jalr x1, 0(x5)", i_type(0, 5, 3'b000, 1, 7'b1100111));
    expect_link(1'b1, 1'b1);
    decode("jalr x5, 0(x1)", i_type(0, 1, 3'b000, 5, 7'b1100111));
    expect_link(1'b1, 1'b1);
    decode("jalr x1, 0(x1)", i_type(0, 1, 3'b000, 1, 7'b1100111));
    expect_link(1'b1, 1'b0);
    decode("jalr x0, 0(x6)", i_type(0, 6, 3'b000, 0, 7'b1100111));
    expect_link(1'b0, 1'b0);
    decode("reserved: jalr funct3 001", i_type(0, 1, 3'b001, 0, 7'b1100111));
    expect_illegal();
endtask
