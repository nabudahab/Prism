`include "riscv_pkg.vh"
`include "core_uarch_pkg.vh"
`include "pipeline_pkg.vh"
`include "icache_if.vh"
`include "dcache_if.vh"
`include "datapath_report_if.vh"
`include "frontend.sv"
`include "execute.sv"
`include "lsq.sv"
`include "system_unit.sv"
`include "retirement_reporter.sv"

// Minor core: gem5 MinorCPU's Fetch1, Fetch2 and Decode in frontend, Execute
// with its functional units in execute, the load/store queue in lsq, CSRs,
// traps, interrupts and fences in system_unit, and the retirement report.
// RESET_PC is the first fetch address (2-byte aligned with C); HART_ID is
// mhartid. clk clocks all state. n_rst, asynchronous and active low, empties
// every queue and pipeline, clears the CSRs and the prediction history and
// makes every integer register read zero. These RAMs have no reset: the
// buffered and in-flight instructions, the functional units' results, the
// predictor's tables and records, and the integer register words of the shared
// register file. Valid bits, pointers and written marks in reset flip-flops
// decide which of their words are used.
// The frontend's line port maps onto one icache_if lookup: line_address is
// the fetch beat's address and read_beat supplies all FETCH1_LINE_BYTES = 8
// bytes with the combinational hit (icache_if.vh). A retained fetch fault
// answers the lookup as a faulted line. A lookup that the cache defers
// completes later on line_complete, while the next one uses the port.
// report carries RETIREMENT_LANES records per cycle, lane 0 oldest; the
// connected datapath_report_if needs at least that many lanes. A build without
// PRISM_RETIREMENT_RECORDS (datapath_report_pkg.vh) ties every lane to zero.
module datapath #(
    parameter logic [31:0] RESET_PC = 32'h0,
    parameter logic [31:0] HART_ID = 32'd0
) (
    input  logic clk,
    input  logic n_rst,
    icache_if.hart icache,
    dcache_if.hart dcache,
    datapath_report_if.producer report,

    // Synchronous, level-sensitive machine interrupt sources.
    input  logic soft_irq,
    input  logic timer_irq,
    input  logic external_irq
);
    import riscv_pkg::*;
    import core_uarch_pkg::*;
    import pipeline_pkg::*;

    if (FETCH1_LINE_BYTES != 8) begin : unsupported_line_bytes
        $error("FETCH1_LINE_BYTES=%0d: the instruction port supplies one 8-byte beat per lookup",
            FETCH1_LINE_BYTES);
    end
    if (C_EXTENSION && RESET_PC[0]) begin : misaligned_reset_pc
        $error("RESET_PC=%0h must be 2-byte aligned with C", RESET_PC);
    end
    if (!C_EXTENSION && RESET_PC[1:0] != 2'b00) begin : unaligned_reset_pc
        $error("RESET_PC=%0h must be 4-byte aligned without C", RESET_PC);
    end

    logic line_request;
    word_t line_address;
    logic [LINE_BITS-1:0] line_data;
    logic hold_fetch;
    logic fetch_idle;

    uop_group_t decoded_group; // decode to execute
    logic execute_can_reserve;
    branch_t execute_branch;
    stream_t execute_stream;

    memory_fire_t memory_request;
    logic memory_request_first;
    logic [$clog2(LSQ_TRANSFERS+1)-1:0] memory_request_drop;
    logic memory_request_ready;
    memory_response_t memory_response;
    memory_response_t memory_immediate; // the access accepted this cycle completes in this cycle
    logic [$clog2(LSQ_TRANSFERS+1)-1:0] memory_squashed; // finished wrong-path accesses at the head of memory
    logic [$clog2(LSQ_TRANSFERS+1)-1:0] memory_drop; // those that leave this cycle
    logic memory_commit;
    logic memory_discard;
    logic memory_response_commit;
    logic memory_response_discard;
    result_t memory_result;
    logic memory_bypass_cache_valid;
    logic memory_bypass_cache_live;
    tag_t memory_bypass_cache_tag;
    word_t memory_bypass_cache_value;
    word_t memory_bypass_owed_value;
    logic memory_bypass_owed_valid;
    tag_t memory_bypass_owed_tag;
    logic head_valid;
    tag_t head_tag;
    logic memory_idle;
    logic memory_drained;
    logic hold_memory;

    system_request_t system_request;
    system_response_t system_response;
    logic [$clog2(COMMIT_LIMIT+1)-1:0] retired_before; // retirements this cycle older than system_request
    trap_request_t trap;
    word_t trap_target;
    logic interrupt_pending;
    logic [7:0] interrupt_cause;
    logic wake_pending;
    logic [$clog2(COMMIT_LIMIT+1)-1:0] retire_count;
    commit_record_t [COMMIT_LIMIT-1:0] commits;

    // Data-cache maintenance, driven by system_unit through lsq, which owns dcache.
    logic dcache_clean;
    logic dcache_clean_done;
    logic dcache_halt;
    logic writeback_failed;
    word_t writeback_failed_line;

    // A lookup completes with hit or with a retained access fault.
    assign icache.read_enable = line_request;
    assign icache.address = line_address;
    assign line_data = icache.read_beat;
    assign icache.defer_ready = 1'b1;

    frontend #(
        .RESET_PC(RESET_PC)
    ) front (
        .clk(clk),
        .n_rst(n_rst),
        .line_request(line_request),
        .line_address(line_address),
        .line_hit(icache.hit || icache.access_fault),
        .line_fault(icache.access_fault),
        .line_data(line_data),
        .line_deferred(icache.deferred),
        .line_complete(icache.completion),
        .line_complete_fault(icache.completion_fault),
        .line_complete_data(icache.completion_beat),
        .execute_branch(execute_branch),
        .execute_can_reserve(execute_can_reserve),
        .group_out(decoded_group),
        .hold_fetch(hold_fetch),
        .fetch_idle(fetch_idle)
    );

    execute #(
        .SPLIT_LOAD_BYPASS(1'b1)
    ) back (
        .clk(clk),
        .n_rst(n_rst),
        .group_in(decoded_group),
        .can_reserve(execute_can_reserve),
        .branch(execute_branch),
        .stream(execute_stream),
        .memory_request(memory_request),
        .memory_request_first(memory_request_first),
        .memory_request_drop(memory_request_drop),
        .memory_request_ready(memory_request_ready),
        .memory_response(memory_response),
        .memory_immediate(memory_immediate),
        .memory_squashed(memory_squashed),
        .memory_drop(memory_drop),
        .memory_commit(memory_commit),
        .memory_discard(memory_discard),
        .memory_response_commit(memory_response_commit),
        .memory_response_discard(memory_response_discard),
        .memory_result(memory_result),
        .memory_bypass_cache_valid(memory_bypass_cache_valid),
        .memory_bypass_cache_live(memory_bypass_cache_live),
        .memory_bypass_cache_tag(memory_bypass_cache_tag),
        .memory_bypass_cache_value(memory_bypass_cache_value),
        .memory_bypass_owed_value(memory_bypass_owed_value),
        .memory_bypass_owed_valid(memory_bypass_owed_valid),
        .memory_bypass_owed_tag(memory_bypass_owed_tag),
        .head_valid(head_valid),
        .head_tag(head_tag),
        .memory_idle(memory_idle),
        .system_request(system_request),
        .retired_before(retired_before),
        .system_response(system_response),
        .trap(trap),
        .trap_target(trap_target),
        .interrupt_pending(interrupt_pending),
        .interrupt_cause(interrupt_cause),
        .wake_pending(wake_pending),
        .retire_count(retire_count),
        .commits(commits)
    );

    lsq #(
        .SPLIT_RESPONSE_COMMIT(1'b1),
        .HAS_OFFSET(1'b0)
    ) memory (
        .clk(clk),
        .n_rst(n_rst),
        .stream(execute_stream),
        .request(memory_request),
        .request_first(memory_request_first),
        .request_drop(memory_request_drop),
        .request_ready(memory_request_ready),
        .response(memory_response),
        .immediate(memory_immediate),
        .squashed(memory_squashed),
        .drop(memory_drop),
        .commit(memory_commit),
        .discard(memory_discard),
        .response_commit(memory_response_commit),
        .response_discard(memory_response_discard),
        .result(memory_result),
        .bypass_cache_valid(memory_bypass_cache_valid),
        .bypass_cache_live(memory_bypass_cache_live),
        .bypass_cache_tag(memory_bypass_cache_tag),
        .bypass_cache_value(memory_bypass_cache_value),
        .bypass_owed_value(memory_bypass_owed_value),
        .bypass_owed_valid(memory_bypass_owed_valid),
        .bypass_owed_tag(memory_bypass_owed_tag),
        .head_valid(head_valid),
        .head_tag(head_tag),
        .idle(memory_idle),
        .drained(memory_drained),
        .hold(hold_memory),
        .clean(dcache_clean),
        .clean_done(dcache_clean_done),
        .halt(dcache_halt),
        .flushed(), // core_tile reads flushed from the data interface
        .writeback_failed(writeback_failed),
        .writeback_failed_line(writeback_failed_line),
        .dcache(dcache)
    );

    system_unit #(
        .HART_ID(HART_ID)
    ) system (
        .clk(clk),
        .n_rst(n_rst),
        .request(system_request),
        .retired_before(retired_before),
        .response(system_response),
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
        .icache_invalidate(icache.invalidate),
        .icache_invalidate_done(icache.invalidate_done),
        .dcache_clean(dcache_clean),
        .dcache_clean_done(dcache_clean_done),
        .dcache_halt(dcache_halt),
        .writeback_failed(writeback_failed),
        .writeback_failed_line(writeback_failed_line)
    );

    retirement_reporter reporter (
        .clk(clk),
        .n_rst(n_rst),
        .commits(commits),
        .report(report)
    );
endmodule
