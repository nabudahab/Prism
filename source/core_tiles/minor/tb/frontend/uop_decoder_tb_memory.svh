// uop_decoder_tb case memory: loads and stores of RV32I.
// Run: make sim source/core_tiles/minor/core.toml BENCH=uop_decoder_tb

task automatic check_memory();
    decode("lb x10, -4(x11)", i_type(-4, 11, 3'b000, 10, 7'b0000011));
    expect_class(KIND_LOAD, FU_MEM, 1'b0, 1'b0);
    expect_registers(10, 11, -1);
    expect_immediate(-32'sd4);
    expect_memory(ACCESS_BYTE, 1'b0);
    decode("lh x10, 2(x11)", i_type(2, 11, 3'b001, 10, 7'b0000011));
    expect_memory(ACCESS_HALF, 1'b0);
    decode("lw x10, 8(x11)", i_type(8, 11, 3'b010, 10, 7'b0000011));
    expect_memory(ACCESS_WORD, 1'b0);
    decode("lbu x10, 1(x11)", i_type(1, 11, 3'b100, 10, 7'b0000011));
    expect_memory(ACCESS_BYTE, 1'b1);
    decode("lhu x10, 2(x11)", i_type(2, 11, 3'b101, 10, 7'b0000011));
    expect_memory(ACCESS_HALF, 1'b1);
    decode("lw x0, 0(x11)", i_type(0, 11, 3'b010, 0, 7'b0000011));
    expect_class(KIND_LOAD, FU_MEM, 1'b0, 1'b0);
    expect_registers(0, 11, -1);
    decode("reserved: load funct3 011", i_type(0, 11, 3'b011, 10, 7'b0000011));
    expect_illegal();
    decode("reserved: load funct3 110", i_type(0, 11, 3'b110, 10, 7'b0000011));
    expect_illegal();

    decode("sb x12, -1(x13)", s_type(-1, 12, 13, 3'b000));
    expect_class(KIND_STORE, FU_MEM, 1'b0, 1'b0);
    expect_registers(0, 13, 12);
    expect_immediate(-32'sd1);
    expect_memory(ACCESS_BYTE, 1'b0);
    decode("sh x12, 6(x13)", s_type(6, 12, 13, 3'b001));
    expect_memory(ACCESS_HALF, 1'b0);
    decode("sw x12, 2044(x13)", s_type(2044, 12, 13, 3'b010));
    expect_memory(ACCESS_WORD, 1'b0);
    expect_immediate(32'd2044);
    decode("reserved: store funct3 011", s_type(0, 12, 13, 3'b011));
    expect_illegal();
endtask
