`timescale 1ns/1ps
`include "pipeline_pkg.vh"

// csr_file with HART_ID 5, bench-driven read, write, trap, MRET, retirement,
// interrupt-level and write-back error inputs, one 10 ns clock. Checks the
// reset values; every implemented address, including read-only, constant and
// zero ones; the WARL rules of each writable CSR; mcycle counting and
// half-writes; minstret with 0 to COMMIT_LIMIT retirements per edge and as
// read_retired_before, from eight values around the carry into its high half,
// and a write to either half by the youngest instruction of a full cycle, with
// and without a carry between halves; the set and clear operations on every
// writable CSR; trap entry, MRET and nested traps, including same-edge
// software writes; one-edge mip sampling and the interrupt outputs; MWBERR
// recording, overflow, clearing and a record on the clearing edge.
// Run: make sim source/core_tiles/minor/core.toml BENCH=csr_file_tb
module csr_file_tb;
    import riscv_pkg::*;
    import core_uarch_pkg::*;

    localparam logic [31:0] HART = 32'd5;
    localparam int RETIRE_W = $clog2(COMMIT_LIMIT + 1);
    localparam int OLDER = COMMIT_LIMIT - 1; // retirements ahead of the youngest in a full cycle
    localparam word_t MSTATUS_RESET = MSTATUS_MPP_MASK;
    localparam word_t MISA_EXPECTED = {2'b01, 4'b0, ISA_EXTENSIONS};
    localparam word_t PC_MASK = ~word_t'((1 << PC_ZERO_BITS) - 1);
    // Stored CSRs that reset to zero; mcycle has counted by the first check.
    localparam csridx_t RESET_ZERO[11] = '{CSR_MIE, CSR_MTVEC, CSR_MSCRATCH, CSR_MEPC, CSR_MCAUSE,
        CSR_MTVAL, CSR_MIP, CSR_MWBERR, CSR_MINSTRET, CSR_MINSTRETH, CSR_MCYCLEH};
    // mcounteren, menvcfg, menvcfgh, mcountinhibit: writes are ignored.
    localparam csridx_t WRITABLE_ZERO[4] = '{12'h306, 12'h30A, 12'h31A, 12'h320};
    // mvendorid, marchid, mimpid, mconfigptr.
    localparam csridx_t READ_ONLY_ZERO[4] = '{12'hF11, 12'hF12, 12'hF13, 12'hF15};

    logic clk = 1'b0;
    logic n_rst = 1'b0;
    always #5 clk = !clk;

    csridx_t read_address = '0;
    logic [RETIRE_W-1:0] read_retired_before = '0;
    word_t read_value;
    logic write_enable = 1'b0;
    csridx_t write_address = '0;
    csr_op_t write_op = CSR_WRITE;
    word_t write_operand = '0;
    logic trap_enter = 1'b0;
    word_t trap_pc = '0;
    word_t trap_cause = '0;
    word_t trap_value = '0;
    logic mret = 1'b0;
    logic [RETIRE_W-1:0] retire_count = '0;
    logic soft_irq = 1'b0;
    logic timer_irq = 1'b0;
    logic external_irq = 1'b0;
    logic writeback_failed = 1'b0;
    word_t writeback_failed_line = '0;
    word_t mtvec;
    word_t mepc;
    word_t mie;
    logic global_interrupt_enable;
    word_t enabled_pending;

    csr_file #(
        .HART_ID(HART)
    ) dut (
        .clk(clk),
        .n_rst(n_rst),
        .read_address(read_address),
        .read_retired_before(read_retired_before),
        .read_value(read_value),
        .write_enable(write_enable),
        .write_address(write_address),
        .write_op(write_op),
        .write_operand(write_operand),
        .trap_enter(trap_enter),
        .trap_pc(trap_pc),
        .trap_cause(trap_cause),
        .trap_value(trap_value),
        .mret(mret),
        .retire_count(retire_count),
        .soft_irq(soft_irq),
        .timer_irq(timer_irq),
        .external_irq(external_irq),
        .writeback_failed(writeback_failed),
        .writeback_failed_line(writeback_failed_line),
        .mtvec(mtvec),
        .mepc(mepc),
        .mie(mie),
        .global_interrupt_enable(global_interrupt_enable),
        .enabled_pending(enabled_pending),
        .wake_pending_out(),
        .irq_ready_out()
    );

    // Inputs change 1 ns after a rising edge and take effect on the next one.
    task automatic step();
        @(posedge clk);
        #1;
    endtask

    task automatic expect_read(input csridx_t address, input word_t expected, input string what);
        read_address = address;
        #0.01;
        if (read_value !== expected) begin
            $fatal(1, "%s: csr %03h reads %08h, expected %08h", what, address, read_value, expected);
        end
    endtask

    // One edge with a software write, which reads the same CSR, and nothing else.
    task automatic write_csr(input csridx_t address, input word_t value);
        read_address = address;
        write_enable = 1'b1;
        write_address = address;
        write_operand = value;
        step();
        write_enable = 1'b0;
    endtask

    // A write by the youngest of COMMIT_LIMIT instructions retiring together.
    task automatic write_with_older(input csridx_t address, input word_t value);
        read_retired_before = RETIRE_W'(OLDER);
        retire_count = RETIRE_W'(COMMIT_LIMIT);
        write_csr(address, value);
        read_retired_before = '0;
        retire_count = '0;
    endtask

    // CSR_SET, then CSR_CLEAR, on a CSR whose WARL rules let software write the
    // bits of mask and read the bits of fixed high.
    task automatic set_and_clear(input csridx_t address, input word_t mask, input word_t fixed);
        word_t start;
        word_t operand;

        start = 32'h5A5A_5A5A;
        operand = 32'h0FF0_F0C5;
        write_csr(address, start);
        write_op = CSR_SET;
        write_csr(address, operand);
        expect_read(address, ((start | operand) & mask) | fixed, "CSR_SET");
        write_op = CSR_CLEAR;
        write_csr(address, ~operand);
        expect_read(address, (operand & mask) | fixed, "CSR_CLEAR");
        write_op = CSR_WRITE;
    endtask

    task automatic write_and_check(input csridx_t address, input word_t value, input word_t expected);
        write_csr(address, value);
        expect_read(address, expected, "WARL write");
    endtask

    logic [63:0] cycles_before;
    logic [63:0] instret_before;

    initial begin
        step();
        n_rst = 1'b1;

        // Reset values; mcycle has counted edges since reset release.
        expect_read(CSR_MSTATUS, MSTATUS_RESET, "reset mstatus");
        expect_read(CSR_MISA, MISA_EXPECTED, "misa");
        expect_read(CSR_MHARTID, HART, "mhartid");
        expect_read(CSR_MSTATUSH, '0, "mstatush");
        foreach (RESET_ZERO[index]) begin
            expect_read(RESET_ZERO[index], '0, "reset value");
        end
        if (global_interrupt_enable !== 1'b0 || enabled_pending !== '0 || mtvec !== '0 || mepc !== '0) begin
            $fatal(1, "reset interrupt outputs");
        end

        // WARL rules.
        write_and_check(CSR_MSTATUS, 32'hFFFF_FFFF, MSTATUS_MIE_MASK | MSTATUS_MPIE_MASK | MSTATUS_MPP_MASK);
        if (global_interrupt_enable !== 1'b1) begin
            $fatal(1, "global_interrupt_enable follows mstatus.MIE");
        end
        write_and_check(CSR_MSTATUS, 32'h0000_0000, MSTATUS_MPP_MASK);
        write_and_check(CSR_MIE, 32'hFFFF_FFFF, MIE_MACHINE_MASK);
        if (mie !== MIE_MACHINE_MASK) begin
            $fatal(1, "mie output");
        end
        write_and_check(CSR_MIE, 32'h0000_0000, '0);
        write_and_check(CSR_MTVEC, 32'hFFFF_FFFF, 32'hFFFF_FFFC);
        if (mtvec !== 32'hFFFF_FFFC) begin
            $fatal(1, "mtvec output");
        end
        write_and_check(CSR_MTVEC, 32'h8000_0101, 32'h8000_0100);
        write_and_check(CSR_MEPC, 32'hFFFF_FFFF, PC_MASK);
        write_and_check(CSR_MEPC, 32'h1234_5677, 32'h1234_5677 & PC_MASK);
        if (mepc !== (32'h1234_5677 & PC_MASK)) begin
            $fatal(1, "mepc output");
        end
        write_and_check(CSR_MSCRATCH, 32'hDEAD_BEEF, 32'hDEAD_BEEF);
        write_and_check(CSR_MCAUSE, 32'h8000_000B, 32'h8000_000B);
        write_and_check(CSR_MTVAL, 32'hCAFE_F00D, 32'hCAFE_F00D);
        write_and_check(CSR_MIP, 32'hFFFF_FFFF, '0);
        write_and_check(CSR_MISA, 32'h0000_0000, MISA_EXPECTED);
        write_and_check(CSR_MSTATUSH, 32'hFFFF_FFFF, '0);
        write_and_check(CSR_MWBERR, 32'hFFFF_FFFF, '0);
        foreach (WRITABLE_ZERO[index]) begin
            write_and_check(WRITABLE_ZERO[index], 32'hFFFF_FFFF, '0);
        end
        foreach (READ_ONLY_ZERO[index]) begin
            expect_read(READ_ONLY_ZERO[index], '0, "ID register");
        end

        // mcycle counts every edge; a half-write replaces the edge's increment.
        read_address = CSR_MCYCLE;
        #0.01;
        cycles_before = {32'b0, read_value};
        step();
        expect_read(CSR_MCYCLE, cycles_before[31:0] + 32'd1, "mcycle increment");
        expect_read(12'hC00, cycles_before[31:0] + 32'd1, "cycle alias");
        write_and_check(CSR_MCYCLE, 32'hFFFF_FFFF, 32'hFFFF_FFFF);
        expect_read(CSR_MCYCLEH, '0, "mcycleh after low write");
        step();
        expect_read(CSR_MCYCLE, '0, "mcycle carry");
        expect_read(CSR_MCYCLEH, 32'd1, "mcycleh carry");
        expect_read(12'hC80, 32'd1, "cycleh alias");
        write_csr(CSR_MCYCLEH, 32'h0000_0010);
        expect_read(CSR_MCYCLEH, 32'h0000_0010, "mcycleh write");
        expect_read(CSR_MCYCLE, '0, "mcycle low half kept without an increment on the write edge");

        // minstret with 0 to COMMIT_LIMIT retirements per edge.
        expect_read(CSR_MINSTRET, '0, "minstret idle");
        for (int count = 0; count <= COMMIT_LIMIT; count++) begin
            read_address = CSR_MINSTRET;
            #0.01;
            instret_before = {32'b0, read_value};
            retire_count = RETIRE_W'(count);
            step();
            retire_count = '0;
            expect_read(CSR_MINSTRET, instret_before[31:0] + 32'(count), "minstret retire_count");
        end
        expect_read(12'hC02, 32'(COMMIT_LIMIT * (COMMIT_LIMIT + 1) / 2), "instret alias");
        // read_retired_before adds older same-cycle retirements to reads only.
        read_retired_before = RETIRE_W'(COMMIT_LIMIT - 1);
        expect_read(CSR_MINSTRET, 32'(COMMIT_LIMIT * (COMMIT_LIMIT + 1) / 2 + COMMIT_LIMIT - 1),
            "minstret read_retired_before");
        read_retired_before = '0;
        // A writer that retires with OLDER instructions ahead of it on the
        // edge replaces one half and its own increment; theirs still count.
        write_with_older(CSR_MINSTRET, 32'hFFFF_FFFF);
        expect_read(CSR_MINSTRET, 32'hFFFF_FFFF, "minstret write over the writer's increment");
        expect_read(CSR_MINSTRETH, '0, "minstreth after low write");
        retire_count = 1;
        step();
        retire_count = '0;
        expect_read(CSR_MINSTRET, '0, "minstret carry");
        expect_read(CSR_MINSTRETH, 32'd1, "minstreth carry");
        expect_read(12'hC82, 32'd1, "instreth alias");
        read_retired_before = 1;
        expect_read(CSR_MINSTRET, 32'd1, "minstret low with read_retired_before");
        read_retired_before = '0;
        write_with_older(CSR_MINSTRETH, 32'h0000_0007);
        expect_read(CSR_MINSTRETH, 32'h0000_0007, "minstreth write");
        expect_read(CSR_MINSTRET, 32'(OLDER), "minstret low counts older retirements on a minstreth write");
        // Older retirements carry out of the low half past a minstreth write.
        write_csr(CSR_MINSTRET, 32'hFFFF_FFFF);
        write_with_older(CSR_MINSTRETH, 32'h0000_0003);
        expect_read(CSR_MINSTRET, 32'hFFFF_FFFF + 32'(OLDER), "minstret low wraps under a minstreth write");
        expect_read(CSR_MINSTRETH, 32'h0000_0003, "minstreth write discards the carry into it");
        // Their carry into the high half survives a minstret write.
        write_csr(CSR_MINSTRET, 32'hFFFF_FFFF);
        write_with_older(CSR_MINSTRET, 32'h0000_0005);
        expect_read(CSR_MINSTRET, 32'h0000_0005, "minstret write after a carry");
        expect_read(CSR_MINSTRETH, 32'h0000_0003 + 32'(OLDER != 0), "minstreth keeps the older carry");
        // Every count from every value of the low bits, on both sides of the
        // carry between the halves.
        for (int start = -4; start < 4; start++) begin
            for (int count = 0; count <= COMMIT_LIMIT; count++) begin
                logic [63:0] expected;
                expected = 64'h0000_0009_0000_0000 + 64'(start);
                write_csr(CSR_MINSTRETH, expected[63:32]);
                write_csr(CSR_MINSTRET, expected[31:0]);
                expected += 64'(count);
                read_retired_before = RETIRE_W'(count);
                expect_read(CSR_MINSTRET, expected[31:0], "minstret near the carry, read_retired_before");
                expect_read(CSR_MINSTRETH, expected[63:32], "minstreth near the carry, read_retired_before");
                read_retired_before = '0;
                retire_count = RETIRE_W'(count);
                step();
                retire_count = '0;
                expect_read(CSR_MINSTRET, expected[31:0], "minstret near the carry, retire_count");
                expect_read(CSR_MINSTRETH, expected[63:32], "minstreth near the carry, retire_count");
            end
        end
        write_csr(CSR_MINSTRETH, 32'h0000_0007);
        write_csr(CSR_MINSTRET, '0);

        // Trap entry: mstatus MIE moves to MPIE; mepc keeps instruction alignment.
        write_csr(CSR_MSTATUS, MSTATUS_MIE_MASK);
        write_csr(CSR_MTVEC, 32'h0000_0200);
        trap_enter = 1'b1;
        trap_pc = 32'h0000_1003;
        trap_cause = 32'h0000_0002;
        trap_value = 32'h1234_0073;
        step();
        trap_enter = 1'b0;
        expect_read(CSR_MEPC, 32'h0000_1003 & PC_MASK, "trap mepc");
        expect_read(CSR_MCAUSE, 32'h0000_0002, "trap mcause");
        expect_read(CSR_MTVAL, 32'h1234_0073, "trap mtval");
        expect_read(CSR_MSTATUS, MSTATUS_MPIE_MASK | MSTATUS_MPP_MASK, "trap mstatus");
        // Nested trap with MIE clear: MPIE becomes 0.
        trap_enter = 1'b1;
        trap_pc = 32'h0000_0204;
        trap_cause = 32'h8000_0007;
        trap_value = '0;
        step();
        trap_enter = 1'b0;
        expect_read(CSR_MSTATUS, MSTATUS_MPP_MASK, "nested trap mstatus");
        expect_read(CSR_MEPC, 32'h0000_0204, "nested trap mepc");
        expect_read(CSR_MCAUSE, 32'h8000_0007, "nested trap mcause");
        expect_read(CSR_MTVAL, '0, "nested trap mtval");
        // MRET: MIE takes MPIE, MPIE becomes 1.
        mret = 1'b1;
        step();
        mret = 1'b0;
        expect_read(CSR_MSTATUS, MSTATUS_MPIE_MASK | MSTATUS_MPP_MASK, "mret with MPIE clear");
        mret = 1'b1;
        step();
        mret = 1'b0;
        expect_read(CSR_MSTATUS, MSTATUS_MIE_MASK | MSTATUS_MPIE_MASK | MSTATUS_MPP_MASK, "mret with MPIE set");
        // Same-edge software write then trap: the trap owns mepc/mcause/mtval,
        // and MPIE takes the written MIE.
        write_enable = 1'b1;
        write_address = CSR_MSTATUS;
        write_operand = 32'h0000_0000;
        trap_enter = 1'b1;
        trap_pc = 32'h0000_2000;
        trap_cause = 32'h0000_000B;
        step();
        write_address = CSR_MEPC;
        write_operand = 32'h0000_3000;
        trap_pc = 32'h0000_4000;
        step();
        write_enable = 1'b0;
        trap_enter = 1'b0;
        expect_read(CSR_MSTATUS, MSTATUS_MPP_MASK, "software write then trap");
        expect_read(CSR_MEPC, 32'h0000_4000, "trap overrides a same-edge mepc write");
        // Software write then MRET on one edge.
        write_enable = 1'b1;
        write_address = CSR_MSTATUS;
        write_operand = MSTATUS_MPIE_MASK;
        mret = 1'b1;
        step();
        write_enable = 1'b0;
        mret = 1'b0;
        expect_read(CSR_MSTATUS, MSTATUS_MIE_MASK | MSTATUS_MPIE_MASK | MSTATUS_MPP_MASK,
            "software write then mret");

        // mip samples levels on each edge, whatever the enables.
        write_csr(CSR_MIE, '0);
        soft_irq = 1'b1;
        #0.01;
        expect_read(CSR_MIP, '0, "mip before the sampling edge");
        step();
        expect_read(CSR_MIP, MIP_MSIP_MASK, "mip software");
        if (enabled_pending !== '0) begin
            $fatal(1, "enabled_pending ignores a disabled source");
        end
        timer_irq = 1'b1;
        external_irq = 1'b1;
        step();
        expect_read(CSR_MIP, MIP_MSIP_MASK | MIP_MTIP_MASK | MIP_MEIP_MASK, "mip all levels");
        write_csr(CSR_MIE, MIE_MTIE_MASK | MIE_MEIE_MASK);
        if (enabled_pending !== (MIP_MTIP_MASK | MIP_MEIP_MASK)) begin
            $fatal(1, "enabled_pending %08h", enabled_pending);
        end
        soft_irq = 1'b0;
        timer_irq = 1'b0;
        external_irq = 1'b0;
        step();
        expect_read(CSR_MIP, '0, "mip follows deasserted levels");
        if (enabled_pending !== '0) begin
            $fatal(1, "enabled_pending after deassertion");
        end

        // MWBERR: first loss records LINE and VALID; WBEIP is VALID.
        writeback_failed = 1'b1;
        writeback_failed_line = 32'h8000_1040;
        step();
        writeback_failed = 1'b0;
        expect_read(CSR_MWBERR, 32'h8000_1041, "first record");
        expect_read(CSR_MIP, MIP_WBEIP_MASK, "WBEIP");
        write_csr(CSR_MIE, MIE_WBEIE_MASK);
        if (enabled_pending !== MIP_WBEIP_MASK) begin
            $fatal(1, "WBEIP enabled_pending");
        end
        // A second loss sets OVERFLOW and keeps the first line.
        writeback_failed = 1'b1;
        writeback_failed_line = 32'h8000_2080;
        step();
        writeback_failed = 1'b0;
        expect_read(CSR_MWBERR, 32'h8000_1043, "overflow");
        // Writes cannot set bits or change LINE; they clear VALID/OVERFLOW.
        write_and_check(CSR_MWBERR, 32'hFFFF_FFFF, 32'h8000_1043);
        write_and_check(CSR_MWBERR, 32'hFFFF_FFFD, 32'h8000_1041);
        write_and_check(CSR_MWBERR, 32'h0000_0000, 32'h8000_1040);
        expect_read(CSR_MIP, '0, "WBEIP clear");
        // A loss on the clearing edge starts a new record.
        writeback_failed = 1'b1;
        writeback_failed_line = 32'h8000_3000;
        step();
        writeback_failed = 1'b0;
        write_csr(CSR_MWBERR, 32'h0000_0000);
        expect_read(CSR_MWBERR, 32'h8000_3000, "cleared");
        writeback_failed = 1'b1;
        writeback_failed_line = 32'h8000_40C0;
        write_enable = 1'b1;
        write_address = CSR_MWBERR;
        write_operand = 32'h0000_0000;
        step();
        write_enable = 1'b0;
        writeback_failed = 1'b0;
        expect_read(CSR_MWBERR, 32'h8000_40C1, "record on the clearing edge");

        // The set and clear operations, each from the value of its own edge.
        write_op = CSR_SET;
        write_csr(CSR_MWBERR, '0);
        expect_read(CSR_MWBERR, 32'h8000_40C1, "CSR_SET of no bits");
        write_op = CSR_CLEAR;
        write_csr(CSR_MWBERR, 32'h0000_0001);
        expect_read(CSR_MWBERR, 32'h8000_40C0, "CSR_CLEAR of VALID");
        write_op = CSR_WRITE;
        set_and_clear(CSR_MSTATUS, MSTATUS_MIE_MASK | MSTATUS_MPIE_MASK, MSTATUS_MPP_MASK);
        set_and_clear(CSR_MIE, MIE_MACHINE_MASK, '0);
        set_and_clear(CSR_MTVEC, 32'hFFFF_FFFC, '0);
        set_and_clear(CSR_MEPC, PC_MASK, '0);
        set_and_clear(CSR_MSCRATCH, '1, '0);
        set_and_clear(CSR_MCAUSE, '1, '0);
        set_and_clear(CSR_MTVAL, '1, '0);
        set_and_clear(CSR_MCYCLE, '1, '0);
        set_and_clear(CSR_MCYCLEH, '1, '0);
        set_and_clear(CSR_MINSTRET, '1, '0);
        set_and_clear(CSR_MINSTRETH, '1, '0);
        // minstret's operation starts from a value that counts the older
        // retirements of its edge: their carry reaches both halves.
        write_csr(CSR_MINSTRETH, 32'h0000_0010);
        write_csr(CSR_MINSTRET, 32'hFFFF_FFFF);
        write_op = CSR_SET;
        write_with_older(CSR_MINSTRETH, 32'h0000_0100);
        expect_read(CSR_MINSTRETH, 32'h0000_0110 + 32'(OLDER != 0), "minstreth set over older retirements");
        expect_read(CSR_MINSTRET, 32'(OLDER - 1), "minstret low beside a minstreth set");
        write_with_older(CSR_MINSTRET, 32'h0000_4000);
        expect_read(CSR_MINSTRET, 32'h0000_4000 | 32'(2 * OLDER - 1), "minstret set over older retirements");
        write_op = CSR_WRITE;

        // Reset restores every value.
        n_rst = 1'b0;
        #1;
        expect_read(CSR_MSTATUS, MSTATUS_RESET, "mstatus after reset");
        expect_read(CSR_MWBERR, '0, "mwberr after reset");
        expect_read(CSR_MINSTRETH, '0, "minstreth after reset");
        n_rst = 1'b1;

        $display("PASS csr_file_tb");
        $finish;
    end
endmodule
