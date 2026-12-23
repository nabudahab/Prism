// A system receives test-port requests across memory reservations and reset.
// The CPU stays in reset during the latency checks. Check address decoding,
// reset suppression and ROM execution after release.
// Run: make sim configs/base.toml BENCH=system_tb CASE=directed

            bit case_done = 0;
            bit checking_boot = 0;
            assign done[0] = case_done;
            import riscv_pkg::*;
            import memory_bus_pkg::*;
            import memory_map_pkg::*;
            `include "soc_peripheral_layout.vh"
            logic clk = 0;
            logic n_rst = 0;
            always #5 clk = !clk;
            memory_port_if test_port();
            mmio_if mmio();
            assign system_tb.directed.bus_address.mmio.ready = 0;
            assign system_tb.directed.bus_address.mmio.error = 1;
            assign system_tb.directed.bus_address.mmio.read_data = 0;
            logic [31:0] debug_data;
            system #(.MEM_INIT_FILE(""),.ENABLE_SERIAL(0)) DUT (
                `include "soc_default_connections.vh"
                .clk(clk), .n_rst(n_rst), .test_port(test_port), .halted(),
                .dbg_addr('0), .dbg_write(1'b0), .dbg_data_in('0), .dbg_data_out(debug_data), .mmio(mmio)
            );

            // ENABLE_SERIAL=0 removes exactly the gated ranges from internal decode.
            function automatic bit installed(input word_t address);
                for (int device = 0; device < PERIPHERAL_COUNT; device++) begin
                    if (!PERIPHERAL_SERIAL_GATED[device] &&
                        address >= PERIPHERAL_BASES[device] &&
                        address - PERIPHERAL_BASES[device] < PERIPHERAL_BYTES[device]) begin
                        return 1;
                    end
                end
                return 0;
            endfunction

            function automatic bit unmapped(input word_t address);
                return !(address - RAM_BASE < soc_config_pkg::RAM_BYTES ||
                    address - BOOT_ROM_BASE < soc_config_pkg::BOOT_ROM_BYTES || installed(address));
            endfunction

            task automatic transaction(input word_t address,
                input bit writing,
                input word_t value,
                input int expected_edges = 0);
                bit done;
                int edges;
                @(negedge clk);
                system_tb.directed.bus_address.test_port.address = address & 32'hffff_fff8;
                system_tb.directed.bus_address.test_port.byte_enable = test_word_lanes(address);
                system_tb.directed.bus_address.test_port.operation = writing ? MEMORY_WRITE : MEMORY_READ;
                system_tb.directed.bus_address.test_port.valid = 1'b1;
                system_tb.directed.bus_address.test_port.write_data = {value, value};
                done = 0;
                edges = 0;
                for (int cycle = 0; cycle < 20; cycle++) begin
                    @(posedge clk);
                    edges++;
                    if (system_tb.directed.bus_address.test_port.complete && !system_tb.directed.bus_address.test_port.error) begin
                        if (!writing) begin
                            assert (test_read_word(address, system_tb.directed.bus_address.test_port.read_data) === value)
                                else begin
                                    $fatal(1, "Fabric data at %08x: %08x != %08x", address, test_read_word(address, system_tb.directed.bus_address.test_port.read_data), value);
                                end
                        end
                        done = 1;
                        break;
                    end
                end
                assert (done)
                    else begin
                        $fatal(1, "Fabric did not complete %08x", address);
                    end
                if (expected_edges != 0) begin
                    assert (edges == expected_edges)
                    else begin
                        $fatal(1, "Completion latency at %08x: %0d != %0d", address, edges, expected_edges);
                    end
                end
                @(negedge clk);
                system_tb.directed.bus_address.test_port.valid = 1'b0;
            endtask

            task automatic rejected(input word_t address,
                input bit writing);
                bit registers;
                // Storage and address errors complete at the router's own second
                // edge. A register access has no fixed latency, so only a bound applies.
                registers = address >= MMIO_BASE && address <= MMIO_LAST;
                @(negedge clk);
                system_tb.directed.bus_address.test_port.address = address & 32'hffff_fff8;
                system_tb.directed.bus_address.test_port.byte_enable = test_word_lanes(address);
                system_tb.directed.bus_address.test_port.operation = writing ? MEMORY_WRITE : MEMORY_READ;
                system_tb.directed.bus_address.test_port.valid = 1'b1;
                system_tb.directed.bus_address.test_port.write_data = 64'hdead_beef_dead_beef;
                @(posedge clk);
                assert (!system_tb.directed.bus_address.test_port.complete)
                else begin
                    $fatal(1, "Error completes before its response edge: %08x", address);
                end
                @(posedge clk);
                for (int cycle = 0; registers && cycle < 20 &&
                    !system_tb.directed.bus_address.test_port.complete; cycle++) begin
                    @(posedge clk);
                end
                assert (system_tb.directed.bus_address.test_port.complete && system_tb.directed.bus_address.test_port.error &&
                    !system_tb.directed.bus_address.DUT.physical_ramif.valid)
                else begin
                    $fatal(1, "Invalid address reaches memory or misses registered error: %08x", address);
                end
                @(negedge clk);
                system_tb.directed.bus_address.test_port.valid = 1'b0;
            endtask

            initial begin
                // Hold the CPU in reset while measuring uncontended router latency.
                system_tb.directed.bus_address.test_port.valid = 1'b0;
                system_tb.directed.bus_address.test_port.address = '0;
                system_tb.directed.bus_address.test_port.write_data = '0;
                system_tb.directed.bus_address.test_port.byte_enable = '0;
                system_tb.directed.bus_address.test_port.operation = MEMORY_READ;
                repeat (2) begin
                    @(negedge clk);
                end

                @(posedge clk);
                assert (!system_tb.directed.bus_address.DUT.physical_ramif.valid && !system_tb.directed.bus_address.test_port.complete)
                    else begin
                        $fatal(1, "Quiescent reset master reached RAM");
                    end
                @(negedge clk);
                force system_tb.directed.bus_address.DUT.cpu_n_rst = 1'b0;
                n_rst = 1;
                wait (system_tb.directed.bus_address.DUT.bus_n_rst && system_tb.directed.bus_address.DUT.ram_n_rst && system_tb.directed.bus_address.DUT.rom_n_rst);
                repeat (3) begin
                    @(negedge clk);
                end
                // Exercise storage boundaries and internal decode with serial devices gated.
                transaction(RAM_BASE + 0, 1, 32'h1122_3344, 3);
                transaction(RAM_BASE + 4, 1, 32'h5566_7788);
                transaction(RAM_BASE + 0, 0, 32'h1122_3344, 2);
                transaction(RAM_BASE + 4, 0, 32'h5566_7788);
                transaction(RAM_BASE + soc_config_pkg::RAM_BYTES - 4, 1, 32'h1234_5678);
                transaction(RAM_BASE + soc_config_pkg::RAM_BYTES - 4, 0, 32'h1234_5678);
                if (unmapped(RAM_BASE + soc_config_pkg::RAM_BYTES)) begin
                    rejected(RAM_BASE + soc_config_pkg::RAM_BYTES, 1);
                end
                if (unmapped(RAM_LAST - 7)) begin
                    rejected(RAM_LAST - 7, 0);
                end
                rejected(BOOT_ROM_BASE, 1);
                if (unmapped(BOOT_ROM_BASE + soc_config_pkg::BOOT_ROM_BYTES)) begin
                    rejected(BOOT_ROM_BASE + soc_config_pkg::BOOT_ROM_BYTES, 0);
                end
                rejected(BOOT_ROM_LAST - 7, 1);
                if (unmapped(BOOT_ROM_LAST + 1)) begin
                    rejected(BOOT_ROM_LAST + 1, 1);
                end
                // Each reserved slot supplies a rejected address unless an installed
                // range covers it. This expected decode comes from generated metadata,
                // independently of the DUT's responses.
                begin
                    word_t reserved_slots[7];
                    reserved_slots = '{SYSCTRL_BASE, TIMER_BASE, IRQ_BASE, GPIO_A_BASE, UART_BASE, SPI_BASE, I2C_BASE};
                    foreach (reserved_slots[slot]) begin
                        if (!installed(reserved_slots[slot])) begin
                            rejected(reserved_slots[slot], 0);
                        end
                    end
                end
                for (int device = 0; device < PERIPHERAL_COUNT; device++) begin
                    word_t base;
                    logic [32:0] range_end;
                    base = PERIPHERAL_BASES[device];
                    range_end = {1'b0, base} + {1'b0, PERIPHERAL_BYTES[device]};
                    if (PERIPHERAL_SERIAL_GATED[device]) begin
                        rejected(base, 0);
                    end
                    else begin
                        // These standard ABIs have deterministic reset registers or
                        // a timer compare register the bench can write and read back.
                        case (PERIPHERAL_ABIS[device])
                            "prism_timer_registers_v1": begin
                                transaction(base + 8, 1, 32'h1234_5678);
                                transaction(base + 8, 0, 32'h1234_5678);
                            end

                            "prism_irq_registers_v1": begin
                                transaction(base + 4, 0, 0);
                                transaction(base + 'h1c, 0, 0);
                                transaction(base + 'h20, 1, 1);
                                transaction(base + 'h1c, 0, 1);
                                assert (system_tb.directed.bus_address.DUT.core_software_irq[0])
                                else begin
                                    $fatal(1, "MSIP fails to reach hart 0");
                                end
                                transaction(base + 'h24, 1, 1);
                                transaction(base + 'h1c, 0, 0);
                                rejected(base + 'h28, 0);
                            end

                            "prism_gpio_registers_v1": begin
                                rejected(base, 1);
                            end

                            "prism_i2c32_registers_v2", "prism_watchdog32_registers_v1",
                            "prism_pwm_mixed_registers_v1": begin
                                transaction(base + 24, 0, 0);
                            end

                            "prism_adc32_registers_v1": begin
                                transaction(base + 16, 0, 0);
                            end

                            "prism_dma32_registers_v3": begin
                                transaction(base + 'h40, 0, 0); // IRQ_ENABLE resets masked.
                                for (int channel = 0; channel < 2; channel++) begin
                                    word_t registers;
                                    registers = base + 32'(channel * 'h20);
                                    transaction(registers + 'h10, 0, 0);
                                    transaction(registers, 1, RAM_BASE);
                                    transaction(registers, 0, RAM_BASE);
                                    transaction(registers + 4, 1, RAM_BASE + 'h100);
                                    transaction(registers + 4, 0, RAM_BASE + 'h100);
                                    transaction(registers + 8, 1, 0);
                                    // ENABLE with COUNT=0 completes immediately and latches DONE.
                                    transaction(registers + 'hc, 1, 1);
                                    transaction(registers + 'h10, 0, 2);
                                    transaction(base + 'h44, 0, 32'(1 << channel));
                                    transaction(registers + 'h10, 1, 2);
                                    transaction(registers + 'h10, 0, 0);
                                    transaction(base + 'h44, 0, 0);
                                end
                                rejected(base + 'h14, 0);
                            end

                            default: begin
                            end
                        endcase
                    end
                    if (!range_end[32] && unmapped(word_t'(range_end))) begin
                        rejected(word_t'(range_end), 0);
                    end
                end
                if (unmapped(32'hffff_fff8)) begin
                    rejected(32'hffff_fff8, 1);
                end
                // Rejected accesses must preserve RAM and the read-only boot contents.
                transaction(RAM_BASE + 0, 0, 32'h1122_3344, 2);
                transaction(RAM_BASE + 4, 0, 32'h5566_7788);
                transaction(BOOT_ROM_BASE, 0, 32'h0000_006f, 3); // jal x0,0: park at the ROM entry
                transaction(BOOT_ROM_BASE + soc_config_pkg::BOOT_ROM_BYTES - 4, 0, 32'h0000_0013); // addi x0,x0,0: default ROM NOP

                if (!CHECK_RETIREMENT) begin
                    // FENCE makes cached signature stores visible in backing RAM,
                    // providing an execution result without retirement observations.
                    system_tb.directed.bus_address.DUT.RAM.poke_word(2, 0);
                    system_tb.directed.bus_address.DUT.ROM.memory.storage[0] = {
                        {RAM_BASE[11:0], 5'd5, 3'b000, 5'd5, 7'b0010011}, // addi t0,t0,%lo(RAM_BASE)
                        ((RAM_BASE + 32'h800) & 32'hfffff000) | 32'h000002b7 // lui t0,%hi(RAM_BASE)
                    };
                    system_tb.directed.bus_address.DUT.ROM.memory.storage[1] = {32'h0062a423, 32'h00100313}; // sw t1,8(t0); addi t1,x0,1
                    system_tb.directed.bus_address.DUT.ROM.memory.storage[2] = {32'h0000006f, 32'h0ff0000f}; // jal x0,0; fence iorw,iorw
                end

                // Reset the CPU and its caches before handing it the bus.
                @(negedge clk);
                n_rst = 0;
                release system_tb.directed.bus_address.DUT.cpu_n_rst;
                repeat (4) begin
                    @(negedge clk);
                end

                checking_boot = 1'b1;
                n_rst = 1;
            end

            int boot_retirements = 0;
            always @(negedge clk) begin
                if (n_rst && checking_boot && !case_done) begin
                    #1;
                    for (int lane = 0; lane < $size(system_tb.directed.bus_address.DUT.CPU.reports[0].retired); lane++) begin
                        if (CHECK_RETIREMENT && system_tb.directed.bus_address.DUT.CPU.reports[0].retired[lane].valid) begin
                            assert (system_tb.directed.bus_address.DUT.CPU.reports[0].retired[lane].pc == BOOT_ROM_BASE &&
                                system_tb.directed.bus_address.DUT.CPU.reports[0].retired[lane].instruction == 32'h0000_006f)
                                else begin
                                    $fatal(1, "CPU did not execute the default ROM park loop");
                                end
                            boot_retirements++;
                        end
                    end
                    if ((CHECK_RETIREMENT && boot_retirements >= 4) ||
                        (!CHECK_RETIREMENT && system_tb.directed.bus_address.DUT.RAM.inspect_word(2) == 1)) begin
                        $display("PASS: configured RAM/ROM decode, ROM write rejection, and ROM reset execution");
                        case_done = 1;
                    end
                end
            end
            initial begin
                #100000;
                if (!case_done) begin
                    $fatal(1, "System address/boot test timeout");
                end
            end
