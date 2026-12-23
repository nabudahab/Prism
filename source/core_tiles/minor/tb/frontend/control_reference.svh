// Encodings that gem5 Fetch2 passes to the branch predictor, and their flags,
// as mask and match pairs over the instruction formats. The pairs are derived
// from gem5's decoder (src/arch/riscv/isa/decoder.isa) for an RV32IMAC hart,
// independently of frontend_pkg, so the benches can check the classification.
// Include it inside a bench scope that imports riscv_pkg and frontend_pkg.
// Run: make sim source/core_tiles/minor/core.toml BENCH=fetch2_tb; frontend_tb
// includes it too.

    // encoding is a 32-bit word, or a parcel with the upper half zero.
    function automatic logic has_form(input word_t encoding, input word_t mask, input word_t match);
        return (encoding & mask) == match;
    endfunction

    function automatic control_flags_t reference_control(input word_t encoding);
        control_flags_t flags;
        logic conditional;
        logic jump; // direct or indirect
        logic jump_register;
        logic exception_return;
        logic other; // predicted without being a branch or jump of RV32IC
        logic parcel_jump;
        logic parcel_jump_register; // c.jr and c.jalr
        logic table_jump; // cm.jt and cm.jalt
        logic [4:0] rd;
        logic [4:0] rs1;

        rd = encoding[11:7];
        rs1 = encoding[19:15];
        conditional = has_form(encoding, 32'h0000707f, 32'h00000063) || // beq
            has_form(encoding, 32'h0000707f, 32'h00001063) || // bne
            has_form(encoding, 32'h0000707f, 32'h00004063) || // blt
            has_form(encoding, 32'h0000707f, 32'h00005063) || // bge
            has_form(encoding, 32'h0000707f, 32'h00006063) || // bltu
            has_form(encoding, 32'h0000707f, 32'h00007063) || // bgeu
            has_form(encoding, 32'h0000e003, 32'h0000c001) || // c.beqz
            has_form(encoding, 32'h0000e003, 32'h0000e001); // c.bnez
        jump_register = has_form(encoding, 32'h0000707f, 32'h00000067); // jalr
        jump = jump_register || has_form(encoding, 32'h0000007f, 32'h0000006f); // jal
        exception_return = has_form(encoding, 32'hfff0707f, 32'h10200073) || // sret
            has_form(encoding, 32'hfe00707f, 32'h30000073) || // mret
            has_form(encoding, 32'hfe00707f, 32'h70000073); // mnret
        other = has_form(encoding, 32'hfff0707f, 32'h00000073) || // ecall
            has_form(encoding, 32'h0000707f, 32'h00007057); // vsetvli, vsetivli, vsetvl
        parcel_jump = has_form(encoding, 32'h0000e003, 32'h0000a001) || // c.j
            has_form(encoding, 32'h0000e003, 32'h00002001); // c.jal
        parcel_jump_register = has_form(encoding, 32'h0000e07f, 32'h00008002) &&
            !has_form(encoding, 32'h0000ffff, 32'h00009002); // c.ebreak
        table_jump = has_form(encoding, 32'h0000fc03, 32'h0000a002);

        flags.predicted = conditional || jump || exception_return || other || parcel_jump || parcel_jump_register ||
            table_jump;
        flags.conditional = conditional;
        flags.is_call = (jump && rd inside {5'd1, 5'd5}) || has_form(encoding, 32'h0000e003, 32'h00002001) ||
            (parcel_jump_register && encoding[12]) || (table_jump && encoding[9:2] >= 8'd32);
        // Through a link register, except jalr with rd = rs1 and c.jalr x1,
        // which only push.
        flags.is_return = exception_return || (jump_register && rs1 inside {5'd1, 5'd5} && rd != rs1) ||
            (parcel_jump_register && (rd == 5'd5 || (rd == 5'd1 && !encoding[12])));
        return flags;
    endfunction
