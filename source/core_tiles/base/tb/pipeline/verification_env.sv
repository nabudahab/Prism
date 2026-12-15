`include "coherent_bus_if.vh"
`timescale 1ns/1ps
`include "tile_selection.vh"
`ifdef PRISM_HAS_ICACHE
`include "icache_uarch_pkg.vh"
`endif
`ifdef PRISM_HAS_DCACHE
`include "dcache_uarch_pkg.vh"
`endif
`include "memory_map_pkg.vh"
`include "coherence_pkg.vh"
`include "riscv_pkg.vh"
`include "core_uarch_pkg.vh"
`include "datapath_packets_pkg.vh"
`include "datapath_report_pkg.vh"
`include "cache_fabric_if.vh"
`include "datapath_report_if.vh"
`include "dcache_if.vh"
`include "icache_if.vh"

// Datapath/tile program harness with delayed agents and the selected SoC RAM range.
// Checks retirement/WB invariants and post-flush contents; tile mode prints cache metrics.
// The direct data agent grants a line lock one cycle after it rises, raises
// lock_wait again after the locked write (dcache_if.vh) and reports no snoops.
// Tile writes merge selected bytes; the SoC map sets cacheability.
// Run: make sim configs/base.toml BENCH=core_tile_tb.sv PROGRAM=verification/programs/hart_tile/cache_smoke.asm
module verification_env #(
    parameter logic [25:0] EXTENSIONS = core_uarch_pkg::ISA_EXTENSIONS,
    // USE_TILE=0 instantiates the direct datapath; 1 instantiates core_tile/caches.
    // Required plusargs: +IMAGE=<hex> +TRACE=<csv> +DUMP=<hex>.
    // +LATENCY defaults to 2; +MAX_CYCLES to 20000. Tile mode accepts
    // +CACHE_DUMP and +EXPECTED_MEMORY.
    parameter bit USE_TILE = 0
);
`ifdef PRISM_HAS_ICACHE
    import icache_uarch_pkg::*;
`endif
`ifdef PRISM_HAS_DCACHE
    import dcache_uarch_pkg::*;
`endif
    import riscv_pkg::*;
    import core_uarch_pkg::*;
    import datapath_packets_pkg::*;
    import datapath_report_pkg::*;
    import memory_map_pkg::RAM_BASE;
    localparam int WORDS = `PRISM_RAM_BYTES / 4;
    logic clk = 0;
    logic n_rst = 0;
    always #5 clk = !clk;
    logic [31:0] memory [0:WORDS-1];
    logic [31:0] initial_memory [0:WORDS-1];
    logic [31:0] expected_memory [0:WORDS-1];
    icache_if direct_fetch();
    assign direct_fetch.access_fault = 1'b0;
    dcache_if direct_data();
    cache_fabric_if bus();
    coherent_bus_if coherent();
    assign coherent.shared = 1'b0;
    assign coherent.upgrade_wait = 1'b0;
    assign coherent.lock_wait = 1'b0;
    assign coherent.snoop_command = coherence_pkg::SNOOP_NONE;
    assign coherent.snoop_address = '0;
    datapath_report_if tile_report();
    retirement_t observed;
    logic halted;
    logic flushed;
    string image_path,
    trace_path,
    dump_path,
    expected_memory_path,
    cache_path;
    int trace_file;
    int max_cycles = 20000;
    int latency = 2;
    int cycles = 0;
    int i_misses = 0;
    int d_misses = 0;
    int d_hits = 0;
    bit d_pending_miss = 0;
    bit trace_halted = 0;
    bit caches_checked = 0;
    logic [63:0] expected_order = 0;

    // Single-core direct memory agent (no caches, no coherence). Its local
    int direct_age = 0;
    logic [31:0] direct_address = 0;
    logic [1:0] direct_operation = 0;
    wire direct_active = direct_data.read_enable || direct_data.write_enable;
    wire direct_same = direct_address == direct_data.address &&
        direct_operation == {direct_data.write_enable, direct_data.read_enable};
    wire direct_ready = direct_active && direct_same && direct_age >= latency;
    logic direct_lock_granted = 0; // The hart's lock is in effect.
    logic direct_lock_written = 0; // The locked write has completed.
    wire direct_lock_ending = direct_lock_granted && (!direct_data.lock || direct_lock_written);
    // Driven outside the response block below: the hart's enables depend on
    // lock_wait and that block reads them, so one block would form a loop that
    // can call read_access with a stale enable.
    assign direct_data.lock_wait = !direct_lock_granted || direct_lock_written;

    // Tile backend has independent instruction/data 64-bit beat channels.
    int i_age = 0;
    int d_age = 0;
    logic [31:0] i_address = 0;
    logic [31:0] d_address = 0;
    logic [1:0] d_operation = 0;
    wire i_ready = bus.instruction_read && bus.instruction_address == i_address && i_age >= latency;
    wire d_ready = (bus.data_read || bus.data_write) && bus.data_address == d_address &&
        d_operation == {bus.data_write, bus.data_read} && d_age >= latency;

    function automatic int unsigned word_index(input word_t address);
        return (address - RAM_BASE) >> 2;
    endfunction

    function automatic logic [31:0] read_word(input logic [31:0] address);
        if (address[1:0] != 0 || word_index(address) >= WORDS) begin
            $fatal(1, "Unaligned/out-of-range memory access: %08x", address);
        end

        return memory[word_index(address)];
    endfunction

    function automatic int access_bytes(input access_size_t size);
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

    function automatic word_t read_access(input word_t address,
        input access_size_t size);
        word_t result;
        if (word_index(address) >= WORDS || (address % access_bytes(size)) != 0) begin
            $fatal(1, "Misaligned/out-of-range access %08x", address);
        end

        result = memory[word_index(address)] >> (8*address[1:0]);
        case (size)
            ACCESS_BYTE: begin
                return result & 32'hff;
            end

            ACCESS_HALF: begin
                return result & 32'hffff;
            end

            default: begin
                return result;
            end
        endcase
    endfunction

    // A surviving WB packet carries the resolved sequential or branch action.
    task automatic check_wb(input datapath_packets_pkg::pipeline_packet_t wb);
        if (wb.valid) begin
            assert (wb.branch.action inside {CONTINUE, BRANCH})
            else begin
                $fatal(1, "Invalid WB branch action at PC %08x", wb.instruction.pc);
            end
        end
    endtask

    generate
        if (USE_TILE) begin : g_tile
            core_tile #(.RESET_PC(RAM_BASE), .EXTENSIONS(EXTENSIONS)) DUT(.clk(clk), .n_rst(n_rst), .cache_bus(bus), .coherent(coherent),
                .report(tile_report), .halted(halted), .flushed(flushed),
                .soft_irq(1'b0), .timer_irq(1'b0), .external_irq(1'b0));
            assign observed = DUT.core.retired;

`ifdef PRISM_HAS_ICACHE
            // Views of each way's memories that the cache dump can index by a loop variable.
            localparam int ICACHE_BEATS = (1 << IIDX_W) * (ILINE_BYTES / 8);
            logic [31:0] icache_tags [IWAYS][1 << IIDX_W];
            logic [63:0] icache_beats [IWAYS][ICACHE_BEATS]; // Indexed by {set, beat}.
            for (genvar way = 0; way < IWAYS; way++) begin : icache_views
                for (genvar set_idx = 0; set_idx < (1 << IIDX_W); set_idx++) begin : tags
                    assign icache_tags[way][set_idx] = 32'(DUT.instruction_cache.storage[way].tags.storage[set_idx]);
                end

                for (genvar beat = 0; beat < ICACHE_BEATS; beat++) begin : beats
                    assign icache_beats[way][beat] = DUT.instruction_cache.storage[way].lines.storage[beat];
                end
            end
`endif

            always @(negedge clk) begin
                #2;
                if (n_rst) begin
                    if ($test$plusargs("DEBUG_PIPELINE") && cycles < 400) begin
                        $display("PIPE c=%0d pc=%x ihit=%b IF=%x ID=%x MEM=%x WB=%x",
                            cycles, DUT.core.pc, DUT.fetch.hit,
                            DUT.core.ifid_r.instruction.encoding, DUT.core.idex_r.instruction.encoding,
                            DUT.core.exmem_r.instruction.encoding, DUT.core.memwb_r.instruction.encoding);
                    end

                    check_wb(DUT.core.memwb_r);
                    if (trace_halted && halted && flushed && !caches_checked) begin : inspect
                        int file_handle;
                        logic [31:0] address;
                        file_handle = $fopen(cache_path, "w");
                        if (file_handle == 0) begin
                            $fatal(1, "Cannot open cache dump");
                        end

                        $fdisplay(file_handle, "cache,set,way,address,data");
`ifdef PRISM_HAS_DCACHE
                        for (int set_idx = 0; set_idx < NUM_SETS; set_idx++) begin
                            for (int way = 0; way < DWAYS; way++) begin
                                if (dcache_uarch_pkg::frame_valid(DUT.data_cache.cache[set_idx].frames[way])) begin
                                    assert (!dcache_uarch_pkg::frame_modified(DUT.data_cache.cache[set_idx].frames[way]))
                                    else begin
                                        $fatal(1, "Dirty cache line remains after flush");
                                    end

                                    for (int word_idx = 0; word_idx < (1 << DBLK_W); word_idx++) begin
                                        address = (32'(DUT.data_cache.cache[set_idx].frames[way].tag) <<
                                            (DIDX_W + DBLK_W + DBYT_W)) |
                                                (set_idx << (DBLK_W + DBYT_W)) | (word_idx << DBYT_W);
                                        assert (word_index(address) < WORDS)
                                        else begin
                                            $fatal(1, "D-cache tag outside RAM");
                                        end

                                        assert (DUT.data_cache.cache[set_idx].frames[way].data[word_idx] ==
                                            (expected_memory_path != "" ? expected_memory[word_index(address)] : memory[word_index(address)]))
                                        else begin
                                            $fatal(1, "D-cache content differs from Spike at %08x", address);
                                        end

                                        $fdisplay(file_handle, "D,%0d,%0d,%08x,%08x", set_idx, way, address,
                                            DUT.data_cache.cache[set_idx].frames[way].data[word_idx]);
                                    end
                                end
                            end
                        end
`endif
`ifdef PRISM_HAS_ICACHE
                        for (int set_idx = 0; set_idx < (1 << IIDX_W); set_idx++) begin
                            for (int way = 0; way < IWAYS; way++) begin
                                if (DUT.instruction_cache.line_valid[way][set_idx]) begin
                                    for (int word_idx = 0; word_idx < ILINE_BYTES / 4; word_idx++) begin
                                        logic [63:0] beat;
                                        address = (icache_tags[way][set_idx] <<
                                            (IIDX_W + IBYT_W)) | (set_idx << IBYT_W) | (word_idx << 2);
                                        beat = icache_beats[way][address[IIDX_W + IBYT_W - 1:3]];
                                        assert (word_index(address) < WORDS)
                                        else begin
                                            $fatal(1, "I-cache tag outside RAM");
                                        end

                                        assert (beat[32 * address[2] +: 32] == initial_memory[word_index(address)])
                                        else begin
                                            $fatal(1, "I-cache content differs from program image at %08x", address);
                                        end

                                        $fdisplay(file_handle, "I,%0d,%0d,%08x,%08x", set_idx, way, address,
                                            beat[32 * address[2] +: 32]);
                                    end
                                end
                            end
                        end
`endif
                        $fclose(file_handle);
                        caches_checked = 1;
                    end
                end
            end
            always @(posedge clk) begin
                if (n_rst) begin
`ifdef PRISM_HAS_ICACHE
                    if (DUT.instruction_cache.state == 0 &&
                        DUT.fetch.read_enable && !DUT.fetch.hit) begin
                        i_misses++;
                    end

`endif
`ifdef PRISM_HAS_DCACHE
                    if ((DUT.data.read_enable || DUT.data.write_enable) && !halted) begin
                        if (DUT.data.hit) begin
                            if (!d_pending_miss) begin
                                d_hits++;
                            end

                            d_pending_miss = 0;
                        end
                        else if (DUT.data_cache.state == DCACHE_IDLE && !d_pending_miss) begin
                            d_misses++;
                            d_pending_miss = 1;
                        end
                    end
`endif
                end
            end
        end
        else begin : g_datapath
            datapath #(.PC_INIT(RAM_BASE), .EXTENSIONS(EXTENSIONS)) DUT(clk, n_rst, direct_fetch, direct_data, 1'b0, 1'b0, 1'b0);
            assign observed = DUT.retired;
            assign halted = direct_data.halt;
            // Direct memory has no dirty cache; all older stores completed
            // before the terminal instruction. Still acknowledge explicitly.
            assign flushed = direct_data.flushed;
            initial caches_checked = 1;
            always @(negedge clk) begin
                #2;
                if (n_rst) begin
                    check_wb(DUT.memwb_r);
                end
            end
        end
    endgenerate

    always_comb begin
        direct_fetch.hit = n_rst && direct_fetch.read_enable && !direct_fetch.invalidate;
        direct_fetch.invalidate_done = direct_fetch.invalidate;
        direct_data.clean_done = direct_data.clean;
        direct_fetch.read_data = direct_fetch.hit ? read_word(direct_fetch.address) : '0;
        direct_fetch.read_beat = direct_fetch.hit ?
            {read_word((direct_fetch.address & ~32'h7) + 4), read_word(direct_fetch.address & ~32'h7)} : '0;
        direct_data.hit = n_rst && direct_ready;
        direct_data.access_fault = 0;
        direct_data.writeback_failed = 0;
        direct_data.writeback_failed_line = 0;
        direct_data.read_data = direct_active ? read_access(direct_data.address, direct_data.size) : 32'b0;
        direct_data.snooped = 1'b0;
        direct_data.snooped_address = '0;
        direct_data.flushed = direct_data.halt;
        bus.instruction_wait = !i_ready;
        bus.data_wait = !d_ready;
        bus.data_error = 0;
        bus.instruction_error = 0;
        bus.instruction_data = bus.instruction_read ? {read_word(bus.instruction_address + 4), read_word(bus.instruction_address)} : 64'b0;
        bus.data_read_data = bus.data_read ? {read_word(bus.data_address + 4), read_word(bus.data_address)} : 64'b0;
    end

    // Agents retain the address/operation while counting response latency. Direct
    // accesses merge requested bytes; tile writes merge the byte lanes selected
    // by cache_fabric_if.vh.
    always @(posedge clk) begin
        if (!n_rst) begin
            direct_age <= 0;
            i_age <= 0;
            d_age <= 0;
            direct_lock_granted <= 0;
            direct_lock_written <= 0;
        end
        else if (USE_TILE) begin
            if (!bus.instruction_read || bus.instruction_address != i_address) begin
                i_age <= 0;
                i_address <= bus.instruction_address;
            end
            else if (i_age < latency) begin
                i_age <= i_age + 1;
            end

            if (!(bus.data_read || bus.data_write) || bus.data_address != d_address ||
                d_operation != {bus.data_write, bus.data_read}) begin
                d_age <= 0;
                d_address <= bus.data_address;
                d_operation <= {bus.data_write, bus.data_read};
            end
            else if (d_age < latency) begin
                d_age <= d_age + 1;
            end

            if (d_ready && bus.data_write) begin
                if (bus.data_address[2:0] != 0 || word_index(bus.data_address) >= WORDS) begin
                    $fatal(1, "Invalid tile write address %08x", bus.data_address);
                end

                for (int lane = 0; lane < 8; lane++) begin
                    if (bus.data_mask[lane]) begin
                        memory[word_index(bus.data_address) + (lane / 4)][8*(lane % 4) +: 8]
                            <= bus.data_write_data[8*lane +: 8];
                    end
                end
            end
        end
        else begin
            direct_lock_granted <= direct_data.lock && !direct_lock_ending;
            direct_lock_written <= direct_data.lock && direct_lock_granted && !direct_lock_ending &&
                (direct_lock_written || (direct_data.write_enable && direct_ready));
            if (!direct_active || !direct_same) begin
                direct_age <= 0;
                direct_address <= direct_data.address;
                direct_operation <= {direct_data.write_enable, direct_data.read_enable};
            end
            else if (direct_age < latency) begin
                direct_age <= direct_age + 1;
            end

            if (direct_ready) begin
                if (word_index(direct_data.address) >= WORDS) begin
                    $fatal(1, "Invalid datapath address %08x", direct_data.address);
                end

                if (direct_data.write_enable) begin
                    for (int byte_idx = 0; byte_idx < 4; byte_idx++) begin
                        if (byte_idx < access_bytes(direct_data.size)) begin
                            memory[word_index(direct_data.address)][8*(int'(direct_data.address[1:0]) + byte_idx) +: 8]
                            <= direct_data.write_data[8*byte_idx +: 8];
                        end
                    end
                end
            end
        end
    end

    task automatic dump_memory;
        int file_handle;
        file_handle = $fopen(dump_path, "w");
        if (file_handle == 0) begin
            $fatal(1, "Cannot open memory dump");
        end

        for (int i = 0; i < WORDS; i++) begin
            $fdisplay(file_handle, "%08x", memory[i]);
        end

        $fclose(file_handle);
        $fflush(trace_file);
    endtask

    // The selected runner supplies the image and output paths before reset release.
    // Tile cache comparisons use EXPECTED_MEMORY when supplied, otherwise backing RAM.
    initial begin
        if (!$value$plusargs("IMAGE=%s", image_path) ||
            !$value$plusargs("TRACE=%s", trace_path) ||
            !$value$plusargs("DUMP=%s", dump_path)) begin
            $fatal(1, "Supply IMAGE, TRACE and DUMP paths; make sim with PROGRAM supplies them");
        end

        void'($value$plusargs("MAX_CYCLES=%d", max_cycles));
        void'($value$plusargs("LATENCY=%d", latency));
        for (int i = 0; i < WORDS; i++) begin
            memory[i] = 0;
        end

        $readmemh(image_path, memory);
        for (int i = 0; i < WORDS; i++) begin
            initial_memory[i] = memory[i];
        end

        if (USE_TILE) begin
            cache_path = "caches.csv";
            void'($value$plusargs("CACHE_DUMP=%s", cache_path));
            if ($value$plusargs("EXPECTED_MEMORY=%s", expected_memory_path)) begin
                $readmemh(expected_memory_path, expected_memory);
            end
        end
        trace_file = $fopen(trace_path, "w");
        if (trace_file == 0) begin
            $fatal(1, "Cannot open retirement trace");
        end

        $fdisplay(trace_file, "order,pc,instruction,pc_after,rd_write,rd,rd_value,memory_completed,memory_address,read_mask,write_mask,read_value,write_value,trap,cause,halt");
        repeat (4) begin
            @(posedge clk);
        end

        #1 n_rst = 1;
    end

    always @(negedge clk) begin : check
        retirement_t entry;
        #3; // after reporter NBA updates and the #2 internal/cache checks
        if (n_rst) begin
            cycles++;

            entry = observed;
            if (entry.valid) begin
                assert (entry.order == expected_order)
                else begin
                    $fatal(1, "Retirement order discontinuity");
                end

                assert (!$isunknown(entry))
                else begin
                    $fatal(1, "Unknown retirement field");
                end

                $fdisplay(trace_file, "%x,%x,%x,%x,%x,%x,%x,%x,%x,%x,%x,%x,%x,%x,%x,%x",
                    entry.order, entry.pc, entry.instruction, entry.pc_after,
                    entry.rd_write, entry.rd, entry.rd_value, entry.memory_completed,
                    entry.memory_address, entry.read_mask, entry.write_mask,
                    entry.read_value, entry.write_value, entry.trap, entry.cause, entry.halt);
                expected_order++;
                trace_halted |= entry.halt;
                $fflush(trace_file);
            end

            if (trace_halted && halted && flushed && caches_checked) begin
                dump_memory();
                $display("CACHE_METRICS i_misses=%0d d_misses=%0d d_hits=%0d", i_misses, d_misses, d_hits);

                $display("RTL completed: %0d instructions, %0d cycles", expected_order, cycles);
                $fclose(trace_file);
                $finish;
            end
            if (cycles >= max_cycles) begin
                dump_memory();
                $fatal(1, "RTL timeout: halt trace=%0b core halt=%0b flushed=%0b", trace_halted, halted, flushed);
            end
        end
    end
endmodule
