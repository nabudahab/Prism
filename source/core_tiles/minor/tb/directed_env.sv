`ifndef DIRECTED_ENV_SV
`define DIRECTED_ENV_SV
`include "coherent_bus_if.vh"
`include "tile_selection.vh"
`include "cache_fabric_if.vh"
`include "datapath_report_if.vh"
`include "icache_if.vh"
`include "dcache_if.vh"

// Fixture for the Minor directed cases, one instance per case. CASE names the
// case file it includes: core_tile_tb_<case>.svh runs with USE_TILE = 1, the
// selected core_tile and its caches behind fabric beats; datapath_tb_<case>.svh
// runs with USE_TILE = 0, the datapath alone on icache_if and dcache_if port
// models. Memory is a 4 KiB RAM at RAM_BASE and a 64-word device region at
// DEVICE_BASE, outside installed RAM. A case writes image and device_initial,
// sets the timing and interrupt inputs and calls run(); run resets the DUT,
// waits for the terminal WFI and its cleanup, then checks the run. start()
// and wait_until(limit) run the image to a cycle instead, so that the next
// run() resets the DUT with instructions in flight. The case calls finish()
// when it passes, which stops the clock and sets done.
//
// Timing with USE_TILE = 1: every fabric beat waits instruction_latency or
// data_latency cycles. With USE_TILE = 0 the ports act as caches that miss on
// every lookup and access:
// - A lookup is answered instruction_latency cycles after it starts a refill
//   (0: in its first cycle), with access_fault when its 8-byte beat lies in
//   [fetch_fault_base, fetch_fault_limit). One refill is outstanding: when the
//   lookup address changes first, the old refill drains before the new
//   lookup starts its own, and its data answers only its own beat.
// - An access completes data_latency cycles after it is enabled, with
//   access_fault when its address lies in [data_fault_base, data_fault_limit);
//   a store writes on its hit edge. probe_accept is ignored.
// - The first lookup of fetch_hold_address's beat and the first access to
//   data_hold_address's word wait fetch_hold_cycles / data_hold_cycles
//   instead (a held miss).
// - clean_done and invalidate_done answer data_latency cycles after their
//   request; dcache.flushed rises flush_delay cycles after halt. flushed is
//   dcache.flushed with no lookup enabled, as core_tile composes it.
//
// Interrupt sources: external_irq, soft_irq and timer_irq rise irq_cycle,
// soft_cycle and timer_cycle cycles after reset release; timer_irq also rises
// wake_delay cycles after a WFI retires without halting (each never when
// negative). A device write to ACK_EXTERNAL, ACK_TIMER or ACK_SOFT lowers that
// source on its completion edge.
//
// Checks on every retirement record, from the record stream alone:
// - no field is unknown, orders are contiguous and each record's pc is the
//   previous pc_after, so a trap's mepc is the next unexecuted instruction;
// - an interrupt is entered only with mstatus.MIE set and its mie bit set,
//   and every trap enters mtvec;
// - reads of mstatus, mie, mtvec, mepc, mcause, minstret(h) and instret(h)
//   return the value a sequential model derives from the older records:
//   minstret counts every retired instruction except a write to minstret(h),
//   which replaces its half of the counter as it stands after the older ones.
// Checks at the datapath ports (USE_TILE = 0), each a hart obligation of
// dcache_if.vh or icache_if.vh unless noted:
// - one access enable at a time, naturally aligned, with its enable, address,
//   size and store data held through the edge that completes it;
// - a newly enabled access uses the address and size of the probe that took
//   effect on the edge before it (the probed cache reads its arrays there);
// - no access enable or probe while clean or halt is high; clean and
//   invalidate are held until their done and then low for an edge; halt stays
//   high once raised;
// - lookup addresses are word-aligned;
// - when halt rises, every retired RAM store has completed, since the
//   terminal scan writes back only completed stores;
// - once halt is high and no lookup is enabled, no lookup starts again
//   (core_tile.sv composes flushed from that).
// At the end of a run: the device accesses performed are, in order, exactly
// the retired device loads and stores (each access once, and none without a
// retirement); with USE_TILE = 0 the RAM stores completed at the data port
// are, in order, exactly the retired RAM stores (lsq retires a RAM store
// before its access and sends stores in program order), and only those that
// complete with hit write RAM; once flushed rises, halted and flushed stay
// high and no request starts.
module directed_env #(
    parameter string CASE = "", // the case file this instance runs
    parameter bit USE_TILE = 1
);
    import datapath_report_pkg::*;

    localparam logic [31:0] RAM_BASE = 32'h8000_0000;
    localparam int RAM_WORDS = 1024;
    localparam logic [31:0] DEVICE_BASE = 32'h4000_0000;
    localparam int DEVICE_WORDS = 64;
    localparam logic [31:0] ACK_SOFT = DEVICE_BASE + 32'hf4;
    localparam logic [31:0] ACK_TIMER = DEVICE_BASE + 32'hf8;
    localparam logic [31:0] ACK_EXTERNAL = DEVICE_BASE + 32'hfc;
    localparam logic [31:0] MIE_MSIE = 32'h8;
    localparam logic [31:0] MIE_MTIE = 32'h80;
    localparam logic [31:0] MIE_MEIE = 32'h800;
    localparam int QUIET_CYCLES = 40; // cycles watched after flushed rises

    // Case inputs.
    logic [31:0] image [RAM_WORDS];
    logic [31:0] device_initial [DEVICE_WORDS];
    int instruction_latency = 3;
    int data_latency = 3;
    int irq_cycle = -1;
    int soft_cycle = -1;
    int timer_cycle = -1;
    int wake_delay = -1;
    int max_cycles = 20000;
    // Port model inputs, used with USE_TILE = 0.
    logic [31:0] fetch_fault_base = 0;
    logic [31:0] fetch_fault_limit = 0;
    logic [31:0] data_fault_base = 0;
    logic [31:0] data_fault_limit = 0;
    logic [31:0] fetch_hold_address = 0;
    int fetch_hold_cycles = 0;
    logic [31:0] watch_pc = 0; // see watch_hits
    logic [31:0] data_hold_address = 0;
    int data_hold_cycles = 0;
    int flush_delay = 0;

    typedef struct packed {
        logic [31:0] address;
        logic fault; // completed with access_fault
        int cycle;
    } load_t;

    // Results of the last run.
    logic [31:0] memory [RAM_WORDS];
    logic [31:0] device [DEVICE_WORDS];
    int cycle = 0; // rising edges since reset release
    int retired = 0; // non-trap records
    int interrupts = 0; // interrupt trap records
    int exceptions = 0; // synchronous trap records
    int pairs = 0; // cycles with two or more records
    int device_accesses = 0;
    logic [31:0] last_mepc = 0;
    retirement_t records [$];
    int record_cycle [$];
    int record_lane [$];
    // Port model results, with USE_TILE = 0.
    int abandoned_lookups = 0; // lookups left by an address change or a drop before their answer
    int fetch_faults = 0; // lookups answered with access_fault
    int data_faults = 0; // accesses completed with access_fault
    int lost_stores = 0; // RAM stores completed with access_fault
    int watch_hits = 0; // records of watch_pc published while a refill is outstanding
    int halt_cycle = -1; // cycle in which dcache.halt rose
    bit fetch_hold_served = 1'b0; // the held lookup has started its refill
    bit data_hold_served = 1'b0; // the held access has completed
    load_t port_loads [$]; // completed RAM loads, speculative ones included
    logic load_waiting; // a RAM load is enabled and unanswered

    logic clk = 0;
    logic n_rst = 0;
    logic soft_irq = 0;
    logic timer_irq = 0;
    logic external_irq = 0;
    bit stopped = 1'b0;

    datapath_report_if #(.LANES(`PRISM_RETIREMENT_LANES)) report();
    logic halted;
    logic flushed;
    logic quiet; // no fetch or data request is presented
    logic refill_outstanding; // the port model has an unanswered refill
    logic acknowledge_soft; // a device write to that address completes on this edge
    logic acknowledge_timer;
    logic acknowledge_external;

    always #5 begin
        if (!stopped) begin
            clk = !clk;
        end
    end

    function automatic bit in_ram(input logic [31:0] address);
        return address >= RAM_BASE && address < RAM_BASE + 4 * RAM_WORDS;
    endfunction

    function automatic bit in_device(input logic [31:0] address);
        return address >= DEVICE_BASE && address < DEVICE_BASE + 4 * DEVICE_WORDS;
    endfunction

    // Device accesses in completion order: reads by 8-byte beat address,
    // writes by the address and value of their written word.
    typedef struct packed {
        logic write;
        logic [31:0] address;
        logic [31:0] value;
    } access_t;

    function automatic access_t access(input logic write, input logic [31:0] address, input logic [31:0] value);
        access_t made;
        made.write = write;
        made.address = address;
        made.value = value;
        return made;
    endfunction

    // RAM stores by word address, byte mask and value positioned in the word,
    // as retirement records carry them.
    typedef struct packed {
        logic [31:0] address;
        logic [3:0] mask;
        logic [31:0] value;
    } store_t;

    function automatic store_t store(input logic [31:0] address, input logic [3:0] mask, input logic [31:0] value);
        store_t made;
        made.address = address;
        made.mask = mask;
        made.value = value;
        return made;
    endfunction

    function automatic load_t load(input logic [31:0] address, input logic fault, input int at);
        load_t entry;
        entry.address = address;
        entry.fault = fault;
        entry.cycle = at;
        return entry;
    endfunction

    access_t performed [$];
    access_t expected [$];
    store_t performed_stores [$]; // RAM stores completed with hit or access_fault
    store_t retired_stores [$];
    int wfi_cycle = -1; // cycle of the last WFI retired without halting
    int wfi_records = 0; // records published up to and including that WFI
    bit quiet_watch = 1'b0; // flushed has risen since reset

    task automatic port_fail(input string what);
        $fatal(1, "directed_env %s: %s at cycle %0d", CASE, what, cycle);
    endtask

    if (USE_TILE) begin : fabric
        cache_fabric_if bus();
        coherent_bus_if coherent();

        assign coherent.shared = 1'b0;
        assign coherent.upgrade_wait = 1'b0;
        assign coherent.lock_wait = 1'b0;
        assign coherent.snoop_command = coherence_pkg::SNOOP_NONE;
        assign coherent.snoop_address = '0;

        core_tile #(.RESET_PC(RAM_BASE)) DUT (
            .clk(clk),
            .n_rst(n_rst),
            .cache_bus(bus),
            .coherent(coherent),
            .report(report),
            .halted(halted),
            .flushed(flushed),
            .soft_irq(soft_irq),
            .timer_irq(timer_irq),
            .external_irq(external_irq)
        );

        // Fabric beats: 8 bytes at an 8-byte-aligned address; mask lane l is byte l.
        int instruction_age = 0;
        int data_age = 0;
        wire instruction_done = bus.instruction_read && instruction_age >= instruction_latency;
        wire data_active = bus.data_read || bus.data_write;
        wire data_done = data_active && data_age >= data_latency;
        wire [31:0] instruction_word = (bus.instruction_address - RAM_BASE) >> 2;
        wire [31:0] ram_word = (bus.data_address - RAM_BASE) >> 2;
        wire [31:0] device_word = (bus.data_address - DEVICE_BASE) >> 2;
        wire [31:0] device_write_word = written_word(bus.data_address, bus.data_mask);
        wire device_write = data_done && bus.data_write && in_device(bus.data_address);

        assign bus.instruction_wait = !instruction_done;
        assign bus.instruction_error = 1'b0;
        assign bus.instruction_data = {memory[(instruction_word + 1) % RAM_WORDS], memory[instruction_word % RAM_WORDS]};
        assign bus.data_wait = !data_done;
        assign bus.data_error = 1'b0;
        assign bus.data_read_data = in_device(bus.data_address) ?
            {device[(device_word + 1) % DEVICE_WORDS], device[device_word % DEVICE_WORDS]} :
            {memory[(ram_word + 1) % RAM_WORDS], memory[ram_word % RAM_WORDS]};
        assign quiet = !bus.instruction_read && !data_active;
        assign refill_outstanding = bus.instruction_read;
        assign load_waiting = bus.data_read && !data_done && in_ram(bus.data_address);
        assign acknowledge_soft = device_write && device_write_word == ACK_SOFT;
        assign acknowledge_timer = device_write && device_write_word == ACK_TIMER;
        assign acknowledge_external = device_write && device_write_word == ACK_EXTERNAL;

        always @(posedge clk) begin
            if (n_rst) begin
                if (bus.instruction_read && !in_ram(bus.instruction_address)) begin
                    port_fail($sformatf("fetch outside RAM at %08x", bus.instruction_address));
                end

                if (data_active && !in_ram(bus.data_address) && !in_device(bus.data_address)) begin
                    port_fail($sformatf("data access outside RAM and device at %08x", bus.data_address));
                end

                if (!bus.instruction_read || instruction_done) begin
                    instruction_age <= 0;
                end
                else begin
                    instruction_age <= instruction_age + 1;
                end

                if (!data_active || data_done) begin
                    data_age <= 0;
                end
                else begin
                    data_age <= data_age + 1;
                end

                if (data_done && in_device(bus.data_address)) begin
                    device_accesses++;
                    if (bus.data_read) begin
                        performed.push_back(access(1'b0, bus.data_address & ~32'h7, 32'h0));
                    end
                    else begin
                        for (int lane = 0; lane < 8; lane++) begin
                            if (bus.data_mask[lane]) begin
                                device[device_word + lane / 4][8*(lane % 4) +: 8] <= bus.data_write_data[8*lane +: 8];
                            end
                        end
                        performed.push_back(access(1'b1, device_write_word,
                            bus.data_mask[3:0] != 0 ? bus.data_write_data[31:0] : bus.data_write_data[63:32]));
                    end
                end
                else if (data_done && bus.data_write) begin
                    for (int lane = 0; lane < 8; lane++) begin
                        if (bus.data_mask[lane]) begin
                            memory[ram_word + lane / 4][8*(lane % 4) +: 8] <= bus.data_write_data[8*lane +: 8];
                        end
                    end
                end
            end
        end
    end
    else begin : ports
        icache_if fetch();
        dcache_if data();

        datapath #(.RESET_PC(RAM_BASE)) DUT (
            .clk(clk),
            .n_rst(n_rst),
            .icache(fetch),
            .dcache(data),
            .report(report),
            .soft_irq(soft_irq),
            .timer_irq(timer_irq),
            .external_irq(external_irq)
        );

        assign halted = data.halt;
        assign flushed = data.flushed && !fetch.read_enable;

        // Instruction port: one refill outstanding at a time.
        logic [31:0] lookup_beat;
        logic lookup_fault;
        logic lookup_answer;
        int lookup_delay; // edges a refill started by this lookup takes
        logic refill_valid;
        logic [31:0] refill_beat;
        int refill_left; // edges until refill_beat's data arrives
        bit refill_abandoned; // the lookup that started the refill has gone
        bit fetch_stopped; // halt was high with no lookup enabled

        assign lookup_beat = fetch.address & ~32'h7;
        assign lookup_fault = lookup_beat >= fetch_fault_base && lookup_beat < fetch_fault_limit;
        always_comb begin
            lookup_delay = instruction_latency;
            if (!fetch_hold_served && fetch_hold_cycles > 0 && lookup_beat == (fetch_hold_address & ~32'h7)) begin
                lookup_delay = fetch_hold_cycles;
            end
        end

        // A lookup is answered by its arrived refill, or at once when it would
        // start a refill that takes no time. Invalidation suppresses lookups.
        assign lookup_answer = fetch.read_enable && !fetch.invalidate &&
            (refill_valid ? refill_beat == lookup_beat && refill_left == 0 : lookup_delay == 0);
        assign fetch.hit = lookup_answer && !lookup_fault;
        assign fetch.access_fault = lookup_answer && lookup_fault;
        assign fetch.read_beat = {memory[((lookup_beat - RAM_BASE) >> 2) % RAM_WORDS + 1],
            memory[((lookup_beat - RAM_BASE) >> 2) % RAM_WORDS]};
        assign fetch.read_data = fetch.address[2] ? fetch.read_beat[63:32] : fetch.read_beat[31:0];

        // Data port: the held access waits data_delay edges.
        logic data_active;
        int data_age; // edges the enabled access has waited
        int data_delay;
        logic data_answer;
        logic data_fault;
        logic [31:0] data_word;
        logic [31:0] data_shifted; // the addressed bytes at bit 0
        logic [1:0] data_offset;
        logic [3:0] data_mask; // bytes of the addressed word
        logic [31:0] data_value; // store data positioned in the word

        assign data_active = data.read_enable || data.write_enable;
        always_comb begin
            data_delay = data_latency;
            if (!data_hold_served && data_hold_cycles > 0 && (data.address & ~32'h3) == (data_hold_address & ~32'h3)) begin
                data_delay = data_hold_cycles;
            end
        end

        assign data_answer = data_active && data_age >= data_delay;
        assign data_fault = data.address >= data_fault_base && data.address < data_fault_limit;
        assign data_offset = data.address[1:0];
        assign data_word = in_device(data.address) ? device[((data.address - DEVICE_BASE) >> 2) % DEVICE_WORDS] :
            memory[((data.address - RAM_BASE) >> 2) % RAM_WORDS];
        always_comb begin
            case (data.size)
                core_memory_pkg::ACCESS_BYTE: begin
                    data_mask = 4'b0001 << data_offset;
                end

                core_memory_pkg::ACCESS_HALF: begin
                    data_mask = 4'b0011 << data_offset;
                end

                default: begin
                    data_mask = 4'b1111;
                end
            endcase

            data_value = data.write_data << (8 * data_offset);
            for (int lane = 0; lane < 4; lane++) begin
                if (!data_mask[lane]) begin
                    data_value[8*lane +: 8] = 8'h0;
                end
            end
        end

        assign data.hit = data_answer && !data_fault;
        assign data.access_fault = data_answer && data_fault;
        assign data_shifted = data_word >> (8 * data_offset);
        assign data.read_data = data.size == core_memory_pkg::ACCESS_BYTE ? {24'h0, data_shifted[7:0]} :
            data.size == core_memory_pkg::ACCESS_HALF ? {16'h0, data_shifted[15:0]} : data_word;
        assign data.lock_wait = 1'b0;
        assign data.snooped = 1'b0;
        assign data.snooped_address = '0;
        assign data.writeback_failed = 1'b0;
        assign data.writeback_failed_line = '0;

        // Blocking responses: no miss is deferred and no paired access is answered.
        assign fetch.deferred = 1'b0;
        assign fetch.completion = 1'b0;
        assign fetch.completion_fault = 1'b0;
        assign fetch.completion_beat = '0;
        assign data.deferred = 1'b0;
        assign data.completion = 1'b0;
        assign data.completion_id = '0;
        assign data.completion_fault = 1'b0;
        assign data.completion_data = '0;
        assign data.next_hit = 1'b0;
        assign data.next_deferred = 1'b0;
        assign data.next_read_data = '0;

        // Maintenance.
        int clean_age;
        int invalidate_age;
        int halt_age;
        logic flushed_state;

        assign data.clean_done = data.clean && clean_age >= data_latency;
        assign fetch.invalidate_done = fetch.invalidate && invalidate_age >= data_latency;
        assign data.flushed = flushed_state;

        wire device_write = data.hit && data.write_enable && in_device(data.address);
        assign quiet = !fetch.read_enable && !data_active && !data.probe_accept;
        assign refill_outstanding = refill_valid;
        assign load_waiting = data.read_enable && !data_answer && in_ram(data.address);
        assign acknowledge_soft = device_write && (data.address & ~32'h3) == ACK_SOFT;
        assign acknowledge_timer = device_write && (data.address & ~32'h3) == ACK_TIMER;
        assign acknowledge_external = device_write && (data.address & ~32'h3) == ACK_EXTERNAL;

        always @(posedge clk) begin
            if (!n_rst) begin
                refill_valid <= 1'b0;
                refill_left <= 0;
                refill_abandoned <= 1'b0;
                fetch_hold_served <= 1'b0;
                data_age <= 0;
                data_hold_served <= 1'b0;
                clean_age <= 0;
                invalidate_age <= 0;
                halt_age <= 0;
                flushed_state <= 1'b0;
            end
            else begin
                if (fetch.read_enable && !in_ram(fetch.address)) begin
                    port_fail($sformatf("fetch outside RAM at %08x", fetch.address));
                end

                if (data_active && !in_ram(data.address) && !in_device(data.address)) begin
                    port_fail($sformatf("data access outside RAM and device at %08x", data.address));
                end

                // A refill that has arrived is consumed by its lookup or, for
                // a lookup that has moved on, drained.
                if (refill_valid) begin
                    if (!refill_abandoned && !lookup_answer && (!fetch.read_enable || lookup_beat != refill_beat)) begin
                        refill_abandoned <= 1'b1;
                        abandoned_lookups++;
                    end

                    if (refill_left > 0) begin
                        refill_left <= refill_left - 1;
                    end
                    else begin
                        refill_valid <= 1'b0;
                    end
                end
                else if (fetch.read_enable && !fetch.invalidate && lookup_delay > 0) begin
                    refill_valid <= 1'b1;
                    refill_beat <= lookup_beat;
                    refill_left <= lookup_delay - 1;
                    refill_abandoned <= 1'b0;
                    if (lookup_delay == fetch_hold_cycles && lookup_beat == (fetch_hold_address & ~32'h7)) begin
                        fetch_hold_served <= 1'b1;
                    end
                end

                if (fetch.access_fault) begin
                    fetch_faults++;
                end

                if (!data_active || data_answer) begin
                    data_age <= 0;
                end
                else begin
                    data_age <= data_age + 1;
                end

                if (data_answer && data_delay == data_hold_cycles &&
                        (data.address & ~32'h3) == (data_hold_address & ~32'h3)) begin
                    data_hold_served <= 1'b1;
                end

                if (data.access_fault) begin
                    data_faults++;
                end

                if (data_answer && data.read_enable && in_ram(data.address)) begin
                    port_loads.push_back(load(data.address, data_fault, cycle));
                end

                if (data.access_fault && data.write_enable && in_ram(data.address)) begin
                    lost_stores++;
                    performed_stores.push_back(store(data.address & ~32'h3, data_mask, data_value));
                end

                if (data.hit && in_device(data.address)) begin
                    device_accesses++;
                    if (data.read_enable) begin
                        performed.push_back(access(1'b0, data.address & ~32'h7, 32'h0));
                    end
                    else begin
                        for (int lane = 0; lane < 4; lane++) begin
                            if (data_mask[lane]) begin
                                device[((data.address - DEVICE_BASE) >> 2) % DEVICE_WORDS][8*lane +: 8] <=
                                    data_value[8*lane +: 8];
                            end
                        end
                        performed.push_back(access(1'b1, data.address & ~32'h3, data_value));
                    end
                end
                else if (data.hit && data.write_enable) begin
                    for (int lane = 0; lane < 4; lane++) begin
                        if (data_mask[lane]) begin
                            memory[((data.address - RAM_BASE) >> 2) % RAM_WORDS][8*lane +: 8] <= data_value[8*lane +: 8];
                        end
                    end
                    performed_stores.push_back(store(data.address & ~32'h3, data_mask, data_value));
                end

                clean_age <= data.clean ? clean_age + 1 : 0;
                invalidate_age <= fetch.invalidate ? invalidate_age + 1 : 0;
                halt_age <= data.halt ? halt_age + 1 : 0;
                if (data.halt && halt_age >= flush_delay) begin
                    flushed_state <= 1'b1;
                end
            end
        end

        // Hart obligations, checked against the previous cycle's port state.
        logic held; // an access was enabled and not completed at the last edge
        logic held_read;
        logic held_write;
        logic [31:0] held_address;
        core_memory_pkg::access_size_t held_size;
        logic [31:0] held_write_data;
        logic probe_effect; // a probe took effect at the last edge
        logic [31:0] probe_address;
        core_memory_pkg::access_size_t probe_size;
        logic clean_waiting; // clean was high without clean_done at the last edge
        logic clean_ended; // clean_done was high at the last edge
        logic invalidate_waiting;
        logic invalidate_ended;
        logic halt_seen;

        always @(posedge clk) begin
            if (!n_rst) begin
                held <= 1'b0;
                probe_effect <= 1'b0;
                clean_waiting <= 1'b0;
                clean_ended <= 1'b0;
                invalidate_waiting <= 1'b0;
                invalidate_ended <= 1'b0;
                halt_seen <= 1'b0;
                fetch_stopped <= 1'b0;
            end
            else begin
                if (data.read_enable && data.write_enable) begin
                    port_fail("read_enable and write_enable together");
                end

                if (data_active && ((data.size == core_memory_pkg::ACCESS_WORD && data.address[1:0] != 0) ||
                        (data.size == core_memory_pkg::ACCESS_HALF && data.address[0]))) begin
                    port_fail($sformatf("misaligned access to %08x", data.address));
                end

                if (held && (data.read_enable != held_read || data.write_enable != held_write ||
                        data.address != held_address || data.size != held_size ||
                        (held_write && data.write_data != held_write_data))) begin
                    port_fail($sformatf("access to %08x changed before it completed", held_address));
                end

                if (data_active && !held && (!probe_effect || probe_address != data.address || probe_size != data.size)) begin
                    port_fail($sformatf("access to %08x enabled without its probe on the edge before", data.address));
                end

                if ((data.clean || data.halt) && (data_active || data.probe_accept)) begin
                    port_fail("access or probe during clean or halt");
                end

                if (clean_waiting && !data.clean) begin
                    port_fail("clean dropped before clean_done");
                end

                if (clean_ended && data.clean) begin
                    port_fail("clean high in the cycle after clean_done");
                end

                if (invalidate_waiting && !fetch.invalidate) begin
                    port_fail("invalidate dropped before invalidate_done");
                end

                if (invalidate_ended && fetch.invalidate) begin
                    port_fail("invalidate high in the cycle after invalidate_done");
                end

                if (halt_seen && !data.halt) begin
                    port_fail("halt dropped");
                end

                if (fetch.read_enable && fetch.address[1:0] != 2'b00) begin
                    port_fail($sformatf("lookup address %08x is not word-aligned", fetch.address));
                end

                if (data.halt && !halt_seen) begin
                    halt_cycle = cycle;
                    if (performed_stores.size() != retired_stores.size()) begin
                        port_fail($sformatf("halt with %0d retired RAM stores, %0d completed", retired_stores.size(),
                            performed_stores.size()));
                    end
                end

                if (fetch_stopped && fetch.read_enable) begin
                    port_fail("a lookup after halt with lookups stopped");
                end

                if (data.halt && !fetch.read_enable) begin
                    fetch_stopped <= 1'b1;
                end

                held <= data_active && !data_answer;
                held_read <= data.read_enable;
                held_write <= data.write_enable;
                held_address <= data.address;
                held_size <= data.size;
                held_write_data <= data.write_data;
                probe_effect <= data.probe_accept && (!data_active || data.hit);
                probe_address <= data.probe_address;
                probe_size <= data.probe_size;
                clean_waiting <= data.clean && !data.clean_done;
                clean_ended <= data.clean_done;
                invalidate_waiting <= fetch.invalidate && !fetch.invalidate_done;
                invalidate_ended <= fetch.invalidate_done;
                halt_seen <= data.halt;
            end
        end
    end

    always @(posedge clk) begin
        if (n_rst) begin
            cycle <= cycle + 1;
            if (acknowledge_external) begin
                external_irq <= 1'b0;
            end

            if (acknowledge_timer) begin
                timer_irq <= 1'b0;
            end

            if (acknowledge_soft) begin
                soft_irq <= 1'b0;
            end

            if (cycle + 1 == irq_cycle) begin
                external_irq <= 1'b1;
            end

            if (cycle + 1 == soft_cycle) begin
                soft_irq <= 1'b1;
            end

            if (cycle + 1 == timer_cycle) begin
                timer_irq <= 1'b1;
            end

            // A core asleep since its WFI has performed every retired device store.
            if (wake_delay >= 0 && wfi_cycle >= 0 && cycle + 1 == wfi_cycle + wake_delay) begin
                timer_irq <= 1'b1;
                if (records.size() == wfi_records && performed.size() != expected.size()) begin
                    port_fail($sformatf("%0d retired device accesses, %0d performed %0d cycles into a WFI sleep",
                        expected.size(), performed.size(), wake_delay));
                end
            end

            if (flushed) begin
                quiet_watch = 1'b1;
            end

            if (quiet_watch && !(halted && flushed && quiet)) begin
                port_fail($sformatf("after flushed rose, halted=%b flushed=%b quiet=%b", halted, flushed, quiet));
            end
        end
    end

    // Address of the 32-bit word a device store writes: the beat address plus
    // the lowest masked byte lane, rounded down to a word.
    function automatic logic [31:0] written_word(input logic [31:0] beat, input logic [7:0] mask);
        logic [31:0] address;
        address = beat & ~32'h7;
        if (mask[3:0] == 0) begin
            address = address + 4;
        end
        return address;
    endfunction

    // Sequential model of the state the checks read.
    logic [31:0] registers [32];
    logic [63:0] model_instret;
    logic model_mie_bit; // mstatus.MIE
    logic model_mpie;
    logic [31:0] model_mie;
    logic [31:0] model_mepc;
    logic [31:0] model_mcause;
    logic [31:0] model_mtvec;
    logic [63:0] next_order;
    logic [31:0] next_pc;
    bit saw_halt;

    task automatic fail(input string what, input retirement_t entry);
        $fatal(1, "directed_env %s: %s (order %0d pc %08x instruction %08x cycle %0d)", CASE, what, entry.order,
            entry.pc, entry.instruction, cycle);
    endtask

    task automatic check(input retirement_t entry);
        logic [6:0] opcode;
        logic [2:0] funct3;
        logic [11:0] csr;
        logic [4:0] source;
        logic [31:0] operand;
        logic [31:0] old_value;
        logic [31:0] new_value;
        bit csr_instruction;
        bit writes;
        opcode = entry.instruction[6:0];
        funct3 = entry.instruction[14:12];
        csr = entry.instruction[31:20];
        source = entry.instruction[19:15];
        if ($isunknown(entry)) begin
            fail("unknown record field", entry);
        end

        if (entry.order != next_order) begin
            fail($sformatf("order, expected %0d", next_order), entry);
        end

        if (entry.pc != next_pc) begin
            fail($sformatf("pc does not continue from pc_after %08x", next_pc), entry);
        end

        if (saw_halt) begin
            fail("a record after the terminal record", entry);
        end

        next_order++;
        next_pc = entry.pc_after;
        saw_halt = entry.halt;
        if (entry.trap) begin
            if (entry.cause[31]) begin
                if (!model_mie_bit || !model_mie[entry.cause[4:0]]) begin
                    fail($sformatf("interrupt %0d entered with mstatus.MIE=%b mie=%03x", entry.cause[4:0],
                        model_mie_bit, model_mie), entry);
                end
                interrupts++;
            end
            else begin
                exceptions++;
            end

            if (entry.pc_after != model_mtvec) begin
                fail($sformatf("trap target %08x, mtvec %08x", entry.pc_after, model_mtvec), entry);
            end
            model_mpie = model_mie_bit;
            model_mie_bit = 1'b0;
            model_mepc = entry.pc;
            model_mcause = entry.cause;
            last_mepc = entry.pc;
            return;
        end

        retired++;
        if (entry.memory_completed && in_device(entry.memory_address)) begin
            if (entry.write_mask != 0) begin
                expected.push_back(access(1'b1, entry.memory_address & ~32'h3, entry.write_value));
            end
            else begin
                expected.push_back(access(1'b0, entry.memory_address & ~32'h7, 32'h0));
            end
        end

        if (entry.memory_completed && entry.write_mask != 0 && in_ram(entry.memory_address)) begin
            retired_stores.push_back(store(entry.memory_address & ~32'h3, entry.write_mask, entry.write_value));
        end

        csr_instruction = opcode == 7'h73 && funct3 != 3'd0;
        writes = 1'b0;
        if (csr_instruction) begin
            operand = funct3[2] ? 32'(source) : registers[source];
            case (csr)
                12'h300: begin
                    old_value = (32'(model_mpie) << 7) | (32'(model_mie_bit) << 3);
                end

                12'h304: begin
                    old_value = model_mie;
                end

                12'h305: begin
                    old_value = model_mtvec;
                end

                12'h341: begin
                    old_value = model_mepc;
                end

                12'h342: begin
                    old_value = model_mcause;
                end

                12'hb02, 12'hc02: begin
                    old_value = model_instret[31:0];
                end

                12'hb82, 12'hc82: begin
                    old_value = model_instret[63:32];
                end

                default: begin
                    old_value = entry.rd_value;
                end
            endcase

            // mstatus is compared on MIE and MPIE, mie on the standard bits.
            if (entry.rd_write && csr == 12'h300 && (entry.rd_value & 32'h88) != old_value) begin
                fail($sformatf("mstatus read %08x, model MIE=%b MPIE=%b", entry.rd_value, model_mie_bit, model_mpie),
                    entry);
            end
            else if (entry.rd_write && csr == 12'h304 && (entry.rd_value & 32'h888) != old_value) begin
                fail($sformatf("mie read %08x, model %08x", entry.rd_value, old_value), entry);
            end
            else if (entry.rd_write && csr != 12'h300 && csr != 12'h304 && entry.rd_value != old_value) begin
                fail($sformatf("CSR %03x read %08x, model %08x", csr, entry.rd_value, old_value), entry);
            end

            writes = funct3[1:0] == 2'b01 || source != 0;
            case (funct3[1:0])
                2'b01: begin
                    new_value = operand;
                end

                2'b10: begin
                    new_value = old_value | operand;
                end

                default: begin
                    new_value = old_value & ~operand;
                end
            endcase
        end

        if (entry.rd_write) begin
            registers[entry.rd] = entry.rd_value;
        end

        // A counter write replaces one half of the count of the older records
        // and suppresses only its own increment.
        if (!(writes && (csr == 12'hb02 || csr == 12'hb82))) begin
            model_instret++;
        end

        if (writes) begin
            case (csr)
                12'h300: begin
                    model_mie_bit = new_value[3];
                    model_mpie = new_value[7];
                end

                12'h304: begin
                    model_mie = new_value & 32'h888;
                end

                12'h305: begin
                    model_mtvec = new_value & ~32'h3;
                end

                12'h341: begin
                    model_mepc = new_value & ~32'h1;
                end

                12'h342: begin
                    model_mcause = new_value;
                end

                12'hb02: begin
                    model_instret[31:0] = new_value;
                end

                12'hb82: begin
                    model_instret[63:32] = new_value;
                end

                default: begin
                end
            endcase
        end

        if (entry.instruction == 32'h30200073) begin // mret
            model_mie_bit = model_mpie;
            model_mpie = 1'b1;
        end

        if (entry.instruction == 32'h10500073 && !entry.halt) begin // wfi
            wfi_cycle = cycle;
            wfi_records = records.size();
        end
    endtask

    always @(negedge clk) begin
        #2; // falling-edge updates settle
        if (n_rst) begin
            int count;
            count = 0;
            for (int lane = 0; lane < $size(report.retired); lane++) begin
                automatic retirement_t entry = report.retired[lane];
                if (entry.valid) begin
                    count++;
                    records.push_back(entry);
                    record_cycle.push_back(cycle);
                    record_lane.push_back(lane);
                    if (entry.pc == watch_pc && refill_outstanding) begin
                        watch_hits++;
                    end

                    check(entry);
                end
            end

            if (count > 1) begin
                pairs++;
            end
        end
    end

    // Reset the DUT, in whatever state the last run left it, on the case's image
    // and clear the results.
    task automatic start();
        n_rst = 1'b0;
        stopped = 1'b0;
        repeat (2) begin
            @(negedge clk);
        end

        memory = image;
        device = device_initial;
        external_irq = 1'b0;
        timer_irq = 1'b0;
        soft_irq = 1'b0;
        cycle = 0;
        retired = 0;
        interrupts = 0;
        exceptions = 0;
        pairs = 0;
        device_accesses = 0;
        abandoned_lookups = 0;
        fetch_faults = 0;
        data_faults = 0;
        lost_stores = 0;
        watch_hits = 0;
        halt_cycle = -1;
        wfi_cycle = -1;
        wfi_records = 0;
        quiet_watch = 1'b0;
        performed.delete();
        expected.delete();
        performed_stores.delete();
        retired_stores.delete();
        records.delete();
        record_cycle.delete();
        record_lane.delete();
        port_loads.delete();
        registers = '{default: 32'h0};
        model_instret = 0;
        model_mie_bit = 1'b0;
        model_mpie = 1'b0;
        model_mie = 0;
        model_mepc = 0;
        model_mcause = 0;
        model_mtvec = 0;
        next_order = 0;
        next_pc = RAM_BASE;
        saw_halt = 1'b0;
        @(negedge clk);
        n_rst = 1'b1;
    endtask

    task automatic wait_until(input int limit);
        while (cycle < limit) begin
            @(negedge clk);
        end
        #3; // the records of this falling edge are checked
    endtask

    // Run the case's image to the terminal WFI and its cleanup, and check the run.
    task automatic run();
        start();
        while (!(saw_halt && flushed)) begin
            @(negedge clk);
            if (cycle > max_cycles) begin
                $fatal(1, "directed_env %s: no terminal cleanup within %0d cycles (terminal record %b, halted %b)",
                    CASE, max_cycles, saw_halt, halted);
            end
        end

        repeat (QUIET_CYCLES) begin
            @(negedge clk);
        end

        if (performed.size() != expected.size()) begin
            $fatal(1, "directed_env %s: %0d device accesses performed, %0d retired (irq_cycle %0d)", CASE,
                performed.size(), expected.size(), irq_cycle);
        end

        foreach (performed[index]) begin
            if (performed[index] != expected[index]) begin
                $fatal(1, "directed_env %s: device access %0d performed {write %b, %08x, %08x}, retired {write %b, %08x, %08x}",
                    CASE, index, performed[index].write, performed[index].address, performed[index].value,
                    expected[index].write, expected[index].address, expected[index].value);
            end
        end

        if (!USE_TILE) begin
            if (performed_stores.size() != retired_stores.size()) begin
                $fatal(1, "directed_env %s: %0d RAM stores completed, %0d retired", CASE, performed_stores.size(),
                    retired_stores.size());
            end

            foreach (performed_stores[index]) begin
                if (performed_stores[index] != retired_stores[index]) begin
                    $fatal(1, "directed_env %s: RAM store %0d completed {%08x, %b, %08x}, retired {%08x, %b, %08x}",
                        CASE, index, performed_stores[index].address, performed_stores[index].mask,
                        performed_stores[index].value, retired_stores[index].address, retired_stores[index].mask,
                        retired_stores[index].value);
                end
            end
        end
    endtask

    // Fill the code half of image (below RAM_BASE + 0x800) with ADDI x0,x0,0
    // and the data half with zero.
    task automatic clear_image();
        foreach (image[index]) begin
            image[index] = index < RAM_WORDS / 2 ? 32'h00000013 : 32'h0;
        end
    endtask

    bit done = 1'b0; // the case has passed

    task automatic finish();
        n_rst = 1'b0;
        stopped = 1'b1;
        done = 1'b1;
    endtask

    // Each case is a block of this module so that it calls run() and reads
    // the run's results directly.
    if (CASE == "device_interrupt") begin : device_interrupt
        `include "core_tile_tb_device_interrupt.svh"
    end
    else if (CASE == "dual_retirement") begin : dual_retirement
        `include "core_tile_tb_dual_retirement.svh"
    end
    else if (CASE == "interrupt_enable") begin : interrupt_enable
        `include "core_tile_tb_interrupt_enable.svh"
    end
    else if (CASE == "fence") begin : fence
        `include "core_tile_tb_fence.svh"
    end
    else if (CASE == "terminal_fetch") begin : terminal_fetch
        `include "core_tile_tb_terminal_fetch.svh"
    end
    else if (CASE == "latency") begin : latency
        `include "datapath_tb_latency.svh"
    end
    else if (CASE == "fault") begin : fault
        `include "datapath_tb_fault.svh"
    end
    else if (CASE == "redirect") begin : redirect
        `include "datapath_tb_redirect.svh"
    end
    else if (CASE == "halt") begin : halt
        `include "datapath_tb_halt.svh"
    end
    else if (CASE == "interrupt") begin : interrupt
        `include "datapath_tb_interrupt.svh"
    end
endmodule
`endif // DIRECTED_ENV_SV
