// CASE="coherent_program", CHECK_FIXTURE=0: a complete SoC boots the supplied
// ROM/MSIP application and checks its multihart.h report after halt and drain.
// Harts in PRISM_RETIREMENT_HARTS must also retire and report their halt.
// The fabric runs at 100 MHz and each tile on the clock TILE_HALF_PS selects;
// ASYNC_PERIPHERALS=1 selects a 71.4-MHz device clock, and a nonzero
// DMA_HALF_PS moves the DMA alone to a clock of that half-period.
// DMA_UART_LOOPBACK checks eight 8N1 frames at 64 device clocks per bit;
// DMA_RESET_TEST interrupts a stalled cacheable write before serial traffic.
// +TRACE writes every hart's retirement records for a Spike comparison
// (system_tb_retirement_trace.svh); +DUMP writes final RAM after the report check.
// Run: make sim verification/configs/base_peripherals.toml BENCH=system_tb CASE=dma_workload_ram1_async0
            import riscv_pkg::*;
            import datapath_report_pkg::*;
            localparam int REPORT_OFFSET = 'hc000; // multihart.h RAM report ABI.
            localparam int HISTORY = 64;
            logic clk = 0;
            logic peripheral_clk = 0;
            wire device_clk = ASYNC_PERIPHERALS ? peripheral_clk : clk;
            bit dma_reset_checked = 0;
            logic n_rst = 0;
            wire uart_tx;
            wire uart_rx = DMA_UART_LOOPBACK ? uart_tx : 1'b1;
            int uart_frames = 0;
            memory_port_if test_port();
            assign test_port.valid = 1'b0;
            assign test_port.operation = memory_bus_pkg::MEMORY_READ;
            assign test_port.address = '0;
            assign test_port.write_data = '0;
            assign test_port.byte_enable = '0;
            logic halted;
            mmio_if mmio();
            assign mmio.ready = 0;
            assign mmio.error = 1;
            assign mmio.read_data = 0;
            always #5 begin
                clk = !clk;
            end
            if (ASYNC_PERIPHERALS) begin : peripheral_clock
                always #7 begin
                    peripheral_clk = !peripheral_clk;
                end
            end
            `include "system_tb_tile_clocks.svh"
            `include "system_tb_dma_clock.svh"

            system #(.NUM_HARTS(NUM_HARTS), .RESET_PC(memory_map_pkg::BOOT_ROM_BASE),
                .BOOT_ROM_INIT_FILE(BOOT_ROM_INIT_FILE), .ENABLE_APP_RESTART(1),
                .ASYNC_PERIPHERALS(ASYNC_PERIPHERALS), .MEM_INIT_FILE(""), .RAM_LAT(RAM_LAT),
                .ASYNC_TILES(ASYNC_TILES), .ASYNC_DEVICES(ASYNC_DEVICES)) DUT (
                .clk(clk), .n_rst(n_rst), .peripheral_clk(device_clk), .peripheral_n_rst(n_rst),
                .tile_clk(tile_clk), .tile_n_rst({NUM_HARTS{n_rst}}),
                .private_clk({`PRISM_PERIPHERAL_PORTS{dma_clk}}),
                .private_n_rst({`PRISM_PERIPHERAL_PORTS{n_rst}}),
                .test_port(test_port), .halted(halted), .mmio(mmio), .RESTART_APPLICATION(1'b1),
`define PRISM_CONNECT_uart_rx uart_rx
`define PRISM_CONNECT_uart_tx uart_tx
`include "soc_bench_connections.vh"
`undef PRISM_CONNECT_uart_rx
`undef PRISM_CONNECT_uart_tx
                .dbg_addr('0), .dbg_write(1'b0), .dbg_data_in('0), .dbg_data_out(),
                .soft_irq(1'b0), .timer_irq(1'b0), .external_irq(1'b0)
            );

            if (DMA_UART_LOOPBACK) begin : uart_loopback
                localparam int BIT_CLOCKS = 64; // dma_coherent.c DIVIDER: 64 edges per serial bit.
                localparam int FRAME_COUNT = 8;
                logic [7:0] received;
                always begin
                    @(negedge uart_tx);
                    if (n_rst) begin
                        repeat (BIT_CLOCKS / 2) begin
                            @(posedge device_clk);
                        end
                        #1;
                        assert (!uart_tx)
                        else begin
                            $fatal(1, "DMA UART start bit is too short");
                        end
                        for (int bit_index = 0; bit_index < 8; bit_index++) begin
                            repeat (BIT_CLOCKS) begin
                                @(posedge device_clk);
                            end
                            #1;
                            received[bit_index] = uart_tx;
                        end
                        repeat (BIT_CLOCKS) begin
                            @(posedge device_clk);
                        end
                        #1;
                        assert (uart_tx && uart_frames < FRAME_COUNT && received == 8'("a" + uart_frames))
                        else begin
                            $fatal(1, "DMA UART frame %0d byte=%02x stop=%b", uart_frames, received, uart_tx);
                        end
                        uart_frames++;
                    end
                end
            end

            int cycles;
            int max_cycles = 30000000;
            int retired[NUM_HARTS];
            int halt_cycle[NUM_HARTS];
            retirement_t recent[NUM_HARTS][HISTORY];
            int recent_cycle[NUM_HARTS][HISTORY];
            string image_path;
            string dump_path;

            function automatic word_t report_word(input int offset);
                return system_tb.coherent_program.workload.DUT.RAM.inspect_word((REPORT_OFFSET + offset) / 4);
            endfunction

            function automatic string row_name(input int row);
                string name;
                byte character;
                word_t packed_name;
                name = "";
                // multihart.h places 128-byte rows at report byte 256; each
                // mh_row_t begins with a 32-byte, NUL-terminated name.
                for (int index = 0; index < 32; index++) begin
                    packed_name = report_word(256 + row * 128 + (index / 4) * 4);
                    character = 8'(packed_name >> (8 * (index % 4)));
                    if (character == 0) begin
                        break;
                    end
                    name = {name, character};
                end
                return name;
            endfunction

            task automatic diagnostics;
                $display("DIAGNOSTIC cycles=%0d halted=%b flushed=%b", cycles, system_tb.coherent_program.workload.DUT.CPU.halted, system_tb.coherent_program.workload.DUT.CPU.flushed);
                for (int hart = 0; hart < NUM_HARTS; hart++) begin
                    for (int age = HISTORY; age > 0; age--) begin
                        if (retired[hart] >= age) begin
                            $display("TRACE cycle=%0d hart=%0d pc=%08x insn=%08x addr=%08x rm=%x wm=%x read=%08x write=%08x",
                                recent_cycle[hart][(retired[hart] - age) % HISTORY], hart,
                                recent[hart][(retired[hart] - age) % HISTORY].pc,
                                recent[hart][(retired[hart] - age) % HISTORY].instruction,
                                recent[hart][(retired[hart] - age) % HISTORY].memory_address,
                                recent[hart][(retired[hart] - age) % HISTORY].read_mask,
                                recent[hart][(retired[hart] - age) % HISTORY].write_mask,
                                recent[hart][(retired[hart] - age) % HISTORY].read_value,
                                recent[hart][(retired[hart] - age) % HISTORY].write_value);
                        end
                    end
                end
            endtask

            task automatic results;
                int rows;
                int base;
                int stream;
                bit failed;
                // mh_report_t header bytes 0/4/8/12 hold magic/status/kind/rows;
                // 16/20/24 hold hart count, iterations and seed. Its row array has 24 entries.
                // Magic 0x4d485250 spells MHRP; status 0x600d600d means success.
                // Kind 1 reports litmus histograms; kind 2 reports kernel cycle counts.
                rows = int'(report_word(12));
                failed = report_word(0) != 32'h4d485250 || report_word(4) != 32'h600d600d ||
                    report_word(16) != NUM_HARTS || rows < 1 || rows > 24 ||
                    !(report_word(8) inside {1, 2});
                $display("WORKLOAD kind=%0d harts=%0d RAM_LAT=%0d iterations=%0d seed=%08x cycles=%0d",
                    report_word(8), NUM_HARTS, RAM_LAT, report_word(20), report_word(24), cycles);
                for (int row = 0; row < rows && row < 24; row++) begin
                    base = 256 + row * 128;
                    // mh_row_t.participants is at byte 108; rows requiring more harts are skipped.
                    if (report_word(base + 108) > NUM_HARTS) begin
                        $display("SKIP %s: requires %0d harts; SoC has %0d", row_name(row), report_word(base + 108), NUM_HARTS);
                    end
                    else if (report_word(8) == 1) begin
                        // Litmus rows hold bins at 32, forbidden at 96,
                        // allowed outcomes at 112 and completed samples at 116.
                        $write("LITMUS %s samples=%0d forbidden=%0d relaxed=%0d bins=", row_name(row),
                            report_word(base + 116), report_word(base + 96), report_word(base + 112));
                        for (int bin_index = 0; bin_index < 16; bin_index++) begin
                            $write("%0d:%0d ", bin_index, report_word(base + 32 + bin_index * 4));
                        end
                        $display("");
                        failed |= report_word(base + 96) != 0 || report_word(base + 116) != report_word(20);
                    end
                    else begin
                        // Kernel rows hold errors at 96, cycles at 100,
                        // checksum at 104 and completed samples at 116.
                        $display("BENCH %s harts=%0d RAM_LAT=%0d cycles=%0d checksum=%08x errors=%0d",
                            row_name(row), NUM_HARTS, RAM_LAT, report_word(base + 100),
                            report_word(base + 104), report_word(base + 96));
                        failed |= report_word(base + 96) != 0 || report_word(base + 116) != 1 ||
                            report_word(base + 100) == 0;
                    end
                end
                failed |= DMA_RESET_TEST && !dma_reset_checked;
                if (DMA_UART_LOOPBACK) begin
                    $display("DMA UART checked %0d ordered loopback frames", uart_frames);
                    failed |= uart_frames != 8;
                end
                // A hart outside PRISM_RETIREMENT_HARTS reports no retirements;
                // the SoC's halted output covers its terminal WFI.
                for (int hart = 0; hart < NUM_HARTS; hart++) begin
                    if (((`PRISM_RETIREMENT_HARTS >> hart) & 1) != 0) begin
                        $display("HART %0d retired=%0d halt_cycle=%0d", hart, retired[hart], halt_cycle[hart]);
                        failed |= retired[hart] == 0 || halt_cycle[hart] == 0;
                    end
                    else begin
                        $display("HART %0d halted without a retirement stream", hart);
                    end
                end
                if (dump_path != "") begin
                    stream = $fopen(dump_path, "w");
                    assert (stream != 0)
                    else begin
                        $fatal(1, "Cannot open workload RAM dump");
                    end
                    for (int index = 0; index < soc_config_pkg::RAM_BYTES / 4; index++) begin
                        $fdisplay(stream, "%08x", system_tb.coherent_program.workload.DUT.RAM.inspect_word(index));
                    end
                    $fclose(stream);
                end
                if (failed) begin
                    // The failure triplet occupies bytes 28/32/36. Per-hart
                    // timing pairs at 40/44 and observed pairs at 72/76 have an 8-byte stride.
                    $display("FIRST_FAILURE test=%0d iteration=%0d outcome=%0d", report_word(28), report_word(32), report_word(36));
                    for (int hart = 0; hart < NUM_HARTS; hart++) begin
                        $display("SAMPLE hart=%0d start=%0d end=%0d r0=%0d r1=%0d", hart,
                            report_word(40 + hart * 8), report_word(44 + hart * 8),
                            report_word(72 + hart * 8), report_word(76 + hart * 8));
                    end
                    diagnostics();
                    $fatal(1, "FAIL coherent workload status=%08x", report_word(4));
                end
                retirement_trace_finish();
                $display("PASS system_tb CASE=coherent_program CHECK_FIXTURE=0");
            endtask

            initial begin
                assert (NUM_HARTS >= 1 && NUM_HARTS <= 4 && soc_config_pkg::RAM_BYTES >= 65536)
                else begin
                    $fatal(1, "Workload ABI requires 1..4 harts and at least 64 KiB RAM");
                end
                if (!$value$plusargs("IMAGE=%s", image_path)) begin
                    $fatal(1, "Supply a multihart application as PROGRAM or IMAGE");
                end
                void'($value$plusargs("MAX_CYCLES=%d", max_cycles));
                max_cycles *= TILE_CYCLE_SCALE;
                void'($value$plusargs("DUMP=%s", dump_path));
                #1;
                system_tb.coherent_program.workload.DUT.RAM.load_image(image_path);
                assert (system_tb.coherent_program.workload.DUT.RAM.inspect_word(3) <= memory_map_pkg::RAM_BASE + REPORT_OFFSET)
                else begin
                    $fatal(1, "Application BSS overlaps the workload report");
                end
            end

            // Reset has a process without delays: the end of a delay makes Verilator
            // evaluate the logic behind every signal that the delayed process drives.
            initial begin
                repeat (4) begin
                    @(negedge clk);
                end
                n_rst = 1;
            end

            if (DMA_RESET_TEST) begin : reset_trial
                initial begin
                    wait (n_rst);
                    do begin
                        @(negedge clk);
                    end while (!(system_tb.coherent_program.workload.DUT.masters[`BENCH_DMA_MASTER_INDEX].valid &&
                        system_tb.coherent_program.workload.DUT.masters[`BENCH_DMA_MASTER_INDEX].write &&
                        !system_tb.coherent_program.workload.DUT.masters[`BENCH_DMA_MASTER_INDEX].ready &&
                        memory_map_pkg::is_cacheable(system_tb.coherent_program.workload.DUT.masters[`BENCH_DMA_MASTER_INDEX].address)));
                    assert (uart_frames == 0)
                    else begin
                        $fatal(1, "DMA reset trial must precede UART traffic");
                    end
                    n_rst = 0;
                    #1;
                    assert (!system_tb.coherent_program.workload.DUT.fabric_n_rst &&
                        !system_tb.coherent_program.workload.DUT.master_requests[`BENCH_DMA_MASTER_INDEX].n_rst &&
                        !system_tb.coherent_program.workload.DUT.master_requests[`BENCH_DMA_MASTER_INDEX].valid &&
                        !system_tb.coherent_program.workload.DUT.masters[`BENCH_DMA_MASTER_INDEX].valid)
                    else begin
                        $fatal(1, "Complete SoC reset leaves a DMA request or completion");
                    end
                    repeat (5) begin
                        @(negedge clk);
                    end
                    dma_reset_checked = 1;
                    n_rst = 1;
                    $display("COVER complete SoC reset interrupted a cacheable DMA write");
                end
            end

`define PRISM_TRACE_REPORTS system_tb.coherent_program.workload.DUT.CPU.reports
`include "system_tb_retirement_trace.svh"
`undef PRISM_TRACE_REPORTS

            for (genvar hart = 0; hart < NUM_HARTS; hart++) begin : monitor
                always @(negedge tile_clk[hart]) begin
                    #2; // after retirement_trace_monitor samples this edge at 1 ns
                    for (int lane = 0; lane < $size(system_tb.coherent_program.workload.DUT.CPU.reports[hart].retired); lane++) begin
                        automatic datapath_report_pkg::retirement_t entry =
                            system_tb.coherent_program.workload.DUT.CPU.reports[hart].retired[lane];
                        if (n_rst && entry.valid && !entry.trap) begin
                            recent[hart][retired[hart] % HISTORY] = entry;
                            recent_cycle[hart][retired[hart] % HISTORY] = cycles;
                            retired[hart]++;
                            if (entry.halt) begin
                                halt_cycle[hart] = cycles;
                            end
                            if (cycles >= TRACE_START && cycles < TRACE_START + TRACE_CYCLES) begin
                                $display("TRACE cycle=%0d hart=%0d pc=%08x insn=%08x addr=%08x rm=%x wm=%x read=%08x write=%08x",
                                    cycles, hart, entry.pc, entry.instruction, entry.memory_address, entry.read_mask,
                                    entry.write_mask, entry.read_value, entry.write_value);
                            end
                        end
                    end
                end
            end

            // A tile on its own clock can fall after the fabric. results() closes the
            // trace 3 ns after the fabric's falling edge, so the trace also holds what
            // such a tile publishes for a falling edge up to 2 ns after the fabric's.
            always @(negedge clk) begin
                #3;
                if (n_rst) begin
                    cycles++;
                    if (halted) begin
                        results();
                        $finish;
                    end
                    if (cycles >= max_cycles) begin
                        diagnostics();
                        $fatal(1, "All-hart workload timeout after %0d cycles", cycles);
                    end
                end
            end
