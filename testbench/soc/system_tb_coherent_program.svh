// Coherent tiles boot a shared RAM application. Check hart startup, ownership transfers
// and memory signatures using the selected workload fixture.
// Run: make sim configs/duo.toml BENCH=system_tb CASE=coherent_parallel

`ifdef PRISM_TILE_ARRAY
`ifdef PRISM_FABRIC_COHERENT
        if (!CHECK_FIXTURE) begin : workload
            `include "system_tb_coherent_workload.svh"
        end
`ifndef PRISM_SYSTEM_WORKLOAD
// In a tile array, PRISM_HAS_DCACHE means every slot's data cache allocates lines. The
// coherent_dual.c fixture reads that cache's state in tiles 0 and 1, at the
// instances PRISM_SLOT0_DCACHE and PRISM_SLOT1_DCACHE name, and rejects uncached
// RAM traffic. Harts outside PRISM_RETIREMENT_HARTS skip the checks that need
// retirement records.
`ifdef PRISM_HAS_DCACHE
`ifdef PRISM_SLOT0_DCACHE
`ifdef PRISM_SLOT1_DCACHE
// pair names cluster instance tile_1, which exists only in clusters of two or more tiles.
`ifdef PRISM_MULTI_HART
        else if (NUM_HARTS >= 2) begin : pair
            import riscv_pkg::*;
            import coherence_pkg::*;
            import atomic_snoop_uarch_pkg::*;
            import dcache_uarch_pkg::*;

        `define H0 system_tb.coherent_program.pair.DUT.CPU.cluster.tile_0.implementation
        `define H1 system_tb.coherent_program.pair.DUT.CPU.cluster.tile_1.implementation
        `define C0 `H0.`PRISM_SLOT0_DCACHE
        `define C1 `H1.`PRISM_SLOT1_DCACHE
        `define BUS system_tb.coherent_program.pair.DUT.CPU.fabric

            localparam int DATA_OFFSET = 'h4000; // Reserved by coherent_dual.c below its private stacks.
            localparam int ITERATIONS = 64;
            localparam int MESSAGES = 64;
            localparam int SHARED_LINES = 4;
            localparam int HISTORY = 64;
            localparam word_t LINE_MASK = ~word_t'((1 << (DBLK_W + DBYT_W)) - 1);
            logic clk = 0;
            logic peripheral_clk = 0;
            wire device_clk = ASYNC_PERIPHERALS ? peripheral_clk : clk;
            logic n_rst = 0;
            memory_port_if test_port();
            mmio_if mmio();
            assign mmio.ready = 0;
            assign mmio.error = 1;
            assign mmio.read_data = 0;
            always #5 begin
                clk = !clk;
            end
            always #7 begin
                peripheral_clk = !peripheral_clk;
            end
            `include "system_tb_tile_clocks.svh"

            system #(.NUM_HARTS(NUM_HARTS), .RESET_PC(memory_map_pkg::BOOT_ROM_BASE),
                .BOOT_ROM_INIT_FILE(BOOT_ROM_INIT_FILE), .ENABLE_APP_RESTART(1),
                .ASYNC_PERIPHERALS(ASYNC_PERIPHERALS), .MEM_INIT_FILE(""), .RAM_LAT(RAM_LAT),
                .ASYNC_TILES(ASYNC_TILES)) DUT (
                .clk(clk), .n_rst(n_rst), .peripheral_clk(device_clk), .peripheral_n_rst(n_rst),
                .tile_clk(tile_clk), .tile_n_rst({NUM_HARTS{n_rst}}),
                .test_port(test_port), .halted(), .mmio(mmio), .RESTART_APPLICATION(1'b1),
                .uart_rx(1'b1), .uart_tx(),
                .spi_miso(1'b0), .spi_mosi(), .spi_sck(), .spi_cs_n(),
                .qspi_dq_in(4'b0), .qspi_dq_out(), .qspi_dq_oe(),
                .gpio_in(8'b0), .gpio_out(), .gpio_oe(),
                .dbg_addr('0), .dbg_write(1'b0), .dbg_data_in('0), .dbg_data_out(),
                .soft_irq(1'b0), .timer_irq(1'b0), .external_irq(1'b0)
            );

            int cycles;
            int max_cycles = 500000;
            int reads;
            int read_exclusives;
            int upgrades;
            int writebacks;
            int dirty_flushes;
            int transfers;
            int fetches;
            int packed_ownerships;
            int separate_ownerships;
            int shared_ownerships[SHARED_LINES];
            int retired[NUM_HARTS];
            int halt_cycle[NUM_HARTS];
            int wake_sets[NUM_HARTS];
            int handler_entries[NUM_HARTS];
            int main_entries[NUM_HARTS];
            bit stack_installed[NUM_HARTS];
            word_t last_instruction[NUM_HARTS];
            word_t last_pc[NUM_HARTS]; // last retired PC
            int last_retirement_cycle[NUM_HARTS];
            localparam int PARK_IDLE_CYCLES = 100; // Retirement-free clocks after ROM WFI.
            word_t main_pc;
            word_t handler_pc;
            localparam int STACK_BYTES = 2048; // boot/runtime.toml per-hart reservation
            string image_path;
            string history[HISTORY];

            task automatic diagnostics;
                $display("cycle=%0d retired_pc=%08x/%08x halted=%b flushed=%b bus=%s owner=%0d c0=%s c1=%s",
                    cycles, last_pc[0], last_pc[1], system_tb.coherent_program.pair.DUT.CPU.halted, system_tb.coherent_program.pair.DUT.CPU.flushed,
                    `BUS.state.name(), `BUS.owner, `C0.state.name(), `C1.state.name());
                for (int age = HISTORY; age > 0; age--) begin
                    if (cycles >= age) begin
                        $display("%s", history[(cycles - age) % HISTORY]);
                    end
                end
            endtask

            task automatic check_word(input int offset, input word_t expected);
                word_t observed;
                observed = system_tb.coherent_program.pair.DUT.RAM.inspect_word((DATA_OFFSET + offset) / 4);
                if (observed !== expected) begin
                    diagnostics();
                    $fatal(1, "RAM %08x got %08x expected %08x",
                        memory_map_pkg::RAM_BASE + DATA_OFFSET + offset, observed, expected);
                end
            endtask

            task automatic check_results;
                word_t checksum;
                word_t value;
                // coherent_dual.c packs flags/turn/counter at 0/4/8/12;
                // its separated layout starts at 0x40 with a 16-byte word stride.
                check_word('h00, 0);
                check_word('h04, 0);
                check_word('h0c, 2 * ITERATIONS);
                check_word('h40, 0);
                check_word('h50, 0);
                check_word('h70, 2 * ITERATIONS);
                // Barrier phases occupy 0x100 + 16*hart. Request sequence/data
                // occupy 0x140/0x144; reply sequence/data occupy 0x150/0x154.
                check_word('h100, 7);
                check_word('h110, 7);
                check_word('h140, MESSAGES);
                check_word('h144, MESSAGES * 17 + 'h1234);
                check_word('h150, MESSAGES);
                check_word('h154, ((MESSAGES * 17 + 'h1234) * 3) ^ 32'ha5a55a5a);
                // Entry/return counts start at 0x340/0x344; main-entry counts
                // start at 0x360. Both use a 16-byte hart stride.
                check_word('h340, 1);
                check_word('h344, 1);
                check_word('h350, 7);
                check_word('h354, 6);
                check_word('h360, 1);
                check_word('h370, 0);
                // Worker results: argument sum 0x380, queued count/argument
                // 0x384/0x388, terminal hart 0x390 and self-job argument 0x394.
                check_word('h380, 6);
                check_word('h384, 2);
                check_word('h388, 32'h12345678);
                check_word('h390, 1);
                check_word('h394, 32'habcdef01);
                // Offset 0x398 records a set MIE or MSIP bit at handler entry.
                check_word('h398, 0);
                checksum = 0;
                for (int message_index = 1; message_index <= MESSAGES; message_index++) begin
                    checksum += ((message_index * 17 + 'h1234) * 3) ^ 32'ha5a55a5a;
                end
                for (int hart = 0; hart < 2; hart++) begin
                    // Per-hart result lines at 0x300 contain identity/status/
                    // checksum/phase at +0/+4/+8/+12, with a 16-byte hart stride.
                    check_word('h300 + 16 * hart, 32'hc001cafe ^ hart);
                    check_word('h304 + 16 * hart, 32'h600d600d);
                    check_word('h308 + 16 * hart, checksum);
                    check_word('h30c + 16 * hart, 7);
                    for (int line_index = 0; line_index < SHARED_LINES; line_index++) begin
                        value = 32'h51000000 + (hart << 20) + (line_index << 12) + ITERATIONS;
                        // False-shared lines start at 0x200; upper-beat inverses
                        // start at 0x208. Each beat has one 32-bit word per hart.
                        check_word('h200 + 16 * line_index + 4 * hart, value);
                        check_word('h208 + 16 * line_index + 4 * hart, ~value);
                    end
                end
                assert (packed_ownerships >= ITERATIONS && separate_ownerships >= ITERATIONS)
                else begin
                    $fatal(1, "Peterson lines need repeated ownership: packed=%0d separate=%0d",
                        packed_ownerships, separate_ownerships);
                end
                for (int line_index = 0; line_index < SHARED_LINES; line_index++) begin
                    assert (shared_ownerships[line_index] >= ITERATIONS / 4)
                    else begin
                        $fatal(1, "False-shared line %0d has only %0d ownership acquisitions",
                            line_index, shared_ownerships[line_index]);
                    end
                end
                assert (upgrades > 0 && dirty_flushes > 0)
                else begin
                    $fatal(1, "Missing ownership traffic: upgrades=%0d dirty_flushes=%0d", upgrades, dirty_flushes);
                end
                if (atomic_snoop_uarch_pkg::CLEAN_LINE_SOURCE == atomic_snoop_uarch_pkg::FROM_PEER) begin
                    assert (transfers > 0)
                    else begin
                        $fatal(1, "FROM_PEER executes no clean cache-to-cache transfers");
                    end
                end
                for (int hart = 0; hart < 2; hart++) begin
                    if (((`PRISM_RETIREMENT_HARTS >> hart) & 1) == 0) begin
                        $display("Hart %0d has no retirement stream: entry, stack and halt checks skipped", hart);
                        continue;
                    end
                    assert (wake_sets[hart] == handler_entries[hart] &&
                        handler_entries[hart] == (hart == 0 ? 1 : 7) &&
                        main_entries[hart] == (hart == 0 ? 1 : 0) && stack_installed[hart])
                    else begin
                        $fatal(1, "Hart %0d wake/entry/stack mismatch sets=%0d handlers=%0d main=%0d",
                            hart, wake_sets[hart], handler_entries[hart], main_entries[hart]);
                    end
                    assert (retired[hart] > 0 && halt_cycle[hart] > 0)
                    else begin
                        $fatal(1, "Hart %0d lacks retirement or terminal WFI", hart);
                    end
                end
                for (int hart = 2; hart < NUM_HARTS; hart++) begin
                    if (((`PRISM_RETIREMENT_HARTS >> hart) & 1) == 0) begin
                        $display("PARK hart=%0d has no retirement stream: park checks skipped", hart);
                        continue;
                    end
                    assert (retired[hart] > 0 && stack_installed[hart] &&
                        main_entries[hart] == 0 && handler_entries[hart] == 0 &&
                        last_instruction[hart] == 32'h10500073 && // wfi
                        cycles - last_retirement_cycle[hart] >= PARK_IDLE_CYCLES)
                    else begin
                        $fatal(1, "Hart %0d fails ROM park: retired=%0d stack=%b main=%0d handler=%0d instruction=%08x",
                            hart, retired[hart], stack_installed[hart], main_entries[hart],
                            handler_entries[hart], last_instruction[hart]);
                    end
                    $display("PARK hart=%0d retired=%0d stack_top=%08x idle_cycles=%0d",
                        hart, retired[hart], memory_map_pkg::RAM_BASE + `PRISM_RAM_BYTES - hart * STACK_BYTES,
                        cycles - last_retirement_cycle[hart]);
                end
                $display("PASS system_tb CASE=coherent_program source=%s RAM_LAT=%0d cycles=%0d halt=%0d/%0d retired=%0d/%0d BUS_READ=%0d BUS_READ_EXCLUSIVE=%0d BUS_UPGRADE=%0d BUS_WRITEBACK=%0d dirty_flushes=%0d transfers=%0d fetches=%0d",
                    atomic_snoop_uarch_pkg::CLEAN_LINE_SOURCE.name(), RAM_LAT, cycles,
                    halt_cycle[0], halt_cycle[1], retired[0], retired[1],
                    reads, read_exclusives, upgrades, writebacks, dirty_flushes, transfers, fetches);
                $display("Ownership acquisitions: packed=%0d separate=%0d false_shared=%0d/%0d/%0d/%0d",
                    packed_ownerships, separate_ownerships, shared_ownerships[0], shared_ownerships[1],
                    shared_ownerships[2], shared_ownerships[3]);
                $display("MSIP sets=%0d/%0d handlers=%0d/%0d main=%0d/%0d stacks=%b/%b ASYNC_PERIPHERALS=%0d",
                    wake_sets[0], wake_sets[1], handler_entries[0], handler_entries[1],
                    main_entries[0], main_entries[1], stack_installed[0], stack_installed[1], ASYNC_PERIPHERALS);
            endtask

            initial begin
                assert (`PRISM_NUM_HARTS == NUM_HARTS && NUM_HARTS >= 2)
                else begin
                    $fatal(1, "coherent_program requires at least two coherent tiles");
                end
                test_port.valid = 1'b0;
                test_port.operation = memory_bus_pkg::MEMORY_READ;
                test_port.address = '0;
                test_port.write_data = '0;
                test_port.byte_enable = '0;
                if (!$value$plusargs("IMAGE=%s", image_path)) begin
                    $fatal(1, "Supply coherent_dual.c as PROGRAM or its prepared IMAGE");
                end
                void'($value$plusargs("MAX_CYCLES=%d", max_cycles));
                max_cycles *= TILE_CYCLE_SCALE;
                #1;
                system_tb.coherent_program.pair.DUT.RAM.load_image(image_path);
                main_pc = system_tb.coherent_program.pair.DUT.RAM.inspect_word(5);
                handler_pc = system_tb.coherent_program.pair.DUT.RAM.inspect_word(7);
                // Detect an image whose code/data collides with the shared fixture.
                for (int offset = 0; offset < 'h410; offset += 4) begin
                    check_word(offset, 0);
                end
                repeat (4) begin
                    @(negedge clk);
                end
                n_rst = 1;
            end

            always @(posedge device_clk) begin
                if (n_rst) begin
                    if (system_tb.coherent_program.pair.DUT.peripherals.valid && system_tb.coherent_program.pair.DUT.peripherals.ready && !system_tb.coherent_program.pair.DUT.peripherals.error &&
                            system_tb.coherent_program.pair.DUT.peripherals.write && system_tb.coherent_program.pair.DUT.peripherals.address == memory_map_pkg::IRQ_BASE + 'h20) begin
                        for (int hart = 0; hart < 2; hart++) begin
                            if (system_tb.coherent_program.pair.DUT.peripherals.byte_enable[0] && system_tb.coherent_program.pair.DUT.peripherals.write_data[hart]) begin
                                wake_sets[hart]++;
                            end
                        end
                    end
                end
            end

            always @(posedge clk) begin
                if (n_rst) begin
                    history[cycles % HISTORY] = $sformatf("%0d bus=%s own=%0d | c0=%s req=%s a=%08x wait=%b sc=%s sa=%08x sr=%s hit=%b | c1=%s req=%s a=%08x wait=%b sc=%s sa=%08x sr=%s hit=%b | retired_pc=%08x/%08x",
                        cycles, `BUS.state.name(), `BUS.owner,
                        `C0.state.name(), system_tb.coherent_program.pair.DUT.CPU.coherent[0].request.name(), system_tb.coherent_program.pair.DUT.CPU.cache_bus[0].data_address,
                        (system_tb.coherent_program.pair.DUT.CPU.coherent[0].request == COHERENT_UPGRADE ? system_tb.coherent_program.pair.DUT.CPU.coherent[0].upgrade_wait : system_tb.coherent_program.pair.DUT.CPU.cache_bus[0].data_wait), system_tb.coherent_program.pair.DUT.CPU.coherent[0].snoop_command.name(),
                        system_tb.coherent_program.pair.DUT.CPU.coherent[0].snoop_address, system_tb.coherent_program.pair.DUT.CPU.coherent[0].snoop_response.name(), `C0.hit,
                        `C1.state.name(), system_tb.coherent_program.pair.DUT.CPU.coherent[1].request.name(), system_tb.coherent_program.pair.DUT.CPU.cache_bus[1].data_address,
                        (system_tb.coherent_program.pair.DUT.CPU.coherent[1].request == COHERENT_UPGRADE ? system_tb.coherent_program.pair.DUT.CPU.coherent[1].upgrade_wait : system_tb.coherent_program.pair.DUT.CPU.cache_bus[1].data_wait), system_tb.coherent_program.pair.DUT.CPU.coherent[1].snoop_command.name(),
                        system_tb.coherent_program.pair.DUT.CPU.coherent[1].snoop_address, system_tb.coherent_program.pair.DUT.CPU.coherent[1].snoop_response.name(), `C1.hit,
                        last_pc[0], last_pc[1]);
                    if (cycles >= TRACE_START && cycles < TRACE_START + TRACE_CYCLES) begin
                        $display("%s", history[cycles % HISTORY]);
                    end
                    cycles++;
                    // Arbitration counts transactions once, before their first beat.
                    if (`BUS.state.name() == "IDLE" && `BUS.found) begin
                        if (`BUS.requests[`BUS.selected] inside {BUS_READ_EXCLUSIVE, BUS_UPGRADE}) begin
                            if ((`BUS.addresses[`BUS.selected] & LINE_MASK) == memory_map_pkg::RAM_BASE + DATA_OFFSET) begin
                                packed_ownerships++;
                            end
                            if (`BUS.addresses[`BUS.selected] >= memory_map_pkg::RAM_BASE + DATA_OFFSET + 'h40 &&
                                    `BUS.addresses[`BUS.selected] < memory_map_pkg::RAM_BASE + DATA_OFFSET + 'h80) begin
                                separate_ownerships++;
                            end
                            for (int line_index = 0; line_index < SHARED_LINES; line_index++) begin
                                if ((`BUS.addresses[`BUS.selected] & LINE_MASK) ==
                                        memory_map_pkg::RAM_BASE + DATA_OFFSET + 'h200 + 16 * line_index) begin
                                    shared_ownerships[line_index]++;
                                end
                            end
                        end
                        case (`BUS.requests[`BUS.selected])
                            BUS_READ: begin
                                reads++;
                            end

                            BUS_READ_EXCLUSIVE: begin
                                read_exclusives++;
                            end

                            BUS_UPGRADE: begin
                                upgrades++;
                            end

                            BUS_WRITEBACK: begin
                                writebacks++;
                            end

                            BUS_IDLE: begin
                                fetches++;
                            end

                            BUS_UNCACHED_READ, BUS_UNCACHED_WRITE: begin
                                assert (`BUS.addresses[`BUS.selected] >= memory_map_pkg::MMIO_BASE &&
                                    `BUS.addresses[`BUS.selected] <= memory_map_pkg::MMIO_LAST)
                                else begin
                                    $fatal(1, "Program bypasses cache outside MMIO");
                                end
                            end

                            default: begin
                                $fatal(1, "Unexpected program transaction");
                            end
                        endcase
                    end
                    if (`BUS.state.name() == "FLUSH_HIGH" && `BUS.data_complete) begin
                        dirty_flushes++;
                    end
                    if (`BUS.state.name() == "TRANSFER_HIGH" && `BUS.data_complete) begin
                        transfers++;
                    end
                end
                #1;
                if (n_rst) begin
                    // A set index and matching tags name the same physical line.
                    for (int set_index = 0; set_index < NUM_SETS; set_index++) begin
                        for (int way0 = 0; way0 < DWAYS; way0++) begin
                            for (int way1 = 0; way1 < DWAYS; way1++) begin
                                if (`C0.cache[set_index].frames[way0].tag == `C1.cache[set_index].frames[way1].tag &&
                                        `C0.cache[set_index].frames[way0].state != INVALID &&
                                        `C1.cache[set_index].frames[way1].state != INVALID &&
                                        (`C0.cache[set_index].frames[way0].state inside {EXCLUSIVE, MODIFIED} ||
                                         `C1.cache[set_index].frames[way1].state inside {EXCLUSIVE, MODIFIED})) begin
                                    diagnostics();
                                    $fatal(1, "MESI duplicate owner set=%0d ways=%0d/%0d tag=%x states=%s/%s",
                                        set_index, way0, way1, `C0.cache[set_index].frames[way0].tag,
                                        `C0.cache[set_index].frames[way0].state.name(),
                                        `C1.cache[set_index].frames[way1].state.name());
                                end
                            end
                        end
                    end
                    if (&(system_tb.coherent_program.pair.DUT.CPU.halted[1:0] &
                            system_tb.coherent_program.pair.DUT.CPU.flushed[1:0])) begin
                        check_results();
                        $finish;
                    end
                    if (cycles >= max_cycles) begin
                        diagnostics();
                        $fatal(1, "All-hart halt timeout after %0d cycles", cycles);
                    end
                end
            end

            for (genvar hart = 0; hart < NUM_HARTS; hart++) begin : retirement_monitor
                localparam word_t STACK_TOP = memory_map_pkg::RAM_BASE + `PRISM_RAM_BYTES - hart * STACK_BYTES;
                // The lowest stack reserves its bottom 16 bytes for ROM diagnostics.
                localparam word_t STACK_BOTTOM = STACK_TOP - STACK_BYTES + (hart == NUM_HARTS - 1 ? 16 : 0);
                always @(negedge tile_clk[hart]) begin
                    #2;
                    if (n_rst && system_tb.coherent_program.pair.DUT.CPU.reports[hart].retired[0].valid &&
                        !system_tb.coherent_program.pair.DUT.CPU.reports[hart].retired[0].trap) begin
                        if (retired[hart] == 0) begin
                            assert (system_tb.coherent_program.pair.DUT.CPU.reports[hart].retired[0].pc == memory_map_pkg::BOOT_ROM_BASE)
                            else begin
                                $fatal(1, "Hart %0d starts at a different reset PC", hart);
                            end
                        end
                        retired[hart]++;
                        last_instruction[hart] = system_tb.coherent_program.pair.DUT.CPU.reports[hart].retired[0].instruction;
                        last_pc[hart] = system_tb.coherent_program.pair.DUT.CPU.reports[hart].retired[0].pc;
                        last_retirement_cycle[hart] = cycles;
                        if (system_tb.coherent_program.pair.DUT.CPU.reports[hart].retired[0].pc == main_pc) begin
                            main_entries[hart]++;
                            assert (hart == 0)
                            else begin
                                $fatal(1, "Secondary executes main");
                            end
                        end
                        if (system_tb.coherent_program.pair.DUT.CPU.reports[hart].retired[0].pc == handler_pc) begin
                            handler_entries[hart]++;
                            assert (handler_entries[hart] <= wake_sets[hart])
                            else begin
                                $fatal(1, "Handler entry without MSIP set on hart %0d", hart);
                            end
                        end
                        if (system_tb.coherent_program.pair.DUT.CPU.reports[hart].retired[0].rd_write &&
                                system_tb.coherent_program.pair.DUT.CPU.reports[hart].retired[0].rd == 2) begin
                            // Check every SP write from the initial per-hart top.
                            if (system_tb.coherent_program.pair.DUT.CPU.reports[hart].retired[0].rd_value == STACK_TOP) begin
                                stack_installed[hart] = 1;
                            end
                            if (stack_installed[hart]) begin
                                assert (system_tb.coherent_program.pair.DUT.CPU.reports[hart].retired[0].rd_value <= STACK_TOP &&
                                    system_tb.coherent_program.pair.DUT.CPU.reports[hart].retired[0].rd_value >= STACK_BOTTOM)
                                else begin
                                    $fatal(1, "Hart %0d stack leaves its region: %08x", hart,
                                        system_tb.coherent_program.pair.DUT.CPU.reports[hart].retired[0].rd_value);
                                end
                            end
                        end
                        if (system_tb.coherent_program.pair.DUT.CPU.reports[hart].retired[0].halt) begin
                            halt_cycle[hart] = cycles;
                        end
                    end
                end
            end
        `undef H0
        `undef H1
        `undef C0
        `undef C1
        `undef BUS
        end
`endif
`endif
`endif
`endif
`endif
        else begin : unsupported_hart_count
            initial begin
                $fatal(1, "coherent_program CHECK_FIXTURE=1 requires at least two coherent tiles, each with a line-allocating data cache that its core manifest names in data_cache_instance");
            end
        end
`else
        initial begin
            $fatal(1, "coherent_program requires a coherent tile array");
        end
`endif
`else
        initial begin
            $fatal(1, "coherent_program requires a coherent tile array");
        end
`endif
