// RAM program case: selected SoC, 100-MHz fabric and peripheral clock, tile
// clocks from TILE_HALF_PS, UART/SPI loopbacks and an erroring external MMIO
// target. +IMAGE starts all harts at RAM_BASE. Metrics use hart 0's clock.
// Retirement traces and performance probes sample each hart's own clock.
// +FINISH_ON_WFI requests terminal cleanup on every hart before EXPECTED
// comparison or DUMP publication.
// EXPECTED_MASK skips final-RAM words marked 0. Omit it to compare every word.
// TRACE emits retirement records. With several harts each row starts with its
// hart number, rows follow retirement order across harts, and each hart's rows
// keep their own order. METRICS counts hart 0's optional retirement window
// MEASURE_START..MEASURE_END. REGION_START..REGION_END selects passive Base
// pipeline/cache counters when PROFILE_BASE=1; RAM_LAT sets memory latency.
// Retirement and cycle counts use only the SoC's report and halt signals. Stall,
// redirect and miss counters read hart 0's private signals, so each needs a probe
// define from the manifest that owns them: the core's integration.defines or the
// selected cache entry point's entrypoints.<entry>.integration.defines. The bench
// tests hart 0's copies, PRISM_SLOT0_<define> without the PRISM_ prefix.
//   PRISM_PROBE_TILE_CHANNELS        tile's icache_if instance fetch, dcache_if instance data
//   PRISM_PROBE_BASE_PIPELINE        tile's Base datapath instance core
//   PRISM_PROBE_DCACHE_CAPTURE_MISS  capture_miss of the data cache instance that
//                                    PRISM_SLOT0_DCACHE names, high on the edge a
//                                    demand miss captures its line
// METRICS writes null and PROFILE_BASE writes "unavailable" for a counter without its probe.
// Run: make sim configs/base.toml PROGRAM=benchmarks/binary_search.c
`ifdef PRISM_GATE_LEVEL_SOC
    synthesis_top_tb fixture();
`else
`ifdef PRISM_TILE_ARRAY
    `define PRISM_PRIMARY_TILE system_tb.program_mode.DUT.CPU.cluster.tile_0.implementation
`else
    `define PRISM_PRIMARY_TILE system_tb.program_mode.DUT.CPU.harts[0].tile
`endif
`ifdef PRISM_SLOT0_PROBE_DCACHE_CAPTURE_MISS
`ifdef PRISM_SLOT0_DCACHE
    `define PRISM_PRIMARY_DCACHE_MISS_PROBE
`endif
`endif
    import riscv_pkg::*;
    import datapath_report_pkg::*;
    logic clk = 0;
    wire uart_tx;
    wire spi_mosi;
    logic n_rst = 0;
    always #5 begin
        clk = !clk;
    end
    `include "system_tb_tile_clocks.svh"
    memory_port_if test_port();
    logic halted;
    mmio_if mmio();
    assign mmio.ready = 1;
    assign mmio.error = 1;
    assign mmio.read_data = 0;
    logic [31:0] debug_data;
    `include "system_tb_interrupt_schedule.svh"
    `define PRISM_CONNECT_uart_rx uart_tx
    `define PRISM_CONNECT_uart_tx uart_tx
    `define PRISM_CONNECT_spi_miso spi_mosi
    `define PRISM_CONNECT_spi_mosi spi_mosi
    `define PRISM_CONNECT_gpio_in gpio_in
    `define PRISM_CONNECT_gpio_b_in gpio_b_in
    `define PRISM_CONNECT_gpio_out gpio_out
    system #(.NUM_HARTS(NUM_HARTS), .RESET_PC(memory_map_pkg::RAM_BASE), .MEM_INIT_FILE(""), .RAM_LAT(RAM_LAT),
        .ASYNC_TILES(ASYNC_TILES)) DUT (
        .clk(clk), .n_rst(n_rst), .peripheral_clk(clk), .peripheral_n_rst(n_rst),
        .tile_clk(tile_clk), .tile_n_rst({NUM_HARTS{n_rst}}),
        .soft_irq(1'b0), .timer_irq(1'b0), .external_irq(1'b0), .test_port(test_port), .halted(halted),
        `include "soc_bench_connections.vh"
        .dbg_addr('0), .dbg_write(1'b0), .dbg_data_in('0), .dbg_data_out(debug_data), .mmio(mmio)
    );
    `undef PRISM_CONNECT_uart_rx
    `undef PRISM_CONNECT_uart_tx
    `undef PRISM_CONNECT_spi_miso
    `undef PRISM_CONNECT_spi_mosi
    `undef PRISM_CONNECT_gpio_in
    `undef PRISM_CONNECT_gpio_b_in
    `undef PRISM_CONNECT_gpio_out
    localparam bit PROFILE_APPLICATION = 0;
`define PRISM_PROFILE_DUT system_tb.program_mode.DUT
`include "system_tb_performance_probe.svh"
`undef PRISM_PROFILE_DUT

    word_t expected[soc_config_pkg::RAM_BYTES/4];
    bit expected_mask[soc_config_pkg::RAM_BYTES/4];
    string image_path;
    string expected_path;
    string expected_mask_path;
    string trace_path;
    string metrics_path;
    string dump_path;
    int trace_file;
    bit trace_open;
    bit [NUM_HARTS-1:0] saw_hart_halt;
    int cycles;
    int retired;
    int max_cycles = 5000000;
    bit saw_halt;
    bit measure_region;
    bit region_started;
    bit region_finished;
    word_t region_start_pc;
    word_t region_end_pc;
    int region_start_cycle;
    int region_cycles;
    int region_instructions;
    int halt_cycle;
    int region_i_stall_cycles;
    int region_d_stall_cycles;
    int region_redirect_cycles;

`ifdef PRISM_SLOT0_PROBE_TILE_CHANNELS
    localparam bit TILE_CHANNEL_PROBE = 1;
`else
    localparam bit TILE_CHANNEL_PROBE = 0;
`endif
`ifdef PRISM_SLOT0_PROBE_BASE_PIPELINE
    localparam bit BASE_PIPELINE_PROBE = 1;
`else
    localparam bit BASE_PIPELINE_PROBE = 0;
`endif
`ifdef PRISM_PRIMARY_DCACHE_MISS_PROBE
    localparam bit DCACHE_MISS_PROBE = 1;
`else
    localparam bit DCACHE_MISS_PROBE = 0;
`endif
    localparam bit D_STALL_PROBE = BASE_PIPELINE_PROBE || TILE_CHANNEL_PROBE;

    // Decimal count, or absent_text for a counter without its probe.
    function automatic string count_text(input bit probed, input int count, input string absent_text);
        string text;
        if (probed) begin
            text = $sformatf("%0d", count);
        end
        else begin
            text = absent_text;
        end
        return text;
    endfunction

    // The Base profile needs a one-tile SoC with both Base probes.
`ifndef PRISM_TILE_ARRAY
`ifdef PRISM_SLOT0_PROBE_BASE_PIPELINE
`ifdef PRISM_SLOT0_PROBE_TILE_CHANNELS
`define PRISM_BASE_PROFILE
`endif
`endif
`endif

`ifdef PRISM_BASE_PROFILE
    // Passive Base counters, active from the edge where ID/EX captures the
    // instruction at REGION_START (the labelled csrr mcycle of MEASURE_START) to
    // the edge where it captures the one at REGION_END. Nothing feeds back into
    // the CPU or caches.
    logic [31:0] region_start;
    logic [31:0] region_end;
    bit measuring=0;
    bit profile_enabled=0;
    int profile_cycles=0;
    int data_stall_cycles=0;
    int load_misses=0;
    int store_misses=0;
    int data_loads=0;
    int data_stores=0;
    int refill_beats=0;
    int writeback_beats=0;
    int instruction_fill_beats=0;
    initial begin
        profile_enabled = $value$plusargs("REGION_START=%h", region_start) &&
            $value$plusargs("REGION_END=%h", region_end);
    end
    if (PROFILE_BASE) begin : base_profile
        always @(posedge tile_clk[0]) begin
            if (n_rst && profile_enabled) begin
                // STAGE_LOAD is the ID/EX capture action, not a load instruction. A
                // predicted fallthrough can reach IF/ID before an older branch
                // redirects; only an instruction that ID/EX captures moves the window.
                if (`PRISM_PRIMARY_TILE.core.idex_action==core_uarch_pkg::STAGE_LOAD) begin
                    if (`PRISM_PRIMARY_TILE.core.ifid_r.instruction.pc==region_start) begin
                        measuring<=1;
                    end
                    if (`PRISM_PRIMARY_TILE.core.ifid_r.instruction.pc==region_end) begin
                        measuring<=0;
                    end
                end
                if (measuring) begin
                    profile_cycles++;
                    if (`PRISM_PRIMARY_TILE.core.mem_stall) begin
                        data_stall_cycles++;
                    end
                    if (`PRISM_PRIMARY_TILE.core.mem_fire) begin
                        if (`PRISM_PRIMARY_TILE.data.read_enable) begin
                            data_loads++;
                        end
                        if (`PRISM_PRIMARY_TILE.data.write_enable) begin
                            data_stores++;
                        end
                    end
`ifdef PRISM_PRIMARY_DCACHE_MISS_PROBE
                    if (`PRISM_PRIMARY_TILE.`PRISM_SLOT0_DCACHE.capture_miss) begin
                        if (`PRISM_PRIMARY_TILE.data.read_enable) begin
                            load_misses++;
                        end
                        if (`PRISM_PRIMARY_TILE.data.write_enable) begin
                            store_misses++;
                        end
                    end
`endif
                    if (!system_tb.program_mode.DUT.CPU.cache_bus[0].data_wait) begin
                        if (system_tb.program_mode.DUT.CPU.cache_bus[0].data_read) begin
                            refill_beats++;
                        end
                        if (system_tb.program_mode.DUT.CPU.cache_bus[0].data_write) begin
                            writeback_beats++;
                        end
                    end
                    if (system_tb.program_mode.DUT.CPU.cache_bus[0].instruction_read &&
                        !system_tb.program_mode.DUT.CPU.cache_bus[0].instruction_wait) begin
                        instruction_fill_beats++;
                    end
                end
            end
        end
    end
`else
    if (PROFILE_BASE) begin : base_profile_unavailable
        initial begin
            $fatal(1, "PROFILE_BASE needs one tile whose core declares PRISM_PROBE_BASE_PIPELINE and PRISM_PROBE_TILE_CHANNELS");
        end
    end
`endif

    initial begin
        system_tb.program_mode.test_port.valid = 1'b0;
        system_tb.program_mode.test_port.operation = memory_bus_pkg::MEMORY_READ;
        system_tb.program_mode.test_port.address = '0;
        system_tb.program_mode.test_port.write_data = '0;
        system_tb.program_mode.test_port.byte_enable = '0;
        if (!$value$plusargs("IMAGE=%s", image_path)) begin
            $fatal(1, "Supply IMAGE for RAM execution");
        end
        trace_path = "/dev/null";
        void'($value$plusargs("TRACE=%s", trace_path));
        void'($value$plusargs("DUMP=%s", dump_path));
        void'($value$plusargs("MAX_CYCLES=%d", max_cycles));
        max_cycles *= TILE_CYCLE_SCALE;
        void'($value$plusargs("METRICS=%s", metrics_path));
        measure_region = $value$plusargs("MEASURE_START=%h", region_start_pc);
        if (measure_region && !$value$plusargs("MEASURE_END=%h", region_end_pc)) begin
            $fatal(1, "MEASURE_START requires MEASURE_END");
        end
        // A profile-only run can use a native counter event even when
        // the SoC report has no records for the METRICS window.
        if (PERFORMANCE_PROFILE && !CHECK_RETIREMENT && metrics_path == "") begin
            measure_region = 1'b0;
        end
        trace_file = $fopen(trace_path, "w");
        if (trace_file == 0) begin
            $fatal(1, "Cannot open trace");
        end
        if (NUM_HARTS > 1) begin
            $fwrite(trace_file, "hart,");
        end
        $fdisplay(trace_file, "order,pc,instruction,pc_after,rd_write,rd,rd_value,memory_completed,memory_address,read_mask,write_mask,read_value,write_value,trap,cause,halt");
        $fflush(trace_file);
        trace_open = 1'b1;
        #1;
        system_tb.program_mode.DUT.RAM.load_image(image_path);
        if ($value$plusargs("EXPECTED=%s", expected_path)) begin
            $readmemh(expected_path, expected);
            foreach (expected_mask[i]) begin
                expected_mask[i] = 1'b1;
            end
            if ($value$plusargs("EXPECTED_MASK=%s", expected_mask_path)) begin
                $readmemh(expected_mask_path, expected_mask);
            end
        end
        repeat (4) begin
            @(negedge clk);
        end

        n_rst = 1;
    end

    // cpu.sv publishes one report lane per hart in each hart's own clock domain.
    if (NUM_HARTS > 1) begin : hart_traces
        for (genvar hart = 0; hart < NUM_HARTS; hart++) begin : hart_trace
            initial begin
                if ($size(system_tb.program_mode.DUT.CPU.reports[hart].retired) != 1) begin
                    $fatal(1, "Multi-hart TRACE expects one report lane per hart");
                end
            end

            always @(negedge tile_clk[hart]) begin
                retirement_t entry;
                #1; // Retirement reports publish on the falling edge.
                if (n_rst && trace_open) begin
                    entry = system_tb.program_mode.DUT.CPU.reports[hart].retired[0];
                    if (entry.valid) begin
                        $fdisplay(trace_file, "%x,%x,%x,%x,%x,%x,%x,%x,%x,%x,%x,%x,%x,%x,%x,%x,%x",
                            hart, entry.order, entry.pc, entry.instruction, entry.pc_after,
                            entry.rd_write, entry.rd, entry.rd_value, entry.memory_completed,
                            entry.memory_address, entry.read_mask, entry.write_mask,
                            entry.read_value, entry.write_value, entry.trap, entry.cause, entry.halt);
                        $fflush(trace_file);
                        if (!entry.trap && entry.halt) begin
                            saw_hart_halt[hart] = 1'b1;
                        end
                    end
                end
            end
        end
    end

    always @(negedge tile_clk[0]) begin
        retirement_t entry;
        #2; // After falling-edge reports settle and hart_traces records this edge.
        if (n_rst) begin
            cycles++;
            // Base's MEM stall, when probed, replaces the channel count of data
            // requests that the data cache has not completed.
            if (region_started && !region_finished) begin
`ifdef PRISM_SLOT0_PROBE_TILE_CHANNELS
                if (!`PRISM_PRIMARY_TILE.fetch.hit) begin
                    region_i_stall_cycles++;
                end
`endif
`ifdef PRISM_SLOT0_PROBE_BASE_PIPELINE
                if (`PRISM_PRIMARY_TILE.core.mem_stall) begin
                    region_d_stall_cycles++;
                end
                if (`PRISM_PRIMARY_TILE.core.front_end_squash) begin
                    region_redirect_cycles++;
                end
`elsif PRISM_SLOT0_PROBE_TILE_CHANNELS
                if ((`PRISM_PRIMARY_TILE.data.read_enable || `PRISM_PRIMARY_TILE.data.write_enable) &&
                    !`PRISM_PRIMARY_TILE.data.hit) begin
                    region_d_stall_cycles++;
                end
`endif
            end
            for (int lane = 0; lane < $size(system_tb.program_mode.DUT.CPU.reports[0].retired); lane++) begin
                entry = system_tb.program_mode.DUT.CPU.reports[0].retired[lane];
                if (entry.valid && !entry.trap) begin
                    if (measure_region && !region_started && entry.pc == region_start_pc) begin
                        region_started = 1;
                        region_start_cycle = cycles;
                    end
                    // Include the start instruction; exclude the end marker.
                    // Cycles include both boundary retirement cycles.
                    if (region_started && !region_finished) begin
                        if (entry.pc == region_end_pc) begin
                            region_finished = 1;
                            region_cycles = cycles - region_start_cycle + 1;
                        end
                        else begin
                            region_instructions++;
                        end
                    end
                    retired++;
                    if (entry.halt && !saw_halt) begin
                        halt_cycle = cycles;
                        saw_halt = 1;
                    end
                end
                if (entry.valid && NUM_HARTS == 1) begin
                    $fdisplay(trace_file, "%x,%x,%x,%x,%x,%x,%x,%x,%x,%x,%x,%x,%x,%x,%x,%x",
                        entry.order, entry.pc, entry.instruction, entry.pc_after,
                        entry.rd_write, entry.rd, entry.rd_value, entry.memory_completed,
                        entry.memory_address, entry.read_mask, entry.write_mask,
                        entry.read_value, entry.write_value, entry.trap, entry.cause, entry.halt);
                    $fflush(trace_file);
                end
            end
            // halted covers cleanup on every hart. Retirement checks also
            // require every hart's terminal record from the report stream.
            if (system_tb.program_mode.halted &&
                (!CHECK_RETIREMENT || (NUM_HARTS == 1 ? saw_halt : (&saw_hart_halt)))) begin
                if (interrupt_schedule_enabled) begin
                    check_interrupt_schedule();
                end
                if (expected_path != "") begin
                    for (int word_idx = 0; word_idx < soc_config_pkg::RAM_BYTES/4; word_idx++) begin
                        if (expected_mask[word_idx]) begin
                            assert (system_tb.program_mode.DUT.RAM.inspect_word(word_idx) === expected[word_idx])
                            else begin
                                $fatal(1, "System RAM mismatch at %08x: got %08x expected %08x",
                                    word_idx*4, system_tb.program_mode.DUT.RAM.inspect_word(word_idx), expected[word_idx]);
                            end
                        end
                    end
                end
`ifdef PRISM_BASE_PROFILE
                if (PROFILE_BASE && profile_enabled) begin
                    $display("PROFILE_BASE cycles=%0d data_stall_cycles=%0d loads=%0d stores=%0d load_misses=%s store_misses=%s refill_beats=%0d writeback_beats=%0d instruction_fill_beats=%0d",
                        profile_cycles, data_stall_cycles, data_loads, data_stores,
                        count_text(DCACHE_MISS_PROBE, load_misses, "unavailable"),
                        count_text(DCACHE_MISS_PROBE, store_misses, "unavailable"),
                        refill_beats, writeback_beats, instruction_fill_beats);
                end
`endif
                if (dump_path != "") begin : dump_ram
                    int stream;
                    stream = $fopen(dump_path, "w");
                    if (!stream) begin
                        $fatal(1, "Cannot open RAM dump");
                    end
                    for (int i = 0; i < soc_config_pkg::RAM_BYTES/4; i++) begin
                        $fdisplay(stream, "%08x", system_tb.program_mode.DUT.RAM.inspect_word(i));
                    end

                    $fclose(stream);
                end
                trace_open = 1'b0;
                $fclose(trace_file);
                finish_performance(1'b0);
                if (measure_region && !region_finished) begin
                    $fatal(1, "Measurement region did not finish");
                end
                if (metrics_path != "") begin : write_metrics
                    int metrics_file;
                    metrics_file = $fopen(metrics_path, "w");
                    if (!metrics_file) begin
                        $fatal(1, "Cannot open metrics output");
                    end
                    // This scalar stream reports zero interlane forwarding.
                    $fdisplay(metrics_file, "{\"interlane_forwarding\":%0d,\"retired_instructions\":%0d,\"cpu_cycles_to_halt\":%0d,\"cpu_cycles_through_flush\":%0d,\"region_instructions\":%0d,\"region_cycles\":%0d,\"region_i_stall_cycles\":%s,\"region_d_stall_cycles\":%s,\"region_redirect_cycles\":%s}",
                        0, retired, halt_cycle, cycles,
                        region_instructions, region_cycles,
                        count_text(TILE_CHANNEL_PROBE, region_i_stall_cycles, "null"),
                        count_text(D_STALL_PROBE, region_d_stall_cycles, "null"),
                        count_text(BASE_PIPELINE_PROBE, region_redirect_cycles, "null"));
                    $fclose(metrics_file);
                end
                if (CHECK_RETIREMENT) begin
                    $display("PASS system_tb program: %0d retired instructions, %0d CPU cycles", retired, cycles);
                end
                else begin
                    $display("PASS system_tb program: %0d CPU cycles, retirement stream unavailable", cycles);
                end
                $finish;
            end
            if (cycles > max_cycles) begin
                $fatal(1, "System timeout");
            end
        end
    end
    `undef PRISM_PRIMARY_TILE
`ifdef PRISM_PRIMARY_DCACHE_MISS_PROBE
    `undef PRISM_PRIMARY_DCACHE_MISS_PROBE
`endif
`ifdef PRISM_BASE_PROFILE
    `undef PRISM_BASE_PROFILE
`endif
`endif
