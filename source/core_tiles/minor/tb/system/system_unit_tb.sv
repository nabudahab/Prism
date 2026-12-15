`timescale 1ns/1ps
`include "pipeline_pkg.vh"

// system_unit with HART_ID 3, one 10 ns clock and bench-driven requests,
// traps, retirement counts, interrupt levels and fetch_idle. Bench models
// answer dcache_clean after CLEAN_DELAY cycles and icache_invalidate after
// INVALIDATE_DELAY cycles and hold the answer until the request drops. A
// memory-unit model drives memory_drained from a bench level and from
// accesses the bench starts while hold_memory is low; such an access shows
// in memory_drained only from the second cycle after its start, as a probe
// does before its access is enabled. The terminal-stop section sets dut.finish_on_wfi in
// place of the +FINISH_ON_WFI plusarg.
// Checks: CSR write/set/clear and their immediate operand path through
// request, with the old value returned and the WARL result read back;
// read-only, unimplemented and write-to-read-only accesses (exception, cause,
// mtval, no state change); the answer to a request presented with valid low
// (CSR value, illegal-access exception, FENCE not done) without a CSR write
// or a fence sequence; minstret through retire_count and
// retired_before; ECALL, EBREAK, MRET and trap entry state, nested traps;
// interrupt priority, masking by mstatus.MIE and mie, and wake_pending;
// WFI suspend with and without a pending enabled interrupt; the FENCE order
// (memory_drained, clean, release, done) and the FENCE.I order (quiet,
// clean, invalidate, release, done), each with one maintenance request per
// kind and done exactly once, including in the cycles after done; interrupt
// masking during a sequence and the abandoned-sequence rule for both
// fences; holds that rise only in the cycle after a request, and a clean
// or halt that waits for an access started in the request cycle; the
// terminal WFI's halt, holds and dcache_halt after memory_drained, cleared
// by reset. A monitor checks the maintenance and halt ordering every cycle.
// Run: make sim source/core_tiles/minor/core.toml BENCH=system_unit_tb
module system_unit_tb;
    import riscv_pkg::*;
    import core_uarch_pkg::*;
    import pipeline_pkg::*;

    localparam logic [31:0] HART = 32'd3;
    localparam int RETIRE_W = $clog2(COMMIT_LIMIT + 1);
    localparam int CLEAN_DELAY = 3;
    localparam int INVALIDATE_DELAY = 2;
    localparam word_t MSTATUS_RESET = MSTATUS_MPP_MASK;

    logic clk = 1'b0;
    logic n_rst = 1'b0;
    always #5 clk = !clk;

    system_request_t request = '0;
    logic [RETIRE_W-1:0] retired_before = '0;
    system_response_t response;
    trap_request_t trap = '0;
    word_t trap_target;
    logic interrupt_pending;
    logic [7:0] interrupt_cause;
    logic wake_pending;
    logic [RETIRE_W-1:0] retire_count = '0;
    logic hold_fetch;
    logic fetch_idle = 1'b1;
    logic hold_memory;
    logic memory_drained;
    logic soft_irq = 1'b0;
    logic timer_irq = 1'b0;
    logic external_irq = 1'b0;
    logic icache_invalidate;
    logic icache_invalidate_done = 1'b0;
    logic dcache_clean;
    logic dcache_clean_done = 1'b0;
    logic dcache_halt;
    logic writeback_failed = 1'b0;
    word_t writeback_failed_line = '0;

    system_unit #(
        .HART_ID(HART)
    ) dut (
        .clk(clk),
        .n_rst(n_rst),
        .request(request),
        .retired_before(retired_before),
        .response(response),
        .trap(trap),
        .trap_target(trap_target),
        .interrupt_pending(interrupt_pending),
        .interrupt_cause(interrupt_cause),
        .wake_pending(wake_pending),
        .retire_count(retire_count),
        .hold_fetch(hold_fetch),
        .fetch_idle(fetch_idle),
        .hold_memory(hold_memory),
        .memory_drained(memory_drained),
        .soft_irq(soft_irq),
        .timer_irq(timer_irq),
        .external_irq(external_irq),
        .icache_invalidate(icache_invalidate),
        .icache_invalidate_done(icache_invalidate_done),
        .dcache_clean(dcache_clean),
        .dcache_clean_done(dcache_clean_done),
        .dcache_halt(dcache_halt),
        .writeback_failed(writeback_failed),
        .writeback_failed_line(writeback_failed_line)
    );

    // Cache maintenance models: acknowledge a held request after a delay and
    // drop the acknowledgement when the request drops.
    int clean_wait;
    int invalidate_wait;
    always @(posedge clk) begin
        if (!dcache_clean) begin
            dcache_clean_done <= 1'b0;
            clean_wait <= CLEAN_DELAY;
        end
        else if (clean_wait == 0) begin
            dcache_clean_done <= 1'b1;
        end
        else begin
            clean_wait <= clean_wait - 1;
        end
        if (!icache_invalidate) begin
            icache_invalidate_done <= 1'b0;
            invalidate_wait <= INVALIDATE_DELAY;
        end
        else if (invalidate_wait == 0) begin
            icache_invalidate_done <= 1'b1;
        end
        else begin
            invalidate_wait <= invalidate_wait - 1;
        end
    end

    // Memory unit: an access started in cycle c (hold_memory low) is probed
    // in c+1 and enabled for ACCESS_CYCLES cycles from c+2.
    localparam int ACCESS_CYCLES = 4;
    logic drained_level = 1'b1; // the memory unit's other work is drained
    logic access_start = 1'b0;
    logic access_probed = 1'b0;
    int access_left = 0;
    logic access_pending;
    always @(posedge clk) begin
        access_probed <= access_start && !hold_memory;
        if (access_probed) begin
            access_left <= ACCESS_CYCLES;
        end
        else if (access_left != 0) begin
            access_left <= access_left - 1;
        end
    end
    assign memory_drained = drained_level && access_left == 0;
    assign access_pending = access_probed || access_left != 0;

    // Ordering monitor, sampled mid-cycle on the falling edge.
    int clean_starts = 0;
    int invalidate_starts = 0;
    int fence_done_cycles = 0;
    logic previous_clean = 1'b0;
    logic previous_invalidate = 1'b0;
    logic previous_clean_done = 1'b0;
    logic previous_halt = 1'b0;
    logic previous_drained = 1'b0;
    logic previous_fetch_idle = 1'b0;
    always @(negedge clk) begin
        if (n_rst) begin
            if (dcache_clean && icache_invalidate) begin
                $fatal(1, "clean and invalidate together");
            end
            if ((dcache_clean || icache_invalidate) && !hold_memory) begin
                $fatal(1, "maintenance without memory held");
            end
            if (icache_invalidate && !hold_fetch) begin
                $fatal(1, "invalidate without fetch held");
            end
            // hold_fetch marks a FENCE.I sequence, which also waits for fetch.
            if ((dcache_clean && !previous_clean) || (dcache_halt && !previous_halt)) begin
                if (access_pending) begin
                    $fatal(1, "clean or halt started while an access is in progress");
                end
            end
            if (dcache_clean && !previous_clean) begin
                clean_starts++;
                if (!previous_drained || (hold_fetch && !previous_fetch_idle)) begin
                    $fatal(1, "clean started before memory_drained (and fetch_idle for FENCE.I)");
                end
            end
            if (icache_invalidate && !previous_invalidate) begin
                invalidate_starts++;
                if (!(previous_clean && previous_clean_done)) begin
                    $fatal(1, "invalidate started without a completed clean");
                end
            end
            if (dcache_halt && !previous_halt && !previous_drained) begin
                $fatal(1, "dcache_halt rose before memory_drained");
            end
            if (previous_halt && !dcache_halt) begin
                $fatal(1, "dcache_halt fell before reset");
            end
            if (response.done && request.valid && request.kind inside {KIND_FENCE, KIND_FENCE_I}) begin
                fence_done_cycles++;
                if (dcache_clean || icache_invalidate) begin
                    $fatal(1, "fence done with a maintenance request high");
                end
            end
        end
        previous_clean = dcache_clean;
        previous_invalidate = icache_invalidate;
        previous_fetch_idle = fetch_idle;
        previous_clean_done = dcache_clean_done;
        previous_halt = dcache_halt;
        previous_drained = memory_drained;
    end

    // Bench inputs change 1 ns after a rising edge; outputs are checked
    // 10 ps after an input change.
    task automatic step();
        @(posedge clk);
        #1;
    endtask

    task automatic settle();
        #0.01;
    endtask

    function automatic word_t csr_encoding(input logic [2:0] funct3, input regidx_t rd, input regidx_t rs1,
            input csridx_t address);
        return {address, rs1, funct3, rd, 7'h73};
    endfunction

    // A CSR instruction with rd = x5. funct3 bit 2 selects the immediate form,
    // whose operand is the zero-extended rs1 field. legal is execute's verdict on
    // the address and the write, which the DUT checks in simulation.
    function automatic system_request_t csr_access(input csr_op_t op, input logic immediate,
            input csridx_t address, input word_t operand, input logic write, input logic legal = 1'b1);
        system_request_t access;
        access = '0;
        access.valid = 1'b1;
        access.kind = KIND_CSR;
        access.pc = 32'h0000_0100;
        access.csr_op = op;
        access.csr_read = 1'b1;
        access.csr_write = write;
        access.csr_address = address;
        access.csr_legal = legal;
        access.operand = immediate ? {27'b0, operand[4:0]} : operand;
        access.instruction = csr_encoding({immediate, 2'(op) + 2'd1}, 5'd5,
            immediate ? operand[4:0] : 5'd6, address);
        return access;
    endfunction

    function automatic system_request_t plain(input uop_kind_t kind);
        system_request_t access;
        access = '0;
        access.valid = 1'b1;
        access.kind = kind;
        access.pc = 32'h0000_0200;
        return access;
    endfunction

    // Presents a request until done, returns that cycle's response and
    // removes the request after the done edge.
    task automatic run(input system_request_t access, output system_response_t answer,
            input int max_cycles = 64);
        request = access;
        for (int cycle = 0; ; cycle++) begin
            settle();
            if (response.done) begin
                answer = response;
                break;
            end
            if (cycle == max_cycles) begin
                $fatal(1, "request kind %0d never completed", access.kind);
            end
            step();
        end
        step();
        request = '0;
    endtask

    task automatic expect_csr(input csridx_t address, input word_t expected, input string what);
        system_response_t answer;
        run(csr_access(CSR_SET, 1'b0, address, '0, 1'b0), answer);
        if (answer.exception || answer.value !== expected) begin
            $fatal(1, "%s: csr %03h reads %08h, expected %08h", what, address, answer.value, expected);
        end
    endtask

    task automatic write_csr(input csridx_t address, input word_t value);
        system_response_t answer;
        run(csr_access(CSR_WRITE, 1'b0, address, value, 1'b1), answer);
        if (answer.exception) begin
            $fatal(1, "write to csr %03h trapped", address);
        end
    endtask

    task automatic expect_illegal(input system_request_t access, input string what);
        system_response_t answer;
        run(access, answer);
        if (!answer.exception || answer.cause !== 8'd2 || answer.tval !== access.instruction) begin
            $fatal(1, "%s: exception %b cause %0d tval %08h", what, answer.exception, answer.cause, answer.tval);
        end
    endtask

    task automatic expect_interrupt(input logic pending, input logic [7:0] cause, input logic wake,
            input string what);
        settle();
        if (interrupt_pending !== pending || wake_pending !== wake || (pending && interrupt_cause !== cause)) begin
            $fatal(1, "%s: pending %b cause %0d wake %b", what, interrupt_pending, interrupt_cause, wake_pending);
        end
    endtask

    task automatic enter_trap(input logic interrupt, input logic [7:0] cause, input word_t pc, input word_t tval);
        trap = '{valid: 1'b1, interrupt: interrupt, cause: cause, pc: pc, tval: tval};
        step();
        trap = '0;
    endtask

    system_response_t answer;
    int starts_before;
    int invalidates_before;

    // After a fence's done edge, idles a few cycles, so a maintenance request
    // repeated after done is counted, then checks the counts since the
    // fence's request and that it completed in exactly one cycle.
    task automatic expect_sequences(input int cleans, input int invalidates, input string what);
        repeat (3) begin
            step();
        end
        if (clean_starts != starts_before + cleans || invalidate_starts != invalidates_before + invalidates ||
            fence_done_cycles != 1) begin
            $fatal(1, "%s: %0d cleans, %0d invalidates, done in %0d cycles", what,
                clean_starts - starts_before, invalidate_starts - invalidates_before, fence_done_cycles);
        end
    endtask

    initial begin
        step();
        n_rst = 1'b1;
        settle();
        if (response !== '0 || hold_fetch || hold_memory || dcache_clean || icache_invalidate || dcache_halt) begin
            $fatal(1, "idle outputs after reset");
        end

        // CSR operations: each returns the old value; the write applies on the done edge.
        run(csr_access(CSR_WRITE, 1'b0, CSR_MSCRATCH, 32'hA5A5_0F0F, 1'b1), answer); // csrrw x5, mscratch, x6
        if (!answer.done || answer.exception || answer.value !== '0) begin
            $fatal(1, "csrrw response");
        end
        expect_csr(CSR_MSCRATCH, 32'hA5A5_0F0F, "csrrw");
        run(csr_access(CSR_SET, 1'b0, CSR_MSCRATCH, 32'h0000_F000, 1'b1), answer); // csrrs x5, mscratch, x6
        if (answer.value !== 32'hA5A5_0F0F) begin
            $fatal(1, "csrrs old value");
        end
        expect_csr(CSR_MSCRATCH, 32'hA5A5_FF0F, "csrrs");
        run(csr_access(CSR_CLEAR, 1'b0, CSR_MSCRATCH, 32'hA000_000F, 1'b1), answer); // csrrc x5, mscratch, x6
        expect_csr(CSR_MSCRATCH, 32'h05A5_FF00, "csrrc");
        run(csr_access(CSR_WRITE, 1'b1, CSR_MSCRATCH, 32'h0000_0015, 1'b1), answer); // csrrwi x5, mscratch, 21
        expect_csr(CSR_MSCRATCH, 32'h0000_0015, "csrrwi");
        run(csr_access(CSR_SET, 1'b1, CSR_MSCRATCH, 32'h0000_000A, 1'b1), answer); // csrrsi x5, mscratch, 10
        expect_csr(CSR_MSCRATCH, 32'h0000_001F, "csrrsi");
        run(csr_access(CSR_CLEAR, 1'b1, CSR_MSCRATCH, 32'h0000_0003, 1'b1), answer); // csrrci x5, mscratch, 3
        expect_csr(CSR_MSCRATCH, 32'h0000_001C, "csrrci");
        // A request presented with valid low gets its answer; valid alone
        // commits it.
        request = csr_access(CSR_WRITE, 1'b0, CSR_MSCRATCH, 32'hDEAD_BEEF, 1'b1); // csrrw x5, mscratch, x6
        request.valid = 1'b0;
        settle();
        if (!response.done || response.exception || response.value !== 32'h0000_001C) begin
            $fatal(1, "csrrw answer without valid: done %b exception %b value %08h", response.done,
                response.exception, response.value);
        end
        step();
        request = csr_access(CSR_WRITE, 1'b0, 12'hC00, '0, 1'b1, 1'b0); // csrrw x5, cycle, x6
        request.valid = 1'b0;
        settle();
        if (!response.done || !response.exception || response.tval !== request.instruction) begin
            $fatal(1, "illegal answer without valid");
        end
        step();
        request = plain(KIND_FENCE);
        request.valid = 1'b0;
        settle();
        if (response.done) begin
            $fatal(1, "FENCE without valid answered done");
        end
        step();
        settle();
        if (hold_memory || hold_fetch) begin
            $fatal(1, "FENCE without valid started a sequence");
        end
        request = '0;
        expect_csr(CSR_MSCRATCH, 32'h0000_001C, "csrrw without valid");
        // WARL through the request path.
        write_csr(CSR_MTVEC, 32'h0000_0403);
        expect_csr(CSR_MTVEC, 32'h0000_0400, "mtvec WARL");
        if (trap_target !== 32'h0000_0400) begin
            $fatal(1, "trap_target follows mtvec");
        end
        write_csr(CSR_MSTATUS, 32'hFFFF_FFFF);
        expect_csr(CSR_MSTATUS, MSTATUS_MIE_MASK | MSTATUS_MPIE_MASK | MSTATUS_MPP_MASK, "mstatus WARL");
        write_csr(CSR_MSTATUS, '0);
        // Read-only reads are legal, also with a set/clear that writes nothing.
        expect_csr(CSR_MHARTID, HART, "mhartid");
        expect_csr(CSR_MISA, {2'b01, 4'b0, ISA_EXTENSIONS}, "misa");
        run(csr_access(CSR_CLEAR, 1'b0, 12'hC00, '0, 1'b0), answer); // csrrc x5, cycle, x0
        if (answer.exception) begin
            $fatal(1, "read of cycle trapped");
        end
        // Writes to read-only addresses and accesses to unimplemented ones trap
        // and change nothing.
        expect_illegal(csr_access(CSR_WRITE, 1'b0, 12'hF14, 32'h1, 1'b1, 1'b0), "write mhartid"); // csrrw x5, mhartid, x6
        expect_csr(CSR_MHARTID, HART, "mhartid unchanged");
        expect_csr(CSR_MINSTRET, '0, "minstret before an illegal write");
        expect_illegal(csr_access(CSR_WRITE, 1'b0, 12'hC02, 32'h55, 1'b1, 1'b0), "write instret"); // csrrw x5, instret, x6
        expect_csr(CSR_MINSTRET, '0, "minstret unchanged");
        expect_illegal(csr_access(CSR_SET, 1'b0, 12'h7B0, '0, 1'b0, 1'b0), "read dcsr"); // csrrs x5, dcsr, x0
        expect_illegal(csr_access(CSR_WRITE, 1'b0, 12'h440, 32'h1, 1'b1, 1'b0), "write 0x440"); // csrrw x5, 0x440, x6
        expect_csr(CSR_MSCRATCH, 32'h0000_001C, "mscratch unchanged by illegal accesses");

        // minstret counts retire_count; a read adds retired_before.
        retire_count = RETIRE_W'(COMMIT_LIMIT);
        step();
        retire_count = 1;
        step();
        retire_count = '0;
        expect_csr(CSR_MINSTRET, 32'(COMMIT_LIMIT + 1), "minstret after retirements");
        retired_before = RETIRE_W'(COMMIT_LIMIT - 1);
        expect_csr(12'hC02, 32'(2 * COMMIT_LIMIT), "instret with retired_before");
        retired_before = '0;
        // A minstret write replaces the increment of its own cycle.
        retire_count = RETIRE_W'(COMMIT_LIMIT);
        write_csr(CSR_MINSTRET, 32'h0000_1000);
        retire_count = '0;
        expect_csr(CSR_MINSTRET, 32'h0000_1000, "minstret write");

        // ECALL and EBREAK trap with zero mtval.
        run(plain(KIND_ECALL), answer);
        if (!answer.exception || answer.cause !== 8'd11 || answer.tval !== '0 || answer.redirect) begin
            $fatal(1, "ecall response");
        end
        run(plain(KIND_EBREAK), answer);
        if (!answer.exception || answer.cause !== 8'd3 || answer.tval !== '0) begin
            $fatal(1, "ebreak response");
        end

        // Trap entry, a nested trap and MRET.
        write_csr(CSR_MSTATUS, MSTATUS_MIE_MASK);
        enter_trap(1'b0, 8'd2, 32'h0000_0080, 32'h1234_5678);
        expect_csr(CSR_MEPC, 32'h0000_0080, "trap mepc");
        expect_csr(CSR_MCAUSE, 32'h0000_0002, "trap mcause");
        expect_csr(CSR_MTVAL, 32'h1234_5678, "trap mtval");
        expect_csr(CSR_MSTATUS, MSTATUS_MPIE_MASK | MSTATUS_MPP_MASK, "trap mstatus");
        enter_trap(1'b1, 8'd7, 32'h0000_0402, '0);
        expect_csr(CSR_MCAUSE, 32'h8000_0007, "interrupt mcause");
        expect_csr(CSR_MSTATUS, MSTATUS_MPP_MASK, "nested trap mstatus");
        run(plain(KIND_MRET), answer);
        if (!answer.redirect || answer.target !== 32'h0000_0402 || answer.exception) begin
            $fatal(1, "mret target %08h", answer.target);
        end
        expect_csr(CSR_MSTATUS, MSTATUS_MPIE_MASK | MSTATUS_MPP_MASK, "mret mstatus");
        write_csr(CSR_MEPC, 32'h0000_0080);
        run(plain(KIND_MRET), answer);
        expect_csr(CSR_MSTATUS, MSTATUS_MIE_MASK | MSTATUS_MPIE_MASK | MSTATUS_MPP_MASK, "second mret");

        // Interrupt priority: write-back error > external > software > timer.
        write_csr(CSR_MIE, MIE_MACHINE_MASK);
        expect_interrupt(1'b0, 8'd0, 1'b0, "nothing pending");
        timer_irq = 1'b1;
        settle();
        if (interrupt_pending) begin
            $fatal(1, "level visible before the sampling edge");
        end
        step();
        expect_interrupt(1'b1, 8'd7, 1'b1, "timer");
        soft_irq = 1'b1;
        step();
        expect_interrupt(1'b1, 8'd3, 1'b1, "software over timer");
        external_irq = 1'b1;
        step();
        expect_interrupt(1'b1, 8'd11, 1'b1, "external over software");
        writeback_failed = 1'b1;
        writeback_failed_line = 32'h8000_0040;
        step();
        writeback_failed = 1'b0;
        expect_interrupt(1'b1, 8'd16, 1'b1, "write-back error over external");
        expect_csr(CSR_MWBERR, 32'h8000_0041, "mwberr record");
        write_csr(CSR_MWBERR, '0);
        expect_interrupt(1'b1, 8'd11, 1'b1, "mwberr cleared");
        // mie masks a source; mstatus.MIE masks entry but not wake.
        write_csr(CSR_MIE, MIE_MTIE_MASK);
        expect_interrupt(1'b1, 8'd7, 1'b1, "only timer enabled");
        write_csr(CSR_MSTATUS, '0);
        expect_interrupt(1'b0, 8'd0, 1'b1, "MIE clear: wake only");
        write_csr(CSR_MIE, '0);
        expect_interrupt(1'b0, 8'd0, 1'b0, "all sources disabled");
        // Trap entry clears MIE, so the pending interrupt stops asking.
        write_csr(CSR_MIE, MIE_MEIE_MASK);
        write_csr(CSR_MSTATUS, MSTATUS_MIE_MASK);
        expect_interrupt(1'b1, 8'd11, 1'b1, "external enabled");
        enter_trap(1'b1, 8'd11, 32'h0000_0300, '0);
        expect_interrupt(1'b0, 8'd0, 1'b1, "MIE cleared by entry");

        // WFI: suspend unless an enabled interrupt is pending.
        run(plain(KIND_WFI), answer);
        if (answer.suspend || answer.halt || answer.exception) begin
            $fatal(1, "WFI with a pending enabled interrupt sleeps");
        end
        write_csr(CSR_MIE, '0);
        run(plain(KIND_WFI), answer);
        if (!answer.suspend || answer.halt) begin
            $fatal(1, "WFI without a pending interrupt does not suspend");
        end
        soft_irq = 1'b0;
        timer_irq = 1'b0;
        external_irq = 1'b0;
        step();
        write_csr(CSR_MIE, MIE_MSIE_MASK);
        expect_interrupt(1'b0, 8'd0, 1'b0, "quiet before wake");
        soft_irq = 1'b1;
        step();
        expect_interrupt(1'b0, 8'd0, 1'b1, "wake from software with MIE clear");
        soft_irq = 1'b0;
        write_csr(CSR_MSTATUS, '0);
        step();

        // FENCE holds memory only, from the cycle after the request, cleans
        // the D-cache once after the memory unit drains, releases and
        // completes once.
        drained_level = 1'b0;
        fence_done_cycles = 0;
        starts_before = clean_starts;
        invalidates_before = invalidate_starts;
        request = plain(KIND_FENCE);
        settle();
        if (hold_memory || hold_fetch || response.done) begin
            $fatal(1, "FENCE request cycle: holds come from registers");
        end
        step();
        repeat (3) begin
            settle();
            if (response.done || !hold_memory || hold_fetch || dcache_clean) begin
                $fatal(1, "FENCE before drain: done %b hold_memory %b hold_fetch %b clean %b",
                    response.done, hold_memory, hold_fetch, dcache_clean);
            end
            step();
        end
        drained_level = 1'b1;
        run(plain(KIND_FENCE), answer);
        settle();
        if (hold_memory || hold_fetch) begin
            $fatal(1, "FENCE holds after done");
        end
        expect_sequences(1, 0, "FENCE");

        // An access the memory unit starts in the FENCE's request cycle, before
        // the hold rises, finishes before the clean starts (monitor).
        fence_done_cycles = 0;
        starts_before = clean_starts;
        invalidates_before = invalidate_starts;
        request = plain(KIND_FENCE);
        access_start = 1'b1;
        step();
        access_start = 1'b0;
        run(plain(KIND_FENCE), answer);
        expect_sequences(1, 0, "FENCE after an access in its request cycle");

        // A FENCE that leaves in its request cycle (an interrupt taken ahead
        // of it) starts no clean.
        fence_done_cycles = 0;
        starts_before = clean_starts;
        request = plain(KIND_FENCE);
        step();
        request = '0;
        repeat (4) begin
            step();
        end
        if (clean_starts != starts_before || hold_memory) begin
            $fatal(1, "a FENCE gone in its request cycle cleaned or held memory");
        end

        // A FENCE that stops being the request during its clean: the clean
        // finishes without completing a later FENCE, which runs its own.
        fence_done_cycles = 0;
        starts_before = clean_starts;
        invalidates_before = invalidate_starts;
        request = plain(KIND_FENCE);
        while (!dcache_clean) begin
            step();
        end
        request = '0;
        while (dcache_clean) begin
            step();
        end
        request = plain(KIND_FENCE);
        settle();
        if (response.done) begin
            $fatal(1, "abandoned clean completed a later FENCE");
        end
        run(plain(KIND_FENCE), answer);
        expect_sequences(2, 0, "abandoned FENCE");

        // FENCE.I: holds from the cycle after the request, waits for quiet,
        // cleans, invalidates, releases and completes once. An enabled interrupt
        // waits for the sequence.
        write_csr(CSR_MIE, MIE_MEIE_MASK);
        write_csr(CSR_MSTATUS, MSTATUS_MIE_MASK);
        external_irq = 1'b1;
        step();
        expect_interrupt(1'b1, 8'd11, 1'b1, "interrupt before FENCE.I");
        fetch_idle = 1'b0;
        drained_level = 1'b0;
        fence_done_cycles = 0;
        starts_before = clean_starts;
        invalidates_before = invalidate_starts;
        request = plain(KIND_FENCE_I);
        settle();
        if (hold_fetch || hold_memory || response.done) begin
            $fatal(1, "FENCE.I request cycle: holds come from registers");
        end
        step();
        settle();
        if (!hold_fetch || !hold_memory) begin
            $fatal(1, "FENCE.I holds in the cycle after the request");
        end
        repeat (4) begin
            step();
            settle();
            if (dcache_clean || icache_invalidate || response.done) begin
                $fatal(1, "FENCE.I maintenance before quiet");
            end
            if (interrupt_pending) begin
                $fatal(1, "interrupt offered during FENCE.I");
            end
        end
        fetch_idle = 1'b1;
        step();
        drained_level = 1'b1;
        run(plain(KIND_FENCE_I), answer);
        settle();
        if (hold_fetch || hold_memory) begin
            $fatal(1, "FENCE.I holds after done");
        end
        expect_sequences(1, 1, "FENCE.I");
        expect_interrupt(1'b1, 8'd11, 1'b1, "interrupt after FENCE.I");
        external_irq = 1'b0;
        write_csr(CSR_MSTATUS, '0);

        // FENCE.I when already quiet: holds in the next cycle, trusts the
        // idle signals in the one after, cleans from the third.
        fence_done_cycles = 0;
        starts_before = clean_starts;
        invalidates_before = invalidate_starts;
        request = plain(KIND_FENCE_I);
        repeat (2) begin
            step();
            settle();
            if (dcache_clean) begin
                $fatal(1, "quiet FENCE.I cleaned before its holds were trusted");
            end
        end
        step();
        settle();
        if (!dcache_clean) begin
            $fatal(1, "quiet FENCE.I did not clean on the third edge");
        end
        run(plain(KIND_FENCE_I), answer);
        expect_sequences(1, 1, "quiet FENCE.I");

        // A FENCE.I that stops being the request during its clean: the
        // started maintenance finishes without completing a later FENCE.I,
        // which then runs its own sequence.
        fence_done_cycles = 0;
        starts_before = clean_starts;
        invalidates_before = invalidate_starts;
        request = plain(KIND_FENCE_I);
        while (!dcache_clean) begin
            step();
        end
        request = '0;
        while (!icache_invalidate) begin
            step();
        end
        request = plain(KIND_FENCE_I);
        while (icache_invalidate) begin
            step();
        end
        settle();
        if (response.done) begin
            $fatal(1, "abandoned sequence completed a later FENCE.I");
        end
        run(plain(KIND_FENCE_I), answer);
        expect_sequences(2, 2, "abandoned FENCE.I");

        // Without the plusarg a WFI at mie == 0 sleeps.
        write_csr(CSR_MIE, '0);
        run(plain(KIND_WFI), answer);
        if (answer.halt || !answer.suspend) begin
            $fatal(1, "WFI without +FINISH_ON_WFI halted");
        end
        // With it, a WFI at mie != 0 still sleeps.
        dut.finish_on_wfi = 1'b1;
        write_csr(CSR_MIE, MIE_MTIE_MASK);
        run(plain(KIND_WFI), answer);
        if (answer.halt || !answer.suspend || hold_fetch) begin
            $fatal(1, "WFI at mie != 0 halted");
        end
        // The terminal WFI: halt, holds from the next cycle, then dcache_halt
        // once memory drains.
        write_csr(CSR_MIE, '0);
        drained_level = 1'b0;
        timer_irq = 1'b1;
        run(plain(KIND_WFI), answer);
        if (!answer.halt || answer.suspend || answer.exception) begin
            $fatal(1, "terminal WFI response");
        end
        repeat (3) begin
            settle();
            if (!hold_fetch || !hold_memory || dcache_halt || interrupt_pending) begin
                $fatal(1, "terminal stop before drain");
            end
            step();
        end
        drained_level = 1'b1;
        step();
        settle();
        if (!dcache_halt) begin
            $fatal(1, "dcache_halt after drain");
        end
        repeat (3) begin
            step();
        end
        n_rst = 1'b0;
        settle();
        if (dcache_halt || hold_fetch || hold_memory) begin
            $fatal(1, "reset clears the terminal stop");
        end
        step();
        n_rst = 1'b1;
        expect_csr(CSR_MSTATUS, MSTATUS_RESET, "mstatus after reset");

        // After reset (mie == 0): a terminal WFI whose request cycle starts a
        // memory access raises dcache_halt only after that access (monitor).
        access_start = 1'b1;
        run(plain(KIND_WFI), answer);
        access_start = 1'b0;
        if (!answer.halt) begin
            $fatal(1, "terminal WFI after reset");
        end
        for (int cycle = 0; !dcache_halt; cycle++) begin
            if (cycle == 16) begin
                $fatal(1, "dcache_halt never rose after the access");
            end
            step();
        end
        if (access_pending) begin
            $fatal(1, "dcache_halt rose while the access was in progress");
        end

        $display("PASS system_unit_tb");
        $finish;
    end
endmodule
