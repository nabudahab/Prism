// A system boots runner-built ROM and RAM images with a modeled MMIO target. Check
// completion and the selected program signatures.
// Run: make sim configs/base.toml BENCH=system_tb CASE=boot

            bit case_done = 0;
            assign done[3] = case_done;
            import memory_bus_pkg::*;
            import soc_config_pkg::*;
            import memory_map_pkg::*;
            logic clk = 0;
            logic n_rst = 1;
            always #5 clk = !clk;
            memory_port_if test_port();
            logic halted;
            mmio_if mmio();
            logic [31:0] debug_data;
            logic [31:0] gpio_value;
            int uart_tx_count;
            int uart_rx_count;
            int spi_count;
            int i2c_count;
            logic [7:0] uart_last_tx;
            logic [7:0] spi_result;
            logic [7:0] i2c_result;
            system #(.MEM_INIT_FILE(TEST_PERIPHERALS ? MMIO_INIT_FILE : MEM_INIT_FILE),
                .BOOT_ROM_INIT_FILE(BOOT_ROM_INIT_FILE), .ENABLE_MMIO(TEST_PERIPHERALS),.ENABLE_SERIAL(0)) DUT (
                .clk(clk), .n_rst(n_rst), .test_port(test_port), .halted(halted),
                .dbg_addr(soc_config_pkg::RAM_DEBUG_ADDR_W'('h400)), .dbg_write(1'b0), .dbg_data_in('0),
                `include "soc_default_connections.vh"
                .dbg_data_out(debug_data), .mmio(mmio)
            );
            mmio_device_model devices(mmio, gpio_value, uart_tx_count, uart_rx_count,
                spi_count, i2c_count, uart_last_tx, spi_result, i2c_result);
            initial begin
                if (BOOT_ROM_INIT_FILE == "" || (TEST_PERIPHERALS ? MMIO_INIT_FILE : MEM_INIT_FILE) == "") begin
                    $fatal(1, "Set the ROM and RAM image parameters to this SoC's fixture images");
                end
            end
            initial begin
                system_tb.directed.boot.test_port.valid = 1'b0;
                system_tb.directed.boot.test_port.operation = memory_bus_pkg::MEMORY_READ;
                system_tb.directed.boot.test_port.address = '0;
                system_tb.directed.boot.test_port.write_data = '0;
                system_tb.directed.boot.test_port.byte_enable = '0;
                #1;
                n_rst = 0;
                repeat (4) begin
                    @(negedge clk);
                end

                n_rst = 1;
            end

            int cpu_cycles = 0;
            int retired = 0;
            bit saw_rom = 0;
            bit saw_ram = 0;
            bit saw_rom_data = 0;
            string dump_file;
            always @(negedge clk) begin
                if (n_rst && !case_done) begin
                    #1;
                    cpu_cycles++;
                    if ($test$plusargs("TRACE")) begin
                        $display("cycle=%0d retired_pc=%08x bus_addr=%08x complete=%b count=%0d",
                            cpu_cycles, system_tb.directed.boot.DUT.CPU.reports[0].retired[0].pc, system_tb.directed.boot.DUT.ramif.address, system_tb.directed.boot.DUT.ramif.complete, retired);
                        for (int lane = 0; lane < $size(system_tb.directed.boot.DUT.CPU.reports[0].retired); lane++) begin
                            $display("lane=%0d retired=%0d pc=%08x", lane,
                                system_tb.directed.boot.DUT.CPU.reports[0].retired[lane].valid, system_tb.directed.boot.DUT.CPU.reports[0].retired[lane].pc);
                        end
                    end
                    assert (!system_tb.directed.boot.DUT.ramif.error)
                        else begin
                            $fatal(1, "Bus error at %08x mask=%02x. MMIO tests need D-cache bypass and exact access masks.",
                        system_tb.directed.boot.DUT.ramif.address, system_tb.directed.boot.DUT.ramif.byte_enable);
                        end
                    for (int lane = 0; lane < $size(system_tb.directed.boot.DUT.CPU.reports[0].retired); lane++) begin
                        if (system_tb.directed.boot.DUT.CPU.reports[0].retired[lane].valid) begin
                            if (retired == 0) begin
                                assert (system_tb.directed.boot.DUT.CPU.reports[0].retired[lane].pc == BOOT_ROM_BASE)
                                    else begin
                                        $fatal(1, "First instruction did not execute at ROM base: pc=%08x insn=%08x",
                                    system_tb.directed.boot.DUT.CPU.reports[0].retired[lane].pc, system_tb.directed.boot.DUT.CPU.reports[0].retired[lane].instruction);
                                    end
                            end
                            retired++;
                            if (system_tb.directed.boot.DUT.CPU.reports[0].retired[lane].pc >= BOOT_ROM_BASE &&
                                system_tb.directed.boot.DUT.CPU.reports[0].retired[lane].pc <= BOOT_ROM_LAST) begin
                                saw_rom = 1;
                            end
                            if (system_tb.directed.boot.DUT.CPU.reports[0].retired[lane].pc >= RAM_BASE &&
                                system_tb.directed.boot.DUT.CPU.reports[0].retired[lane].pc-RAM_BASE < RAM_BYTES) begin
                                saw_ram = 1;
                            end
                            if (system_tb.directed.boot.DUT.CPU.reports[0].retired[lane].memory_completed &&
                                system_tb.directed.boot.DUT.CPU.reports[0].retired[lane].read_mask != 0 &&
                                system_tb.directed.boot.DUT.CPU.reports[0].retired[lane].memory_address >= BOOT_ROM_BASE &&
                                system_tb.directed.boot.DUT.CPU.reports[0].retired[lane].memory_address <= BOOT_ROM_LAST) begin
                                saw_rom_data = 1;
                            end
                        end
                    end
                    if (system_tb.directed.boot.halted) begin
                        assert (!CHECK_RETIREMENT || (saw_rom && saw_ram))
                            else begin
                                $fatal(1, "CPU must execute ROM then RAM");
                            end
                        // Signature words at RAM + 0x1000 record the first ROM instruction,
                        // ROM data and completion; word 0x404 records byte/halfword
                        // preservation. The endpoint check follows the installed capacity.
                        if (CHECK_FIXTURE) begin
                            assert ((!CHECK_RETIREMENT || saw_rom_data) && system_tb.directed.boot.DUT.RAM.inspect_word(14'h400) == 32'hb007_c0de)
                                else begin
                                    $fatal(1, "ROM data read/boot signature failed");
                                end
                            if (TEST_PERIPHERALS) begin
                                assert (system_tb.directed.boot.DUT.RAM.inspect_word(14'h402) == 32'h600d_cafe &&
                                    gpio_value == 32'hbbcc_aa44 && uart_tx_count == 1 && uart_rx_count == 2 &&
                                    uart_last_tx == 8'h41 && spi_count == 1 && spi_result == 8'hc3 &&
                                    i2c_count == 1 && i2c_result == 8'hcc)
                                    else begin
                                        $fatal(1, "CPU peripheral checks failed or device side effects were duplicated");
                                    end
                            end
                            else begin
                                assert (system_tb.directed.boot.DUT.RAM.inspect_word(14'h401) == 32'h600d_cafe &&
                                    system_tb.directed.boot.DUT.RAM.inspect_word(14'h404) == 32'hbbcc_aa44 &&
                                    system_tb.directed.boot.DUT.RAM.inspect_word(RAM_BYTES / 4 - 1) == 32'h89ab_cdef)
                                    else begin
                                        $fatal(1, "CPU RAM/subword/last-word checks failed");
                                    end
                            end
                        end
                        // Optional full RAM dump, using $readmemh word-index addressing.
                        if ($value$plusargs("DUMP=%s", dump_file)) begin
                            int stream;
                            stream = $fopen(dump_file, "w");
                            if (stream == 0) begin
                                $fatal(1, "Cannot open RAM dump");
                            end
                            for (int i = 0; i < RAM_BYTES/4; i++) begin
                                $fdisplay(stream, "%08x", system_tb.directed.boot.DUT.RAM.inspect_word(i));
                            end

                            $fclose(stream);
                        end

                        case_done = 1;
                    end
                    if (!case_done) begin
                        assert (cpu_cycles < MAX_CPU_CYCLES)
                            else begin
                                $fatal(1, "CPU timeout at bus address %08x", system_tb.directed.boot.DUT.ramif.address);
                            end
                    end
                end
            end
