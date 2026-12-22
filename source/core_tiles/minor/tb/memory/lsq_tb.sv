`timescale 1ns/1ps
`include "pipeline_pkg.vh"
`include "dcache_if.vh"
`include "memory_map_pkg.vh"
`include "trap_causes_pkg.vh"

// lsq in eight trials of queue sizes, forwarding latency and the execute
// model's commits per cycle (the arrays below), each running every case. A
// case runs in its own lsq_tb_fixture instance, with its own DUT, models,
// memories and reset:
//   timing (lsq_tb_timing.svh): gem5 timelines with N=2 and all hits
//   drain (lsq_tb_drain.svh): drained under hold with loads queued
//   defer (lsq_tb_defer.svh): accesses beside deferred misses
//   loss (lsq_tb_loss.svh): committed stores the cache faults, loss reports
//   device (lsq_tb_device.svh): device accesses and wrong-path micro-ops
//   squash (lsq_tb_squash.svh): wrong-stream loads on their way to the cache
//     and waiting for execute
//   pair (lsq_tb_pair.svh): two buffered stores sent in one cycle; only the
//     trials with PAIR_SLOTS buffer slots or more
//   reset (lsq_tb_reset.svh): reset with every queue occupied, then a program
//   random (lsq_tb_random.svh): random micro-op mixes with misses and faults,
//     with a cache that holds each miss on the port and with one that defers
// The fixture has an execute model that issues one micro-op per cycle,
// pushes memory micro-ops from a one-slot memory unit and commits or
// discards in gem5's commit-loop order (commit gate, response before early
// issue, stream change at a mispredicted branch or a trap), popping at most
// one answer per cycle beside the squashed accesses it drops; a behavioural
// D-cache that follows dcache_if.vh (probe one edge before each access, hits,
// misses with random waits, access faults, device latency and, with DEFERS,
// deferred misses that complete in any order across lines and pairs answered
// through next_*); a reference memory written at commit; and a device register
// file.
// Checks: every committed load's value, fault, masks and raw bytes against the
// reference; the cache completes exactly the committed RAM stores, in commit
// order (with DEFERS, in commit order per word), each within STORE_AGE_LIMIT
// cycles, with none left when a device
// access starts or drained is high; each device access, with its write data,
// is performed once, at the in-flight head, before its commit;
// probes precede accesses and accesses hold their fields; no probe during
// maintenance, and only the one load that can wait behind the port when hold
// rises starts under it;
// result at most once per load, equal to the committed value, and present by
// the pop of every load with FORWARD_LAT 1 and of every load popped through
// response; the value
// bypass_owed_* offers for a load equal to the committed value; immediate
// equal before and after request.valid rises, the model presenting the
// waiting access from the start of each cycle; drained
// means the cache holds every committed store; lost stores are reported once
// with their line, after the cache's own reports pass through; idle is low
// from the cycle a device access starts until execute pops it.
// request_first and request_drop follow the model's commit-loop order: a
// wrong-path ALU micro-op or branch between squashed accesses lets the push in
// ahead of the ones behind it.
// A watchdog fails a case that exceeds its cycle budget or makes no progress
// for PROGRESS_LIMIT cycles, and prints the queue state. Timing checks read
// the LSQ's queue counts. A trial whose parameters rule out a directed program
// prints SKIP with the parameter it needs.
// Run: make sim source/core_tiles/minor/core.toml BENCH=lsq_tb
module lsq_tb;
    import core_uarch_pkg::*;

    localparam int TRIALS = 8;
    // Trials 0 and 1 have the package's queue sizes. The LSQ numbers the
    // accesses in the memory system across the transfers entries and then the
    // buffer slots: trial 5 crosses number 32 inside a short store buffer, with
    // the most transfers entries the timing case can fill at 32 tags, and trial
    // 6 has every queue at its largest size. Trial 7 commits one micro-op per
    // cycle. With the other values of core.toml as supplied, LSQ_TRANSFERS = 8
    // gives 64 tags, enough for the timing case to fill trial 6's 32 entries.
    localparam int REQUESTS[TRIALS] = '{LSQ_REQUESTS, LSQ_REQUESTS, 1, 2, 3, 2, COUNT_MOST, LSQ_REQUESTS};
    localparam int TRANSFERS[TRIALS] = '{LSQ_TRANSFERS, LSQ_TRANSFERS, 1, 2, 1, 29, COUNT_MOST, LSQ_TRANSFERS};
    localparam int BUFFER_SLOTS[TRIALS] = '{STORE_BUFFER, STORE_BUFFER, 2, 1, 3, 5, COUNT_MOST, STORE_BUFFER};
    localparam int FORWARD_LAT[TRIALS] = '{0, 1, 0, 0, 1, 0, 1, 0};
    localparam int COMMITS[TRIALS] = '{COMMIT_LIMIT, COMMIT_LIMIT, 2, 2, 2, 2, 2, 1};
    localparam int PAIR_SLOTS = 4; // stores the pair case holds in the buffer at once

    logic [TRIALS-1:0] done;

    for (genvar trial = 0; trial < TRIALS; trial++) begin : trials
        lsq_tb_fixture #(.CASE("timing"), .TRIAL(trial), .REQUESTS(REQUESTS[trial]), .TRANSFERS(TRANSFERS[trial]),
            .BUFFER_SLOTS(BUFFER_SLOTS[trial]), .FORWARD_LAT(FORWARD_LAT[trial]), .COMMITS(COMMITS[trial])) timing ();
        lsq_tb_fixture #(.CASE("drain"), .TRIAL(trial), .REQUESTS(REQUESTS[trial]), .TRANSFERS(TRANSFERS[trial]),
            .BUFFER_SLOTS(BUFFER_SLOTS[trial]), .FORWARD_LAT(FORWARD_LAT[trial]), .COMMITS(COMMITS[trial])) drain ();
        lsq_tb_fixture #(.CASE("loss"), .TRIAL(trial), .REQUESTS(REQUESTS[trial]), .TRANSFERS(TRANSFERS[trial]),
            .BUFFER_SLOTS(BUFFER_SLOTS[trial]), .FORWARD_LAT(FORWARD_LAT[trial]), .COMMITS(COMMITS[trial])) loss ();
        lsq_tb_fixture #(.CASE("device"), .TRIAL(trial), .REQUESTS(REQUESTS[trial]), .TRANSFERS(TRANSFERS[trial]),
            .BUFFER_SLOTS(BUFFER_SLOTS[trial]), .FORWARD_LAT(FORWARD_LAT[trial]), .COMMITS(COMMITS[trial])) device ();
        lsq_tb_fixture #(.CASE("random"), .TRIAL(trial), .REQUESTS(REQUESTS[trial]), .TRANSFERS(TRANSFERS[trial]),
            .BUFFER_SLOTS(BUFFER_SLOTS[trial]), .FORWARD_LAT(FORWARD_LAT[trial]), .COMMITS(COMMITS[trial])) random ();
        lsq_tb_fixture #(.CASE("random"), .DEFERS(1'b1), .TRIAL(trial), .REQUESTS(REQUESTS[trial]),
            .TRANSFERS(TRANSFERS[trial]), .BUFFER_SLOTS(BUFFER_SLOTS[trial]), .FORWARD_LAT(FORWARD_LAT[trial]),
            .COMMITS(COMMITS[trial])) random_deferring ();
        lsq_tb_fixture #(.CASE("defer"), .DEFERS(1'b1), .TRIAL(trial), .REQUESTS(REQUESTS[trial]),
            .TRANSFERS(TRANSFERS[trial]), .BUFFER_SLOTS(BUFFER_SLOTS[trial]), .FORWARD_LAT(FORWARD_LAT[trial]),
            .COMMITS(COMMITS[trial])) defer ();
        lsq_tb_fixture #(.CASE("squash"), .TRIAL(trial), .REQUESTS(REQUESTS[trial]), .TRANSFERS(TRANSFERS[trial]),
            .BUFFER_SLOTS(BUFFER_SLOTS[trial]), .FORWARD_LAT(FORWARD_LAT[trial]), .COMMITS(COMMITS[trial])) squash ();
        lsq_tb_fixture #(.CASE("reset"), .TRIAL(trial), .REQUESTS(REQUESTS[trial]), .TRANSFERS(TRANSFERS[trial]),
            .BUFFER_SLOTS(BUFFER_SLOTS[trial]), .FORWARD_LAT(FORWARD_LAT[trial]), .COMMITS(COMMITS[trial])) reset ();

        logic pair_done;

        if (BUFFER_SLOTS[trial] >= PAIR_SLOTS) begin : pair_trial
            lsq_tb_fixture #(.CASE("pair"), .TRIAL(trial), .REQUESTS(REQUESTS[trial]), .TRANSFERS(TRANSFERS[trial]),
                .BUFFER_SLOTS(BUFFER_SLOTS[trial]), .FORWARD_LAT(FORWARD_LAT[trial]), .COMMITS(COMMITS[trial])) pair ();
            assign pair_done = pair.done;
        end
        else begin : pair_skipped
            initial begin
                $display("SKIP lsq_tb trial %0d pair: needs BUFFER_SLOTS >= %0d, has %0d", trial, PAIR_SLOTS,
                    BUFFER_SLOTS[trial]);
            end

            assign pair_done = 1'b1;
        end

        assign done[trial] = timing.done && drain.done && loss.done && device.done && random.done && squash.done &&
            random_deferring.done && defer.done && reset.done && pair_done;
    end

    initial begin
        wait (&done);
        $display("PASS lsq_tb");
        $finish;
    end

    initial begin
        #50000000;
        $fatal(1, "lsq_tb: timeout");
    end
endmodule

// One case of one trial: the DUT, the execute, cache, memory and device models,
// their checks and the case file CASE names.
module lsq_tb_fixture #(
    parameter string CASE = "", // the case file this instance runs
    parameter bit DEFERS = 1'b0, // the cache model defers misses
    parameter int TRIAL = 0,
    parameter int REQUESTS = 1,
    parameter int TRANSFERS = 2,
    parameter int BUFFER_SLOTS = 5,
    parameter int FORWARD_LAT = 0,
    parameter int COMMITS = 2 // counted commits per cycle in the execute model
);
    import riscv_pkg::*;
    import core_uarch_pkg::*;
    import pipeline_pkg::*;

    // Address regions the cases use. The fault line and the device registers
    // are outside the RAM window that the reference memory follows.
    localparam word_t RAM = memory_map_pkg::RAM_BASE;
    localparam int RAM_WINDOW = 64;
    localparam word_t FAULT_LINE = RAM + 32'd64; // the cache faults every access to these two 16-byte lines
    localparam word_t DEVICE = memory_map_pkg::MMIO_BASE; // 16 bytes of device registers
    localparam word_t DEVICE_FAULT = DEVICE + 32'd12; // accesses to this register fault
    localparam word_t ABSENT = RAM + word_t'(`PRISM_RAM_BYTES); // RAM window beyond installed RAM
    localparam bit HAS_ABSENT = memory_map_pkg::RAM_LAST - RAM >= word_t'(`PRISM_RAM_BYTES);

    logic clk = 1'b0;
    logic n_rst = 1'b0;
    int cycle = 0;

    always #5 clk = !clk;

    always @(posedge clk) begin
        cycle <= cycle + 1;
    end

    stream_t stream;
    memory_fire_t request;
    logic request_first;
    logic [$clog2(TRANSFERS+1)-1:0] request_drop;
    logic request_ready;
    memory_response_t response;
    memory_response_t immediate;
    logic [$clog2(TRANSFERS+1)-1:0] squashed;
    logic [$clog2(TRANSFERS+1)-1:0] drop;
    logic commit;
    logic discard;
    result_t result;
    word_t owed_value;
    logic owed_valid;
    tag_t owed_tag;
    logic head_valid;
    tag_t head_tag;
    logic idle;
    logic drained;
    logic hold;
    logic clean;
    logic clean_done;
    logic halt;
    logic flushed;
    logic writeback_failed;
    word_t writeback_failed_line;
    dcache_if dcache();

    lsq #(.REQUESTS(REQUESTS), .TRANSFERS(TRANSFERS), .BUFFER_SLOTS(BUFFER_SLOTS), .FORWARD_LAT(FORWARD_LAT)) dut (
        .clk(clk), .n_rst(n_rst), .stream(stream), .request(request), .request_first(request_first),
        .request_drop(request_drop),
        .request_ready(request_ready),
        .response(response), .immediate(immediate), .squashed(squashed), .drop(drop), .commit(commit), .discard(discard),
        .response_commit(commit), .response_discard(discard), .result(result),
        .bypass_cache_valid(), .bypass_cache_live(), .bypass_cache_tag(), .bypass_cache_value(),
        .bypass_owed_value(owed_value), .bypass_owed_valid(owed_valid), .bypass_owed_tag(owed_tag),
        .head_valid(head_valid), .head_tag(head_tag), .idle(idle), .drained(drained), .hold(hold),
        .clean(clean), .clean_done(clean_done), .halt(halt), .flushed(flushed),
        .writeback_failed(writeback_failed), .writeback_failed_line(writeback_failed_line), .dcache(dcache)
    );

    logic done = 1'b0;

    task automatic check(input bit ok, input string what);
        if (!ok) begin
            $fatal(1, "lsq_tb trial %0d %s case, cycle %0d: %s", TRIAL, CASE, cycle, what);
        end
    endtask

    function automatic int size_bytes(input access_size_t size);
        case (size)
            ACCESS_BYTE: begin
                return 1;
            end

            ACCESS_HALF: begin
                return 2;
            end

            default: begin
                return 4;
            end
        endcase
    endfunction

    function automatic logic in_ram(input word_t address);
        return address - RAM < word_t'(RAM_WINDOW);
    endfunction

    function automatic logic in_fault_line(input word_t address);
        return address - FAULT_LINE < 32'd32;
    endfunction

    function automatic logic in_device(input word_t address);
        return address - DEVICE < 32'd16;
    endfunction

    function automatic logic in_device_fault(input word_t address);
        return address - DEVICE_FAULT < 32'd4;
    endfunction

    function automatic logic in_absent(input word_t address);
        return HAS_ABSENT && address - ABSENT < 32'd4;
    endfunction

    function automatic logic misaligned(input word_t address, input access_size_t size);
        return (size == ACCESS_WORD && address[1:0] != 2'b00) || (size == ACCESS_HALF && address[0]);
    endfunction

    // The cause the access commits with, or 0 when it completes; every cause
    // the cases expect is nonzero.
    function automatic logic [7:0] expected_cause(input word_t address, input access_size_t size, input logic store);
        if (misaligned(address, size)) begin
            return store ? trap_causes_pkg::STORE_MISALIGNED[7:0] : trap_causes_pkg::LOAD_MISALIGNED[7:0];
        end

        if (in_device_fault(address) || in_absent(address) || (!store && in_fault_line(address))) begin
            return store ? trap_causes_pkg::STORE_ACCESS_FAULT[7:0] : trap_causes_pkg::LOAD_ACCESS_FAULT[7:0];
        end
        return 8'd0;
    endfunction

    function automatic logic [3:0] lanes_of(input word_t address, input access_size_t size);
        case (size)
            ACCESS_BYTE: begin
                return 4'b0001 << address[1:0];
            end

            ACCESS_HALF: begin
                return 4'b0011 << address[1:0];
            end

            default: begin
                return 4'b1111;
            end
        endcase
    endfunction

    function automatic word_t extend(input word_t low, input access_size_t size, input logic load_unsigned);
        case (size)
            ACCESS_BYTE: begin
                return load_unsigned ? {24'b0, low[7:0]} : {{24{low[7]}}, low[7:0]};
            end

            ACCESS_HALF: begin
                return load_unsigned ? {16'b0, low[15:0]} : {{16{low[15]}}, low[15:0]};
            end

            default: begin
                return low;
            end
        endcase
    endfunction

    // Memory images. cache_ram is what the D-cache holds; ref_ram has every
    // committed store. device_regs is the device; ref_device its expected state.
    logic [7:0] cache_ram [RAM_WINDOW];
    logic [7:0] ref_ram [RAM_WINDOW];
    logic [7:0] device_regs [16];
    logic [7:0] ref_device [16];

    // Bytes at address, low-packed.
    function automatic word_t cache_view(input word_t address, input access_size_t size);
        word_t value;
        value = '0;
        for (int b = 0; b < size_bytes(size); b++) begin
            if (in_ram(address + word_t'(b))) begin
                value[8*b +: 8] = cache_ram[address + word_t'(b) - RAM];
            end
            else if (in_device(address + word_t'(b))) begin
                value[8*b +: 8] = device_regs[address + word_t'(b) - DEVICE];
            end
        end
        return value;
    endfunction

    function automatic word_t reference_view(input word_t address, input access_size_t size);
        word_t value;
        value = '0;
        for (int b = 0; b < size_bytes(size); b++) begin
            if (in_ram(address + word_t'(b))) begin
                value[8*b +: 8] = ref_ram[address + word_t'(b) - RAM];
            end
            else if (in_device(address + word_t'(b))) begin
                value[8*b +: 8] = ref_device[address + word_t'(b) - DEVICE];
            end
        end
        return value;
    endfunction

    // D-cache model. A RAM access completes in its first enabled cycle or,
    // with miss_percent, after up to miss_delay more; a device access after
    // one to three. write_hold leaves writes waiting. With DEFERS, a RAM access
    // that would wait is deferred, as is one to a deferred access's line.
    int miss_percent;
    int miss_delay;
    logic write_hold;
    word_t slow_write_address; // writes to this address wait slow_write_cycles extra cycles
    int slow_write_cycles;
    word_t slow_read_address; // the same for reads
    int slow_read_cycles;
    // Cache loss reports of CACHE_LOST_LINE: cache_reports_left more cycles of
    // them; a faulting write starts reports_after_fault from the next cycle.
    localparam word_t CACHE_LOST_LINE = 32'h0000_7f00;
    int cache_reports_left;
    int cache_reports_wanted; // a case asks for this many reports from the next cycle
    int reports_after_fault;
    int report_at; // cycle of the LSQ's last lost-store report
    int cache_reports_made;
    int cache_reports_seen;
    logic probe_ready; // a probe was taken at the last edge
    word_t probe_address_held;
    access_size_t probe_size_held;
    logic ongoing; // the enabled access has waited at least one edge
    int wait_left;
    int miss_draw; // wait for the next RAM access, drawn every cycle
    int device_draw; // wait for the next device access
    logic held_write;
    word_t held_address;
    access_size_t held_size;
    word_t held_data;
    logic hold_before; // hold in the previous cycle
    int loads_under_hold; // loads and device accesses that started since hold rose
    logic unprobed; // the last edge answered the access behind the port, so the next one has no probe
    logic idle_before; // idle in the previous cycle
    logic device_idle_at_start [word_t]; // idle in the cycle each device access started, per address
    logic active;
    logic first; // the enabled access's first cycle
    int remaining;
    logic faulting;
    int clean_cycles;
    int halt_cycles;

    typedef struct packed {
        logic write;
        word_t address;
        access_size_t size;
        word_t data;
        logic fault;
    } device_access_t;
    device_access_t device_log [$]; // device accesses performed and not yet committed

    // Accesses the cache model deferred, by access_id. One completes per
    // cycle; ones to the same line complete in the order they came.
    typedef struct packed {
        logic valid;
        logic write;
        logic fault;
        logic second; // behind the other one on its line
        word_t address;
        access_size_t size;
        word_t data;
        int wait_left;
    } deferral_t;
    deferral_t [1:0] deferrals;
    logic completing; // deferrals[completing_id] completes in this cycle
    logic completing_id;
    logic pair_draw; // this cycle may answer the access behind the port
    logic can_defer;
    logic would_wait; // the port's access cannot hit in its first cycle
    logic next_can_hit;
    logic pairable;
    int deferred_pairs; // coverage: both deferrals in use
    int shared_edges; // a completion beside a hit
    int next_hits;
    int next_deferrals;
    int bulk_drops; // two squashed accesses left in one cycle
    int immediate_drops; // immediate taken in a cycle that dropped squashed accesses
    int pushes_between; // an access was pushed ahead of a squashed one's discard

    function automatic logic same_line(input word_t a, input word_t b);
        return a[31:4] == b[31:4];
    endfunction

    function automatic logic line_deferred(input word_t address);
        return (deferrals[0].valid && same_line(deferrals[0].address, address)) ||
            (deferrals[1].valid && same_line(deferrals[1].address, address));
    endfunction

    // Committed stores to installed RAM in commit order. The cache must
    // complete exactly these writes, in this order (per word with DEFERS), each
    // within STORE_AGE_LIMIT cycles of its commit.
    typedef struct packed {
        word_t address;
        access_size_t size;
        word_t data; // low-packed, bytes beyond size zero
        int committed; // commit cycle
    } expected_write_t;
    localparam int STORE_AGE_LIMIT = 400;
    expected_write_t expected_writes [$];

    function automatic word_t size_mask(input access_size_t size);
        return size == ACCESS_BYTE ? 32'h0000_00ff : size == ACCESS_HALF ? 32'h0000_ffff : 32'hffff_ffff;
    endfunction
    word_t lost_expected [$]; // lines of committed stores the cache will lose
    int first_write_at [word_t]; // cycle of the last write access's first cycle, per address
    int first_read_at [word_t];

    assign active = dcache.read_enable || dcache.write_enable;
    assign first = active && !ongoing;

    always_comb begin : cache_answer
        remaining = first ? (memory_map_pkg::is_reservable(dcache.address) ? miss_draw : device_draw) : wait_left;
        if (first && dcache.write_enable && dcache.address == slow_write_address) begin
            remaining = slow_write_cycles;
        end
        else if (first && dcache.read_enable && dcache.address == slow_read_address) begin
            remaining = slow_read_cycles;
        end
        can_defer = DEFERS && first && dcache.defer_ready && memory_map_pkg::is_reservable(dcache.address) &&
            !dcache.clean && !dcache.halt;
        would_wait = remaining != 0 || line_deferred(dcache.address) || (write_hold && dcache.write_enable);
        dcache.deferred = can_defer && would_wait;
        faulting = in_device_fault(dcache.address) || in_absent(dcache.address) || in_fault_line(dcache.address);
        dcache.hit = active && remaining == 0 && !faulting && !(write_hold && dcache.write_enable) &&
            !dcache.deferred && !dcache.clean && !dcache.halt;
        dcache.access_fault = active && remaining == 0 && faulting && !dcache.deferred && !dcache.clean &&
            !dcache.halt;
        dcache.read_data = cache_view(dcache.address, dcache.size);
        pairable = DEFERS && pair_draw && first && dcache.next_enable &&
            memory_map_pkg::is_reservable(dcache.address) && memory_map_pkg::is_reservable(dcache.next_address) &&
            !same_line(dcache.address, dcache.next_address);
        next_can_hit = !line_deferred(dcache.next_address) && !in_fault_line(dcache.next_address) &&
            !in_absent(dcache.next_address);
        dcache.next_hit = pairable && dcache.deferred && next_can_hit;
        dcache.next_deferred = pairable && dcache.hit && !in_absent(dcache.next_address);
        dcache.next_read_data = cache_view(dcache.next_address, dcache.next_size);
        dcache.completion = completing;
        dcache.completion_id = completing_id;
        dcache.completion_fault = completing && deferrals[completing_id].fault;
        dcache.completion_data = cache_view(deferrals[completing_id].address, deferrals[completing_id].size);
    end

    assign dcache.clean_done = dcache.clean && clean_cycles >= 2;
    assign dcache.flushed = halt_cycles >= 2;
    assign dcache.writeback_failed = cache_reports_left > 0;
    assign dcache.writeback_failed_line = CACHE_LOST_LINE;
    assign dcache.lock_wait = 1'b0;
    assign dcache.snooped = 1'b0;
    assign dcache.snooped_address = '0;

    // The execute model, declared here so the cache model can check that
    // device accesses come from the head.
    typedef enum int {
        OP_ALU,
        OP_BRANCH, // commits a stream change (a mispredicted branch)
        OP_LOAD,
        OP_STORE,
        OP_FENCE   // at the head: hold, wait for drained, clean, release
    } op_kind_t;

    typedef struct packed {
        op_kind_t kind;
        int label; // index in a directed program; -1 for random micro-ops
        stream_t stream;
        longint seq;
        longint wait_seq; // early issue once every micro-op up to this one has left
        int latency; // ALU and branch: cycles from issue to commit
        int ready_cycle;
        int front_cycle; // memory micro-op: at the memory unit's front from this cycle
        logic in_lsq;
        access_size_t size;
        logic load_unsigned;
        word_t base;
        word_t offset;
        word_t data;
        logic result_seen;
        word_t result_value;
        logic owed_seen; // offered on bypass_owed_*
        word_t owed_value;
    } op_t;

    // Micro-ops the execute model holds: one for every tag.
    localparam int MODEL_DEPTH = 2 ** TAG_W;

    op_t ops [MODEL_DEPTH];
    op_t pending_ops [$]; // micro-ops not yet issued
    int head;
    int tail;
    int count;
    int memory_unit; // tag of the memory micro-op waiting at the memory unit, or -1
    longint next_seq;
    stream_t stream_now; // execute's stream during the commit loop
    logic model_on;
    int fence_phase;
    logic hold_request;
    logic clean_request;
    logic halt_request;
    logic drained_before;
    int drained_since; // cycle in which drained last rose
    int last_progress_cycle; // last push, retirement or completed cache access
    int case_start;
    int case_limit = 1000000; // cycles the current case may take
    int committed_ops;
    int discarded_ops;
    int results_seen;
    int owed_waits; // a load owed its result while result carried another
    int push_at [int]; // per directed label
    int commit_at [int];
    int discard_at [int];
    int result_at [int];
    logic immediate_at [int];
    word_t value_at [int];
    int request_count_at [int]; // directed cases: the LSQ's requests occupancy at the start of each cycle
    int transfer_count_at [int]; // the same for the transfers queue
    int buffer_count_at [int]; // directed cases: the LSQ's store-buffer occupancy at the start of each cycle
    logic idle_at [int]; // directed cases: idle in each cycle
    memory_response_t presented_immediate; // immediate before the commit loop, with request.valid low

    // The cache completes a write: the next committed store, and with DEFERS
    // the next one to its word.
    task automatic finish_write(input word_t address, input access_size_t size, input word_t data, input logic fault);
        int index;
        index = 0;
        if (memory_map_pkg::is_reservable(address)) begin
            while (DEFERS && index < expected_writes.size() &&
                    expected_writes[index].address[31:2] != address[31:2]) begin
                index++;
            end
            check(index < expected_writes.size() && expected_writes[index].address == address &&
                expected_writes[index].size == size && expected_writes[index].data == (data & size_mask(size)),
                $sformatf("cache write %08x size %0d data %08x is not the next committed store", address, size, data));
            expected_writes.delete(index);
        end

        for (int b = 0; b < size_bytes(size); b++) begin
            if (!fault && in_ram(address + word_t'(b))) begin
                cache_ram[address + word_t'(b) - RAM] = data[8*b +: 8];
            end
            else if (!fault && in_device(address + word_t'(b))) begin
                device_regs[address + word_t'(b) - DEVICE] = data[8*b +: 8];
            end
        end
    endtask

    // Deferred accesses and answers on next_* for one edge.
    task automatic deferral_step();
        deferral_t [1:0] held;
        deferral_t arriving;
        logic [1:0] ready;
        held = deferrals;
        check(!(dcache.clean || dcache.halt || drained) || !(held[0].valid || held[1].valid),
            "maintenance or drained with an access deferred");
        check(!(dcache.read_enable || dcache.write_enable) || !held[dcache.access_id].valid,
            "access_id of a deferred access used again");
        deferred_pairs += int'(held[0].valid && held[1].valid);
        shared_edges += int'(completing && dcache.hit);
        if (completing) begin
            if (held[completing_id].write) begin
                finish_write(held[completing_id].address, held[completing_id].size, held[completing_id].data,
                    held[completing_id].fault);
            end
            held[completing_id].valid = 1'b0;
            held[!completing_id].second = 1'b0;
            last_progress_cycle = cycle;
        end

        if (dcache.next_hit) begin
            next_hits++;
            check(!misaligned(dcache.next_address, dcache.next_size), "misaligned access behind the port");
            if (dcache.next_write) begin
                finish_write(dcache.next_address, dcache.next_size, dcache.next_write_data, 1'b0);
                first_write_at[dcache.next_address] = cycle;
            end
            else begin
                first_read_at[dcache.next_address] = cycle;
            end
        end

        if (dcache.deferred || dcache.next_deferred) begin
            next_deferrals += int'(dcache.next_deferred);
            arriving.valid = 1'b1;
            arriving.write = dcache.next_deferred ? dcache.next_write : dcache.write_enable;
            arriving.address = dcache.next_deferred ? dcache.next_address : dcache.address;
            arriving.size = dcache.next_deferred ? dcache.next_size : dcache.size;
            arriving.data = dcache.next_deferred ? dcache.next_write_data : dcache.write_data;
            arriving.fault = in_fault_line(arriving.address) || in_absent(arriving.address);
            arriving.second = held[!dcache.access_id].valid &&
                same_line(held[!dcache.access_id].address, arriving.address);
            arriving.wait_left = dcache.next_deferred || remaining == 0 ? $urandom_range(miss_delay) : remaining;
            if (dcache.next_deferred && arriving.write) begin
                first_write_at[arriving.address] = cycle;
            end
            else if (dcache.next_deferred) begin
                first_read_at[arriving.address] = cycle;
            end
            held[dcache.access_id] = arriving;
        end

        for (int id = 0; id < 2; id++) begin
            ready[id] = held[id].valid && !held[id].second && held[id].wait_left == 0;
            if (held[id].wait_left > 0 && !held[id].second) begin
                held[id].wait_left--;
            end
        end
        completing <= |ready;
        completing_id <= &ready ? 1'($urandom) : ready[1];
        pair_draw <= 1'($urandom);
        deferrals <= held;
    endtask

    always @(posedge clk) begin : cache_model
        if (!n_rst) begin
            cache_reports_left <= 0;
            ongoing <= 1'b0;
            probe_ready <= 1'b0;
            unprobed <= 1'b0;
            clean_cycles <= 0;
            halt_cycles <= 0;
            deferrals <= '0;
            completing <= 1'b0;
            completing_id <= 1'b0;
            pair_draw <= 1'b0;
        end
        else begin
            deferral_step();
            if (dcache.probe_accept) begin
                check(!dcache.clean && !dcache.halt, "probe during maintenance");
            end

            if (expected_writes.size() != 0) begin
                check(cycle - expected_writes[0].committed <= STORE_AGE_LIMIT,
                    $sformatf("store to %08x committed at %0d has not reached the cache", expected_writes[0].address,
                    expected_writes[0].committed));
                check(!drained || expected_writes[0].committed == cycle,
                    $sformatf("drained with the store to %08x committed at %0d not written",
                    expected_writes[0].address, expected_writes[0].committed));
            end

            // Execute takes an interrupt only with idle high, so idle is low
            // from the cycle a device access starts until execute pops it.
            if (active && !memory_map_pkg::is_reservable(dcache.address)) begin
                check(!idle, $sformatf("idle high while the device access at %08x is enabled", dcache.address));
            end

            if (device_log.size() != 0) begin
                check(!idle, "idle high while a performed device access waits to be popped");
            end

            if (active) begin
                check(!misaligned(dcache.address, dcache.size), "misaligned access enabled");
                check(!dcache.clean && !dcache.halt, "access enabled during maintenance");
                check(!(dcache.read_enable && dcache.write_enable), "read and write enabled together");
                if (first) begin
                    check(unprobed || probe_ready && dcache.address == probe_address_held && dcache.size == probe_size_held,
                        $sformatf("access at %08x without its probe one edge earlier", dcache.address));
                    if (dcache.read_enable || !memory_map_pkg::is_reservable(dcache.address)) begin
                        check(!hold_before || (memory_map_pkg::is_reservable(dcache.address) && loads_under_hold == 0),
                            "load or device access sent under hold");
                        loads_under_hold = hold_before ? loads_under_hold + 1 : 0;
                    end

                    if (!memory_map_pkg::is_reservable(dcache.address)) begin
                        check(!idle_before, $sformatf("device access at %08x started in a cycle with idle high",
                            dcache.address));
                        device_idle_at_start[dcache.address] = idle_before;
                        check(expected_writes.size() == 0, $sformatf(
                            "device access at %08x started before the committed store to %08x reached the cache",
                            dcache.address, expected_writes[0].address));
                        check(head_valid && count != 0 && int'(head_tag) == head && ops[head].in_lsq &&
                            ops[head].stream == stream && ops[head].base + ops[head].offset == dcache.address,
                            $sformatf("device access at %08x not from the in-flight head", dcache.address));
                    end

                    if (dcache.write_enable) begin
                        first_write_at[dcache.address] = cycle;
                    end
                    else begin
                        first_read_at[dcache.address] = cycle;
                    end
                end
                else begin
                    check(held_write == dcache.write_enable && held_address == dcache.address &&
                        held_size == dcache.size && (!held_write || held_data == dcache.write_data),
                        "access fields changed before completion");
                end

                if (dcache.deferred) begin
                    ongoing <= 1'b0;
                    last_progress_cycle = cycle;
                end
                else if (dcache.hit || dcache.access_fault) begin
                    ongoing <= 1'b0;
                    last_progress_cycle = cycle;
                    if (dcache.write_enable) begin
                        finish_write(dcache.address, dcache.size, dcache.write_data, dcache.access_fault);
                    end

                    if (!memory_map_pkg::is_reservable(dcache.address)) begin
                        device_access_t performed;
                        performed.write = dcache.write_enable;
                        performed.address = dcache.address;
                        performed.size = dcache.size;
                        performed.data = dcache.write_data;
                        performed.fault = dcache.access_fault;
                        device_log.push_back(performed);
                    end
                end
                else begin
                    ongoing <= 1'b1;
                    wait_left <= remaining > 0 ? remaining - 1 : 0;
                    held_write <= dcache.write_enable;
                    held_address <= dcache.address;
                    held_size <= dcache.size;
                    held_data <= dcache.write_data;
                end
            end

            probe_ready <= dcache.probe_accept && (!active || dcache.hit || dcache.deferred);
            unprobed <= dcache.next_hit || dcache.next_deferred;
            probe_address_held <= dcache.probe_address;
            probe_size_held <= dcache.probe_size;
            miss_draw <= miss_percent > 0 && $urandom_range(99) < miss_percent ? 1 + $urandom_range(miss_delay - 1) : 0;
            device_draw <= 1 + $urandom_range(2);
            hold_before <= hold;
            idle_before <= idle;
            if (dcache.writeback_failed) begin
                cache_reports_made++;
            end

            if ((active && dcache.write_enable && dcache.access_fault) ||
                (dcache.completion_fault && deferrals[dcache.completion_id].write)) begin
                cache_reports_left <= reports_after_fault;
            end
            else if (cache_reports_wanted > 0) begin
                cache_reports_left <= cache_reports_wanted;
                cache_reports_wanted = 0;
            end
            else if (cache_reports_left > 0) begin
                cache_reports_left <= cache_reports_left - 1;
            end
            clean_cycles <= dcache.clean ? clean_cycles + 1 : 0;
            halt_cycles <= dcache.halt ? halt_cycles + 1 : 0;
        end
    end

    // Loss reports: the LSQ reports each committed store the cache faults
    // once, with its line, and passes every cache report through first.
    always @(posedge clk) begin : lost_store_monitor
        if (n_rst && writeback_failed && dcache.writeback_failed) begin
            check(writeback_failed_line == CACHE_LOST_LINE, "the cache's loss report shows another line");
            cache_reports_seen++;
        end
        else if (n_rst && writeback_failed) begin
            int index;
            report_at = cycle;
            index = 0;
            while (DEFERS && index < lost_expected.size() &&
                    !same_line(lost_expected[index], writeback_failed_line)) begin
                index++;
            end
            check(index < lost_expected.size() && writeback_failed_line == (lost_expected[index] & ~word_t'(15)),
                $sformatf("lost store reported with line %08x", writeback_failed_line));
            lost_expected.delete(index);
        end
    end

    // Execute model, the only driver of the LSQ's execute-side inputs. The
    // registers the LSQ reads (stream, head, hold, clean, halt) change just
    // after each rising edge; request, commit and discard are decided at the
    // falling edge and cleared after the next rising edge.
    initial begin : execute_process
        request = '0;
        request_first = 1'b0;
        request_drop = '0;
        drop = '0;
        commit = 1'b0;
        discard = 1'b0;
        stream = '0;
        head_valid = 1'b0;
        head_tag = '0;
        hold = 1'b0;
        clean = 1'b0;
        halt = 1'b0;
        forever begin
            @(posedge clk);
            #1;
            request = '0;
            // Execute drives the waiting memory micro-op's access from its
            // registers every cycle; request.valid rises only at the push.
            if (model_on && memory_unit >= 0 && !ops[memory_unit].in_lsq) begin
                present_access(memory_unit);
            end
            request_first = 1'b0;
            request_drop = '0;
            drop = '0;
            commit = 1'b0;
            discard = 1'b0;
            stream = stream_now;
            head_valid = count != 0;
            head_tag = tag_t'(head);
            hold = hold_request;
            clean = clean_request;
            halt = halt_request;
            if (CASE != "random") begin
                request_count_at[cycle] = $countones(dut.request_valid);
                transfer_count_at[cycle] = $countones(dut.transfer_valid);
                buffer_count_at[cycle] = $countones(dut.buffer_valid);
            end
            @(negedge clk);
            if (CASE != "random") begin
                idle_at[cycle] = idle;
            end

            if (n_rst && model_on) begin
                if (memory_unit >= 0) begin
                    request_drop = squashed_ahead(memory_unit);
                    #1;
                end
                presented_immediate = immediate;
                observe_result();
                commit_begin();
                while (!loop_stop) begin
                    commit_iteration();
                    if (pushed_tag >= 0) begin
                        #1;
                        commit_settle();
                    end
                end
                issue();
            end

            if (drained && !drained_before) begin
                drained_since = cycle;
            end
            drained_before = drained;
        end
    end

    task automatic observe_result();
        check(result.valid === 1'b0 || result.valid === 1'b1, "result.valid is unknown");
        if (result.valid) begin
            int tag;
            tag = int'(result.tag);
            check(count != 0 && ops[tag].kind == OP_LOAD && ops[tag].in_lsq && ops[tag].stream == stream_now &&
                ops[tag].seq >= ops[head].seq, $sformatf("result for tag %0d, not a current load in the LSQ", tag));
            check(!ops[tag].result_seen, $sformatf("second result for tag %0d", tag));
            ops[tag].result_seen = 1'b1;
            ops[tag].result_value = result.value;
            results_seen++;
            if (ops[tag].label >= 0) begin
                result_at[ops[tag].label] = cycle;
            end
        end
        if (owed_valid) begin
            int owing;
            owing = int'(owed_tag);
            check(count != 0 && ops[owing].kind == OP_LOAD && ops[owing].in_lsq &&
                ops[owing].stream == stream_now, $sformatf("tag %0d owes a result, not a current load", owing));
            check(!ops[owing].owed_seen || ops[owing].owed_value == owed_value, "an owed value changed");
            ops[owing].owed_seen = 1'b1;
            ops[owing].owed_value = owed_value;
            owed_waits += int'(result.valid && result.tag != owed_tag);
        end
    endtask

    function automatic logic in_flight_older(input longint seq);
        return count != 0 && ops[head].seq <= seq;
    endfunction

    // Execute requests no memory micro-op while an older fence is in flight
    // (gem5's lastMemBarrier).
    function automatic logic fence_older(input int tag);
        for (int k = 0; k < count; k++) begin
            if ((head + k) % MODEL_DEPTH == tag) begin
                return 1'b0;
            end

            if (ops[(head + k) % MODEL_DEPTH].kind == OP_FENCE) begin
                return 1'b1;
            end
        end
        return 1'b0;
    endfunction

    // Squashed accesses the commit loop drops before it can push tag: those
    // ahead of the first other micro-op younger than the one tag waits for,
    // its address producer or the youngest fence ahead of it.
    function automatic logic [$clog2(TRANSFERS+1)-1:0] squashed_ahead(input int tag);
        logic [$clog2(TRANSFERS+1)-1:0] found;
        longint wait_seq;
        found = '0;
        wait_seq = ops[tag].wait_seq;
        for (int k = 0; k < count; k++) begin
            if (ops[(head + k) % MODEL_DEPTH].kind == OP_FENCE && ops[(head + k) % MODEL_DEPTH].seq < ops[tag].seq &&
                    ops[(head + k) % MODEL_DEPTH].seq > wait_seq) begin
                wait_seq = ops[(head + k) % MODEL_DEPTH].seq;
            end
        end

        for (int k = 0; k < count; k++) begin
            if (ops[(head + k) % MODEL_DEPTH].in_lsq && found != squashed) begin
                found = found + 1'b1;
            end
            else if (ops[(head + k) % MODEL_DEPTH].seq > wait_seq) begin
                return found;
            end
        end
        return found;
    endfunction

    task automatic retire(input logic counted);
        if (counted && ops[head].label >= 0) begin
            commit_at[ops[head].label] = cycle;
        end
        else if (ops[head].label >= 0) begin
            discard_at[ops[head].label] = cycle;
        end
        if (memory_unit == head) begin
            memory_unit = -1;
        end
        head = (head + 1) % MODEL_DEPTH;
        count--;
        last_progress_cycle = cycle;
        if (counted) begin
            committed_ops++;
        end
        else begin
            discarded_ops++;
        end
    endtask

    // Checks a memory response for the head and applies its effects.
    // Returns 1 when the commit changes the stream (a trap).
    task automatic take_response(input memory_response_t record, input logic from_immediate, output logic trapped);
        op_t op;
        word_t address;
        logic [7:0] cause;
        logic [3:0] lanes;
        word_t expected;
        op = ops[head];
        trapped = 1'b0;
        check(int'(record.tag) == head, $sformatf("response tag %0d for head %0d", record.tag, head));
        if (op.stream != stream_now) begin
            discard = 1'b1;
            retire(1'b0);
            return;
        end

        commit = 1'b1;
        address = op.base + op.offset;
        cause = expected_cause(address, op.size, op.kind == OP_STORE);
        lanes = lanes_of(address, op.size);
        check(record.store == (op.kind == OP_STORE), "response store flag");
        check(record.address == address, $sformatf("response address %08x, expected %08x", record.address, address));
        if (!memory_map_pkg::is_reservable(address) && !misaligned(address, op.size)) begin
            check(device_log.size() != 0, $sformatf("device access at %08x committed without being performed",
                address));
            check(device_log[0].address == address && device_log[0].write == (op.kind == OP_STORE) &&
                device_log[0].size == op.size && device_log[0].fault == (cause != 0) &&
                (op.kind != OP_STORE || (device_log[0].data & size_mask(op.size)) == (op.data & size_mask(op.size))),
                $sformatf("device access at %08x performed as %08x", address, device_log[0].address));
            void'(device_log.pop_front());
        end

        if (cause != 0) begin
            check(record.fault && record.fault_cause == cause,
                $sformatf("access at %08x: fault %0d cause %0d, expected cause %0d", address, record.fault,
                record.fault_cause, cause));
            check(record.read_mask == 4'b0 && record.write_mask == 4'b0, "faulting access reports bytes");
            stream_now = stream_now + 1'b1;
            trapped = 1'b1;
        end
        else if (op.kind == OP_LOAD) begin
            expected = reference_view(address, op.size);
            check(!record.fault, $sformatf("load at %08x faults with cause %0d", address, record.fault_cause));
            check(record.load_value == extend(expected, op.size, op.load_unsigned),
                $sformatf("load at %08x returned %08x, expected %08x", address, record.load_value,
                extend(expected, op.size, op.load_unsigned)));
            check(record.read_mask == lanes && record.write_mask == 4'b0, "load byte masks");
            check(record.read_value == (expected << (8 * address[1:0])),
                $sformatf("load at %08x raw bytes %08x", address, record.read_value));
            // Only a load popped through immediate may leave without a result,
            // and no load does with FORWARD_LAT 1.
            check(FORWARD_LAT == 0 || op.result_seen,
                $sformatf("load at %08x, tag %0d, popped without its result", address, record.tag));
            check(from_immediate || op.result_seen,
                $sformatf("load at %08x, tag %0d, popped on response without its result", address, record.tag));
            if (op.result_seen) begin
                check(op.result_value == record.load_value, "result value differs from the committed value");
            end
            check(!op.owed_seen || op.owed_value == record.load_value,
                $sformatf("load at %08x owed %08x, committed %08x", address, op.owed_value, record.load_value));
            if (op.label >= 0) begin
                value_at[op.label] = record.load_value;
            end
        end
        else begin
            check(!record.fault, $sformatf("store at %08x faults with cause %0d", address, record.fault_cause));
            check(record.write_mask == lanes && record.read_mask == 4'b0, "store byte masks");
            check(record.write_value == ((op.data << (8 * address[1:0])) & {{8{lanes[3]}}, {8{lanes[2]}},
                {8{lanes[1]}}, {8{lanes[0]}}}), $sformatf("store at %08x write value %08x", address,
                record.write_value));
            for (int b = 0; b < size_bytes(op.size); b++) begin
                if (in_ram(address + word_t'(b))) begin
                    ref_ram[address + word_t'(b) - RAM] = op.data[8*b +: 8];
                end
                else if (in_device(address + word_t'(b))) begin
                    ref_device[address + word_t'(b) - DEVICE] = op.data[8*b +: 8];
                end
            end
            if (in_fault_line(address)) begin
                lost_expected.push_back(address);
            end

            if (memory_map_pkg::is_reservable(address)) begin
                expected_write_t written;
                written.address = address;
                written.size = op.size;
                written.data = op.data & size_mask(op.size);
                written.committed = cycle;
                expected_writes.push_back(written);
            end
        end

        if (op.label >= 0) begin
            immediate_at[op.label] = from_immediate;
        end
        retire(1'b1);
    endtask

    // gem5 Execute::commit for one cycle, with one pop of response or immediate
    // beside the squashed accesses: up to COMMITS counted commits and one push,
    // stopping at a stream change. execute_process runs commit_iteration until
    // loop_stop; after a push it lets immediate settle and calls commit_settle.
    int loop_counted;
    int loop_iterations;
    logic loop_popped;
    logic loop_pushed;
    logic loop_stop;
    int pushed_tag; // pushed in this iteration, waiting for immediate to settle; -1 otherwise

    // Commit gate (gem5 getCommittingThread): a head that waits in the LSQ
    // without its response, and is not squashed, stops the whole loop.
    task automatic commit_begin();
        loop_counted = 0;
        loop_iterations = 0;
        loop_popped = 1'b0;
        loop_pushed = 1'b0;
        loop_stop = count != 0 && ops[head].in_lsq && squashed == '0 && !(response.valid && int'(response.tag) == head);
        pushed_tag = -1;
    endtask

    task automatic commit_iteration();
        logic completed;
        logic trapped;
        if (loop_iterations == 8 || count == 0) begin
            loop_stop = 1'b1;
            return;
        end
        loop_iterations++;
        completed = 1'b0;
        if (ops[head].in_lsq && drop != squashed) begin
            check(ops[head].stream != stream_now, "current-stream access counted as squashed");
            drop = drop + 1'b1;
            bulk_drops += int'(int'(drop) == 2);
            retire(1'b0);
            completed = 1'b1;
        end
        else if (ops[head].in_lsq && !loop_popped && response.valid && int'(response.tag) == head) begin
            take_response(response, 1'b0, trapped);
            loop_popped = 1'b1;
            completed = 1'b1;
            if (commit) begin
                loop_counted++;
            end
            loop_stop = trapped;
        end
        else if (!loop_pushed && memory_unit >= 0 && !ops[memory_unit].in_lsq &&
            cycle >= ops[memory_unit].front_cycle && ops[memory_unit].stream == stream_now && request_ready &&
            !in_flight_older(ops[memory_unit].wait_seq) && !fence_older(memory_unit)) begin
            pushed_tag = memory_unit;
            present_access(pushed_tag);
            request.valid = 1'b1;
            // gem5 places the push where it falls in the commit loop: after a
            // response popped in an earlier iteration, before one popped later.
            request_first = !loop_popped;
            check(loop_popped || drop == request_drop,
                $sformatf("the model pushes behind %0d squashed accesses, presented %0d", drop, request_drop));
            pushes_between += int'(!loop_popped && drop != squashed);
            ops[pushed_tag].in_lsq = 1'b1;
            memory_unit = -1;
            loop_pushed = 1'b1;
            last_progress_cycle = cycle;
            if (ops[pushed_tag].label >= 0) begin
                push_at[ops[pushed_tag].label] = cycle;
            end
            return;
        end
        else if (ops[head].in_lsq) begin
            completed = 1'b0;
        end
        else if (ops[head].stream != stream_now) begin
            // A wrong-path memory micro-op leaves from its FU front.
            if (!(ops[head].kind == OP_LOAD || ops[head].kind == OP_STORE) || cycle >= ops[head].front_cycle) begin
                retire(1'b0);
                completed = 1'b1;
            end
        end
        else if ((ops[head].kind == OP_ALU || ops[head].kind == OP_BRANCH) && cycle >= ops[head].ready_cycle) begin
            logic branch;
            branch = ops[head].kind == OP_BRANCH;
            retire(1'b1);
            loop_counted++;
            completed = 1'b1;
            if (branch) begin
                stream_now = stream_now + 1'b1;
                loop_stop = 1'b1;
            end
        end
        else if (ops[head].kind == OP_FENCE) begin
            fence_step(completed);
            if (completed) begin
                retire(1'b0);
            end
        end

        if (!completed || loop_counted == COMMITS) begin
            loop_stop = 1'b1;
        end
    endtask

    // The access in request, with valid low.
    task automatic present_access(input int tag);
        request.tag = tag_t'(tag);
        request.stream = ops[tag].stream;
        request.store = ops[tag].kind == OP_STORE;
        request.size = ops[tag].size;
        request.load_unsigned = ops[tag].load_unsigned;
        request.base = ops[tag].base;
        request.offset = ops[tag].offset;
        request.store_data = ops[tag].data;
    endtask

    // The pushed access with immediate settled: an immediate completion of
    // the head is popped in this iteration.
    task automatic commit_settle();
        logic trapped;
        check(immediate == presented_immediate, "immediate changed when request.valid rose");
        check(!response.valid || !immediate.valid, "response and immediate together");
        if (immediate.valid) begin
            check(int'(immediate.tag) == pushed_tag, "immediate for another tag");
            if (pushed_tag == head && !loop_popped) begin
                immediate_drops += int'(drop != '0);
                take_response(immediate, 1'b1, trapped);
                loop_popped = 1'b1;
                if (commit) begin
                    loop_counted++;
                end
                loop_stop = trapped;
            end
        end
        pushed_tag = -1;
        if (loop_counted == COMMITS) begin
            loop_stop = 1'b1;
        end
    endtask

    // A fence at the head: raise hold, wait for drained, check that the
    // cache holds every committed store, clean, then release. finished is 1
    // when the fence completes.
    task automatic fence_step(output logic finished);
        finished = 1'b0;
        case (fence_phase)
            0: begin
                hold_request = 1'b1;
                fence_phase = 1;
            end

            1: begin
                if (hold && drained) begin
                    for (int b = 0; b < RAM_WINDOW; b++) begin
                        check(cache_ram[b] == ref_ram[b], $sformatf("drained with RAM byte %0d %02x, expected %02x",
                            b, cache_ram[b], ref_ram[b]));
                    end
                    clean_request = 1'b1;
                    fence_phase = 2;
                end
            end

            2: begin
                if (clean_done) begin
                    clean_request = 1'b0;
                    fence_phase = 3;
                end
            end

            default: begin
                hold_request = 1'b0;
                fence_phase = 0;
                finished = 1'b1;
            end
        endcase
    endtask

    // One micro-op per cycle into the in-flight queue; a memory micro-op
    // needs the memory unit free, as gem5's one-slot memory pipeline does.
    task automatic issue();
        op_t op;
        if (pending_ops.size() == 0 || count == MODEL_DEPTH) begin
            return;
        end

        op = pending_ops[0];
        if ((op.kind == OP_LOAD || op.kind == OP_STORE) && memory_unit >= 0) begin
            return;
        end
        void'(pending_ops.pop_front());
        op.stream = stream_now;
        op.seq = next_seq;
        if (op.wait_seq < 0) begin
            op.wait_seq = -1;
        end
        else begin
            op.wait_seq = next_seq - op.wait_seq;
        end
        next_seq++;
        op.ready_cycle = cycle + op.latency;
        op.front_cycle = cycle + 1;
        op.in_lsq = 1'b0;
        op.result_seen = 1'b0;
        op.owed_seen = 1'b0;
        ops[tail] = op;
        if (op.kind == OP_LOAD || op.kind == OP_STORE) begin
            memory_unit = tail;
        end
        tail = (tail + 1) % MODEL_DEPTH;
        count++;
    endtask

    // A directed micro-op. depends_back is how many micro-ops back the
    // memory micro-op's address producer is, or -1.
    function automatic op_t make_op(input op_kind_t kind, input int label, input word_t address,
        input access_size_t size, input logic load_unsigned, input word_t data, input int latency,
        input int depends_back);
        op_t op;
        int split;
        op.kind = kind;
        op.label = label;
        op.stream = '0;
        op.seq = 0;
        op.wait_seq = longint'(depends_back);
        op.latency = latency;
        op.ready_cycle = 0;
        op.front_cycle = 0;
        op.in_lsq = 1'b0;
        op.size = size;
        op.load_unsigned = load_unsigned;
        split = $urandom_range(16) - 8;
        op.base = address - word_t'(split);
        op.offset = word_t'(split);
        op.data = data;
        op.result_seen = 1'b0;
        op.owed_seen = 1'b0;
        op.result_value = '0;
        op.owed_value = '0;
        return op;
    endfunction

    // Waits until every issued micro-op has left and the LSQ has drained.
    task automatic run_to_drain();
        int start;
        int seen;
        int seen_at;
        start = cycle;
        seen = committed_ops;
        seen_at = cycle;
        // Sampled after the edge, so a store committed in the last cycle is
        // already in the store buffer.
        while (pending_ops.size() != 0 || count != 0 || !drained) begin
            @(posedge clk);
            #2;
            if (committed_ops != seen) begin
                seen = committed_ops;
                seen_at = cycle;
            end
            check(cycle - seen_at < 3000 || count == 0, $sformatf("no commit since %0d: %s", seen_at, queue_state()));
            check(cycle - start < 200000, "micro-ops do not drain");
        end
        // drained_since is recorded at the falling edge.
        @(negedge clk);
        #2;
    endtask

    // Waits until just after the rising edge that starts cycle target.
    task automatic wait_cycle(input int target);
        while (cycle < target) begin
            @(posedge clk);
            #2;
        end
    endtask

    // Resets the DUT and the models, drops every queued micro-op and record,
    // and starts the watchdog's budget of limit cycles. All fixtures share one
    // random generator, so it is seeded only at time zero.
    task automatic start_case(input int limit);
        if (cycle == 0) begin
            void'($urandom(32'd1000 + 32'(TRIAL)));
        end
        model_on = 1'b0;
        n_rst = 1'b0;
        hold_request = 1'b0;
        clean_request = 1'b0;
        halt_request = 1'b0;
        loads_under_hold = 0;
        miss_percent = 0;
        miss_delay = 1;
        write_hold = 1'b0;
        slow_write_address = '0;
        slow_write_cycles = 0;
        slow_read_address = '0;
        slow_read_cycles = 0;
        cache_reports_wanted = 0;
        reports_after_fault = 0;
        cache_reports_made = 0;
        cache_reports_seen = 0;
        head = 0;
        tail = 0;
        count = 0;
        memory_unit = -1;
        next_seq = 1;
        stream_now = '0;
        fence_phase = 0;
        pending_ops.delete();
        device_log.delete();
        expected_writes.delete();
        lost_expected.delete();
        first_write_at.delete();
        first_read_at.delete();
        push_at.delete();
        commit_at.delete();
        discard_at.delete();
        result_at.delete();
        immediate_at.delete();
        value_at.delete();
        for (int b = 0; b < RAM_WINDOW; b++) begin
            ref_ram[b] = 8'($urandom);
            cache_ram[b] = ref_ram[b];
        end
        for (int b = 0; b < 16; b++) begin
            ref_device[b] = 8'($urandom);
            device_regs[b] = ref_device[b];
        end
        repeat (2) @(posedge clk);
        #2;
        n_rst = 1'b1;
        @(posedge clk);
        #2;
        case_start = cycle;
        case_limit = limit;
        last_progress_cycle = cycle;
        model_on = 1'b1;
    endtask

    // Watchdog: a case that exceeds its cycle budget, or outstanding work
    // without a push, a retirement or a completed cache access for
    // PROGRESS_LIMIT cycles, fails with the queue state.
    localparam int PROGRESS_LIMIT = 2000;

    function automatic string queue_state();
        string lsq_state;
        string model_state;
        lsq_state = $sformatf("requests %0d transfers %0d buffer %0d port %0d response %0d request_ready %0d",
            $countones(dut.request_valid), $countones(dut.transfer_valid), $countones(dut.buffer_valid),
            dut.port.valid, response.valid, request_ready);
        lsq_state = {lsq_state, $sformatf(" tag %0d drained %0d idle %0d hold %0d clean %0d", response.tag, drained,
            idle, hold, clean)};
        model_state = $sformatf("model: %0d in flight, head %0d kind %0d in_lsq %0d stream %0d/%0d", count, head,
            ops[head].kind, ops[head].in_lsq, ops[head].stream, stream_now);
        model_state = {model_state, $sformatf(", memory unit %0d, %0d waiting, fence phase %0d", memory_unit,
            pending_ops.size(), fence_phase)};
        return {lsq_state, "; ", model_state};
    endfunction

    always @(posedge clk) begin : watchdog
        logic outstanding;
        outstanding = pending_ops.size() != 0 || count != 0 || !drained;
        if (n_rst && model_on && !done) begin
            if (outstanding && cycle - last_progress_cycle > PROGRESS_LIMIT) begin
                check(1'b0, $sformatf("no progress for %0d cycles: %s", PROGRESS_LIMIT, queue_state()));
            end

            if (cycle - case_start > case_limit) begin
                check(1'b0, $sformatf("case exceeds %0d cycles: %s", case_limit, queue_state()));
            end
        end
    end

    // Final checks after a case drains.
    task automatic check_memory();
        for (int b = 0; b < RAM_WINDOW; b++) begin
            check(cache_ram[b] == ref_ram[b], $sformatf("RAM byte %0d %02x, expected %02x", b,
                cache_ram[b], ref_ram[b]));
        end
        for (int b = 0; b < 16; b++) begin
            check(device_regs[b] == ref_device[b], $sformatf("device byte %0d %02x, expected %02x",
                b, device_regs[b], ref_device[b]));
        end
        check(device_log.size() == 0, "device access performed but never committed");
        check(expected_writes.size() == 0, "committed store never written");
        check(lost_expected.size() == 0, "lost store never reported");
        check(cache_reports_seen == cache_reports_made, $sformatf("%0d of the cache's %0d loss reports passed",
            cache_reports_seen, cache_reports_made));
        check(idle, "idle low after draining");
    endtask

    task automatic end_case();
        $display("lsq_tb trial %0d %s (REQUESTS=%0d TRANSFERS=%0d BUFFER_SLOTS=%0d FORWARD_LAT=%0d COMMITS=%0d):",
            TRIAL, {CASE, DEFERS ? " deferring" : ""}, REQUESTS, TRANSFERS, BUFFER_SLOTS, FORWARD_LAT, COMMITS);
        $display("    %0d committed, %0d discarded, %0d results, %0d owed waits", committed_ops, discarded_ops, results_seen,
            owed_waits);
        done = 1'b1;
    endtask

    // Ends a directed case.
    task automatic finish_case();
        check_memory();
        end_case();
    endtask

    if (CASE == "timing") begin : timing
        `include "lsq_tb_timing.svh"
    end
    else if (CASE == "drain") begin : drain
        `include "lsq_tb_drain.svh"
    end
    else if (CASE == "loss") begin : loss
        `include "lsq_tb_loss.svh"
    end
    else if (CASE == "device") begin : device
        `include "lsq_tb_device.svh"
    end
    else if (CASE == "squash") begin : squash
        `include "lsq_tb_squash.svh"
    end
    else if (CASE == "pair") begin : pair
        `include "lsq_tb_pair.svh"
    end
    else if (CASE == "defer") begin : defer
        `include "lsq_tb_defer.svh"
    end
    else if (CASE == "reset") begin : reset
        `include "lsq_tb_reset.svh"
    end
    else if (CASE == "random") begin : random
        `include "lsq_tb_random.svh"
    end
    else begin : unknown_case
        $error("lsq_tb_fixture: no case file for CASE=%s", CASE);
    end
endmodule
