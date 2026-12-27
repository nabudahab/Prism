// uop_decoder_tb case system: Zicsr, Zifencei, FENCE and the privileged instructions.
// Run: make sim source/core_tiles/minor/core.toml BENCH=uop_decoder_tb

task automatic check_system();
    decode("fence rw, rw", i_type('h033, 0, 3'b000, 0, 7'b0001111));
    expect_class(KIND_FENCE, FU_INT, 1'b1, 1'b0);
    expect_registers(0, 0, 0);
    decode("fence.i", i_type(0, 0, 3'b001, 0, 7'b0001111));
    expect_class(KIND_FENCE_I, FU_INT, 1'b1, 1'b1);
    decode("reserved: MISC-MEM funct3 010", i_type(0, 0, 3'b010, 0, 7'b0001111));
    expect_illegal();

    decode("ecall", 32'h00000073);
    expect_class(KIND_ECALL, FU_INT, 1'b1, 1'b1);
    expect_registers(0, 0, 0);
    expect_link(1'b0, 1'b0);
    decode("ebreak", 32'h00100073);
    expect_class(KIND_EBREAK, FU_INT, 1'b1, 1'b1);
    decode("wfi", 32'h10500073);
    expect_class(KIND_WFI, FU_INT, 1'b1, 1'b1);
    decode("mret", 32'h30200073);
    expect_class(KIND_MRET, FU_INT, 1'b0, 1'b1);
    expect_link(1'b0, 1'b1);
    decode("reserved here: sret", 32'h10200073);
    expect_illegal(1'b0, 1'b1, 1'b1);
    decode("reserved here: mnret", 32'h70200073);
    expect_illegal(1'b0, 1'b1, 1'b1);
    decode("reserved: mret with rd x1", 32'h302000f3);
    expect_illegal(1'b0, 1'b1, 1'b1);
    decode("reserved: ecall with rd x1", 32'h000000f3);
    expect_illegal(1'b0, 1'b0, 1'b1);
    decode("reserved here: sfence.vma", 32'h12000073);
    expect_illegal();
    decode("reserved here: vsetvli x5, x10, e32, m1, ta, ma", 32'h0d0572d7);
    expect_illegal();

    decode("csrrw x14, mscratch, x15", i_type('h340, 15, 3'b001, 14, 7'b1110011));
    expect_class(KIND_CSR, FU_INT, 1'b1, 1'b1);
    expect_registers(14, 15, -1);
    expect_csr(CSR_WRITE, 1'b0, 1'b1, 1'b1, 12'h340);
    decode("csrrw x0, mscratch, x15", i_type('h340, 15, 3'b001, 0, 7'b1110011));
    expect_registers(0, 15, -1);
    expect_csr(CSR_WRITE, 1'b0, 1'b0, 1'b1, 12'h340);
    decode("csrrs x14, mstatus, x0", i_type('h300, 0, 3'b010, 14, 7'b1110011));
    expect_registers(14, 0, -1);
    expect_csr(CSR_SET, 1'b0, 1'b1, 1'b0, 12'h300);
    decode("csrrs x0, mstatus, x15", i_type('h300, 15, 3'b010, 0, 7'b1110011));
    expect_csr(CSR_SET, 1'b0, 1'b1, 1'b1, 12'h300);
    decode("csrrc x14, mie, x15", i_type('h304, 15, 3'b011, 14, 7'b1110011));
    expect_csr(CSR_CLEAR, 1'b0, 1'b1, 1'b1, 12'h304);
    decode("csrrwi x14, mtvec, 21", i_type('h305, 21, 3'b101, 14, 7'b1110011));
    expect_registers(14, -1, -1);
    expect_csr(CSR_WRITE, 1'b1, 1'b1, 1'b1, 12'h305);
    expect_immediate(32'd21);
    decode("csrrsi x14, mip, 0", i_type('h344, 0, 3'b110, 14, 7'b1110011));
    expect_csr(CSR_SET, 1'b1, 1'b1, 1'b0, 12'h344);
    decode("csrrci x0, mie, 8", i_type('h304, 8, 3'b111, 0, 7'b1110011));
    expect_registers(0, -1, -1);
    expect_csr(CSR_CLEAR, 1'b1, 1'b1, 1'b1, 12'h304);
    // CSR address legality belongs to the system unit.
    decode("csrrw x14, 0x7ff, x15", i_type('h7ff, 15, 3'b001, 14, 7'b1110011));
    expect_class(KIND_CSR, FU_INT, 1'b1, 1'b1);

    if (E_EXTENSION) begin
        // Bit 4 selects a reserved register in CSRRW and contributes to
        // the immediate in CSRRWI.
        decode("csrrw x0, mscratch, x21", i_type('h340, 21, 3'b001, 0, 7'b1110011));
        expect_illegal();
        decode("csrrs x16, mstatus, x0", i_type('h300, 0, 3'b010, 16, 7'b1110011));
        expect_illegal();
    end
    else begin
        decode("csrrw x16, mscratch, x17", i_type('h340, 17, 3'b001, 16, 7'b1110011));
        expect_registers(16, 17, -1);
        expect_csr(CSR_WRITE, 1'b0, 1'b1, 1'b1, 12'h340);
    end

    decode("reserved: SYSTEM funct3 100", i_type(0, 1, 3'b100, 14, 7'b1110011));
    expect_illegal();

    decode("reserved: opcode 0x0b (custom-0)", i_type(0, 1, 3'b000, 2, 7'b0001011));
    expect_illegal();
    decode("reserved: AMO under RV32IMC", r_type(7'h00, 2, 1, 3'b010, 3, 7'b0101111));
    expect_illegal();
    decode("all ones", 32'hffffffff);
    expect_illegal();
endtask
