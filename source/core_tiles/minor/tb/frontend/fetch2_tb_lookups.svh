// Case lookups of fetch2_tb: fetch2 asks the predictor about every encoding
// that gem5's decoder marks as a control transfer or a system call (gem5
// Fetch2::predictBranch, fetch2.cc:191-200) and about no other. The first list
// holds the jumps, branches, ECALL and MRET, and the encodings that trap when
// they execute and are looked up all the same; the second one their nearest
// neighbours. Each encoding is at the start of a 16-byte block, with c.nops
// behind it, and a stream change starts fetch there.
// The case also compares frontend_pkg's control_flags, which fetch2 and
// uop_decoder share, with control_reference.svh on all four flags: every
// compressed parcel, and every opcode, funct3 and upper 12 bits with rd and
// rs1 each x0, x1, x5 or x6, the register numbers the call and return rules
// tell apart.
// Run: make sim source/core_tiles/minor/core.toml BENCH=fetch2_tb
localparam int LOOKED_UP = 36;
localparam word_t LOOKED_UP_ENCODINGS [LOOKED_UP] = '{
    32'h00208463, // beq x1, x2, .+8
    32'h00209463, // bne x1, x2, .+8
    32'h0020c463, // blt x1, x2, .+8
    32'h0020d463, // bge x1, x2, .+8
    32'h0020e463, // bltu x1, x2, .+8
    32'h0020f463, // bgeu x1, x2, .+8
    32'h0080006f, // jal x0, .+8
    32'h008000ef, // jal x1, .+8
    32'h00030067, // jalr x0, 0(x6)
    32'h000300e7, // jalr x1, 0(x6)
    32'h00000073, // ecall
    32'h30200073, // mret
    32'h0000a021, // c.j .+8
    32'h00002021, // c.jal .+8
    32'h0000c401, // c.beqz x8, .+8
    32'h0000e401, // c.bnez x8, .+8
    32'h00008302, // c.jr x6
    32'h00009302, // c.jalr x6
    // These trap as illegal instructions.
    32'h00008002, // c.jr with rs1 = x0
    32'h0000a002, // cm.jt 0
    32'h0000a07e, // cm.jt 31
    32'h0000a082, // cm.jalt 32
    32'h0000a3fe, // cm.jalt 255
    32'h000000f3, // ecall with rd = x1
    32'h000f8073, // ecall with rs1 = x31
    32'h10200073, // sret
    32'h102f8ff3, // sret with rs1 = rd = x31
    32'h30000073, // mret with rs2 = x0
    32'h31f00073, // mret with rs2 = x31
    32'h302080f3, // mret with rs1 = rd = x1
    32'h70200073, // mnret
    32'h70000073, // mnret with rs2 = x0
    32'h0d0572d7, // vsetvli x5, x10, e32, m1, ta, ma
    32'hcd02f2d7, // vsetivli x5, 5, e32, m1, ta, ma
    32'h80b572d7, // vsetvl x5, x10, x11
    32'hfffff057 // vsetivli with every other bit set
};
localparam int PASSED = 24;
localparam word_t PASSED_ENCODINGS [PASSED] = '{
    32'h0020a463, // branch funct3 010
    32'h0020b463, // branch funct3 011
    32'h00031067, // jalr funct3 001
    32'h00037067, // jalr funct3 111
    32'h00100073, // ebreak
    32'h00200073, // SYSTEM funct7 0000000 with rs2 = x2
    32'h10500073, // wfi
    32'h10000073, // SYSTEM funct7 0001000 with rs2 = x0
    32'h12000073, // sfence.vma
    32'h32200073, // SYSTEM funct7 0011001
    32'h7a200073, // SYSTEM funct7 0111101
    32'h30201073, // csrrw x0, 0x302, x0
    32'h00004073, // SYSTEM funct3 100
    32'h0000100f, // fence.i
    32'h00c58557, // vadd.vv (OP-V funct3 000)
    32'h00c5e557, // vadd.vx-form funct3 110
    32'h00009002, // c.ebreak
    32'h00008306, // c.mv x6, x1
    32'h00009306, // c.add x6, x1
    32'h0000a402, // quadrant 2 funct3 101 with bits 12:10 = 001
    32'h0000b002, // quadrant 2 funct3 101 with bits 12:10 = 100
    32'h0000a000, // quadrant 0 funct3 101
    32'h00000000, // the all-zero parcel
    32'hffffffff // all ones
};

function automatic word_t lookup_pc(input int position);
    return 32'h100 + 32'(position) * 32'd16;
endfunction

task automatic put_encoding(input int position, input word_t encoding);
    org(lookup_pc(position));
    if (parcel_compressed(encoding[15:0])) begin
        put16(encoding[15:0]);
    end
    else begin
        put32(encoding);
    end
endtask

task automatic check_lookup(input int position, input word_t encoding, input logic looked_up);
    word_t pc;
    int mark;
    int index;

    pc = lookup_pc(position);
    mark = cycle;
    redirect(BRANCH_INTERRUPT, pc);
    idle(12);
    expect_out(pc, mark, index);
    if (out_log[index].lane.instruction !== encoding || out_log[index].lane.tried_predict !== looked_up) begin
        fail($sformatf("%h left fetch2 as %h with tried_predict %b, expected %b", encoding,
            out_log[index].lane.instruction, out_log[index].lane.tried_predict, looked_up));
    end
endtask

task automatic check_flags(input word_t encoding);
    control_flags_t flags;
    control_flags_t expected;

    flags = control_flags(encoding);
    expected = reference_control(encoding);
    if (flags !== expected) begin
        fail($sformatf("control_flags of %h: predicted %b conditional %b call %b return %b, expected %b %b %b %b",
            encoding, flags.predicted, flags.conditional, flags.is_call, flags.is_return, expected.predicted,
            expected.conditional, expected.is_call, expected.is_return));
    end
endtask

task automatic check_every_form();
    logic [4:0] registers_told_apart [4] = '{5'd0, 5'd1, 5'd5, 5'd6};

    for (int parcel = 0; parcel < 1 << 16; parcel++) begin
        if (parcel[1:0] != 2'b11) begin
            check_flags({16'b0, parcel[15:0]});
        end
    end
    // form is {funct3, upper 12 bits, opcode above its two low bits}.
    for (int form = 0; form < 1 << 20; form++) begin
        for (int pair = 0; pair < 16; pair++) begin
            check_flags({form[16:5], registers_told_apart[pair[1:0]], form[19:17], registers_told_apart[pair[3:2]],
                form[4:0], 2'b11});
        end
    end
endtask

task automatic case_lookups();
    reset_case("lookups");
    check_every_form();
    for (int position = 0; position < LOOKED_UP; position++) begin
        put_encoding(position, LOOKED_UP_ENCODINGS[position]);
    end
    for (int position = 0; position < PASSED; position++) begin
        put_encoding(LOOKED_UP + position, PASSED_ENCODINGS[position]);
    end
    start_source(32'h0);
    for (int position = 0; position < LOOKED_UP; position++) begin
        check_lookup(position, LOOKED_UP_ENCODINGS[position], 1'b1);
    end
    for (int position = 0; position < PASSED; position++) begin
        check_lookup(LOOKED_UP + position, PASSED_ENCODINGS[position], 1'b0);
    end
endtask
