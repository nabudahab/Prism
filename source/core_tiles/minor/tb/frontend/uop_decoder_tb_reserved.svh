// uop_decoder_tb case reserved: reserved and unsupported RV32C parcels are illegal instructions; the one gem5
// decodes as a call keeps the call flag, and c.addi4spn with immediate 0 has an ALU operation's timing.
// Run: make sim source/core_tiles/minor/core.toml BENCH=uop_decoder_tb

task automatic check_reserved();
    decode("reserved: all-zero parcel", 16'h0000);
    expect_illegal(.timed(1'b1));
    decode("reserved: c.addi4spn with nzuimm 0", 16'h0004);
    expect_illegal(.timed(1'b1));
    decode("reserved: c.addi16sp with nzimm 0", 16'h6101);
    expect_illegal();
    decode("reserved: c.lui x15 with nzimm 0", 16'h6781);
    expect_illegal();
    decode("reserved: c.srli with shamt[5]", 16'h9001);
    expect_illegal();
    decode("reserved: c.sub with bit 12 (c.subw)", 16'h9c05);
    expect_illegal();
    decode("reserved: c.slli x1 with shamt[5]", 16'h1082);
    expect_illegal();
    decode("reserved: c.lwsp x0", 16'h4002);
    expect_illegal();
    decode("reserved: c.jr x0", 16'h8002);
    expect_illegal();
    decode("reserved: c.fld", 16'h2000);
    expect_illegal();
    decode("reserved: cm.jt 0", 16'ha002);
    expect_illegal();
    decode("reserved: cm.jalt 32", 16'ha082);
    expect_illegal(1'b1);
    decode("reserved: quadrant 0 funct3 100", 16'h8000);
    expect_illegal();
endtask
