// The system pin fixture repeats boot after reset. Check synchronization and the program
// result on both boots.
// Run: make sim configs/base.toml BENCH=system_tb CASE=fpga

            bit case_done = 0;
            assign done[4] = case_done;
            import memory_map_pkg::*;
            logic CLK_100MHZ = 0;
            logic CPU_RESETN = 1;
            logic [7:0] led;
            logic uart_rx=1;
            logic spi_miso=0;
            logic uart_tx;
            logic spi_mosi;
            logic spi_sck;
            logic spi_cs_n;
            always #5 CLK_100MHZ = !CLK_100MHZ;
            if (1) begin : DUT
                localparam logic [31:0] RESET_PC = memory_map_pkg::BOOT_ROM_BASE;
                localparam logic [soc_config_pkg::RAM_DEBUG_ADDR_W-1:0] DEBUG_WORD_ADDRESS = 'h400;
                // Asynchronous assertion, synchronous release of CPU_RESETN on CLK_100MHZ.
                // The configuration-time zero holds reset from power-up.
                (* ASYNC_REG = "TRUE" *) logic [1:0] reset_release = 0;

                always_ff @(posedge CLK_100MHZ or negedge CPU_RESETN) begin
                    if (!CPU_RESETN) begin
                        reset_release <= 0;
                    end
                    else begin
                        reset_release <= {reset_release[0], 1'b1};
                    end
                end

                wire n_rst = reset_release[1];
                memory_port_if test_port();
                logic halted;
                mmio_if mmio();
                logic [31:0] debug_data;
                assign test_port.valid = 1'b0;
                assign test_port.operation = memory_bus_pkg::MEMORY_READ;
                assign test_port.address = '0;
                assign test_port.write_data = '0;
                assign test_port.byte_enable = '0;
                // The unused external target completes each request with an MMIO error.
                assign mmio.ready = 1;
                assign mmio.error = 1;
                assign mmio.read_data = 0;
            `define PRISM_CONNECT_uart_rx uart_rx
            `define PRISM_CONNECT_uart_tx uart_tx
            `define PRISM_CONNECT_spi_miso spi_miso
            `define PRISM_CONNECT_spi_mosi spi_mosi
            `define PRISM_CONNECT_spi_sck spi_sck
            `define PRISM_CONNECT_spi_cs_n spi_cs_n
                system #(.MEM_INIT_FILE(MEM_INIT_FILE), .BOOT_ROM_INIT_FILE(BOOT_ROM_INIT_FILE),
                    .RESET_PC(RESET_PC),
                    .ENABLE_MMIO(0), .ASYNC_PERIPHERALS(1)) SYS (
                    .clk(CLK_100MHZ), .n_rst(n_rst),
                    .peripheral_clk(CLK_100MHZ), .peripheral_n_rst(n_rst), .soft_irq(1'b0), .timer_irq(1'b0), .external_irq(1'b0), .RESTART_APPLICATION(1'b0), .test_port(test_port), .halted(halted),
            `include "soc_default_connections.vh"
                    .dbg_addr(DEBUG_WORD_ADDRESS), .dbg_write(1'b0), .dbg_data_in('0),
                    .dbg_data_out(debug_data), .mmio(mmio)
                );
            `undef PRISM_CONNECT_uart_rx
            `undef PRISM_CONNECT_uart_tx
            `undef PRISM_CONNECT_spi_miso
            `undef PRISM_CONNECT_spi_mosi
            `undef PRISM_CONNECT_spi_sck
            `undef PRISM_CONNECT_spi_cs_n

                assign led = {halted, debug_data[6:0]};
            end
            initial begin
                if (BOOT_ROM_INIT_FILE == "" || MEM_INIT_FILE == "") begin
                    $fatal(1, "Set the ROM and RAM image parameters to this SoC's fixture images");
                end
            end
            int retired = 0;
            always @(negedge CLK_100MHZ) begin
                if (system_tb.directed.fpga.DUT.n_rst && !case_done) begin
                    #1;
                    for (int lane = 0; lane < $size(system_tb.directed.fpga.DUT.SYS.CPU.reports[0].retired); lane++) begin
                        if (system_tb.directed.fpga.DUT.SYS.CPU.reports[0].retired[lane].valid) begin
                            if (retired == 0) begin
                                assert (system_tb.directed.fpga.DUT.SYS.CPU.reports[0].retired[lane].pc == BOOT_ROM_BASE)
                                    else begin
                                        $fatal(1, "FPGA wrapper did not boot from ROM");
                                    end
                            end
                            retired++;
                        end
                    end
                end
            end
            initial begin
                // Assert the external reset after startup so CPU_RESETN has a falling
                // edge through the synchronizer into CPU and RAM.
                repeat (3) begin
                    @(negedge CLK_100MHZ);
                end

                CPU_RESETN = 0;
                repeat (3) begin
                    @(negedge CLK_100MHZ);
                end

                for (int boot = 0; boot < 2; boot++) begin
                    CPU_RESETN = 1;
                    @(negedge CLK_100MHZ);
                    assert (!system_tb.directed.fpga.DUT.n_rst)
                        else begin
                            $fatal(1, "Reset release needs two system clock edges");
                        end
                    @(negedge CLK_100MHZ);
                    assert (system_tb.directed.fpga.DUT.n_rst)
                        else begin
                            $fatal(1, "Reset did not release synchronously");
                        end
                    wait (led[7]);
                    repeat (3) begin
                        @(negedge CLK_100MHZ);
                    end

                    // led 0xde: halt in bit 7, and bits 6:0 of RAM word 0x400, the boot
                    // signature 0xb007c0de.
                    assert ((!CHECK_RETIREMENT || retired > 0) && led == 8'hde &&
                        system_tb.directed.fpga.DUT.mmio.ready && system_tb.directed.fpga.DUT.mmio.error &&
                        system_tb.directed.fpga.DUT.mmio.read_data == 0 &&
                        system_tb.directed.fpga.DUT.SYS.RAM.inspect_word(14'h401) == 32'h600d_cafe && !system_tb.directed.fpga.DUT.mmio.valid &&
                        !system_tb.directed.fpga.DUT.test_port.valid)
                        else begin
                            $fatal(1, "FPGA wrapper LEDs, RAM, tie-offs or reserved peripherals failed");
                        end
                    #2;
                    CPU_RESETN = 0;
                    #1;
                    assert (!system_tb.directed.fpga.DUT.n_rst)
                        else begin
                            $fatal(1, "External reset must assert asynchronously");
                        end
                    retired = 0;
                    repeat (3) begin
                        @(negedge CLK_100MHZ);
                    end
                end

                case_done = 1;
            end
            initial begin
                #1000000;
                if (!case_done) begin
                    $fatal(1, "FPGA wrapper test timeout");
                end
            end
