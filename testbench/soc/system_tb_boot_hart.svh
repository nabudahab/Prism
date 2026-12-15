// boot_hart case: primary ROM initialization/return and an isolated hart-1 ROM parking fixture.
// Run: make sim configs/base.toml BENCH=system_tb CASE=boot_hart
`ifdef PRISM_SYSTEM_BOOT_HART
`ifdef PRISM_TILE_ARRAY
    `define PRISM_BOOT_CORE system_tb.app.dut.CPU.cluster.tile_0.implementation.core
`else
    `define PRISM_BOOT_CORE system_tb.app.dut.CPU.harts[0].tile.core
`endif
        wire [8:0] boot_primary_status = {
            `PRISM_BOOT_CORE.wfi_sleeping,
            application_gpio_out
        };
        cache_fabric_if memory();
        coherent_bus_if coherent();
        datapath_report_if #(.LANES(`PRISM_RETIREMENT_LANES)) report();
        memory_port_if romif();
        assign coherent.shared = 1'b0;
        assign coherent.upgrade_wait = 1'b0;
        assign coherent.lock_wait = 1'b0;
        assign coherent.snoop_command = coherence_pkg::SNOOP_NONE;
        assign coherent.snoop_address = '0;
        core_tile #(.HART_ID(1),.RESET_PC(memory_map_pkg::BOOT_ROM_BASE)) secondary(
            .clk(clk),.n_rst(n_rst),.cache_bus(memory),.coherent(coherent),.report(report),
            .halted(),.flushed(),.soft_irq(1'b0),.timer_irq(1'b0),.external_irq(1'b0));
        boot_rom #(.INIT_FILE(ROM_IMAGE)) rom(.clk(clk),.n_rst(n_rst),.ramif(romif));
        assign romif.valid = memory.instruction_read;
        assign romif.operation = memory_bus_pkg::MEMORY_FETCH;
        assign romif.address=memory.instruction_address-memory_map_pkg::BOOT_ROM_BASE;
        assign romif.write_data=0;
        assign romif.byte_enable='1;
        assign memory.instruction_data=romif.read_data;
        assign memory.instruction_wait=!romif.complete;
        assign memory.instruction_error = romif.error;
        assign memory.data_wait=1;
        assign memory.data_error=0;
        assign memory.data_read_data=0;
        bit saw_hart=0;
        bit saw_wfi=0;
        bit saw_stack = 0;
        bit saw_msie = 0;
        bit saw_mie = 0;
        bit saw_vector = 0;
        logic [31:0] vector_value;
        always @(negedge clk) begin
            if (n_rst) begin
                #1; // after the falling-edge retirement report settles
                for (int lane=0;lane<$size(report.retired);lane++) begin
                    if (report.retired[lane].valid) begin
                        if (report.retired[lane].rd_write && report.retired[lane].rd == 6) begin
                            vector_value = report.retired[lane].rd_value;
                        end
                        if (report.retired[lane].instruction == 32'h30531073 /* csrw mtvec,t1 */) begin
                            saw_vector = vector_value >= memory_map_pkg::BOOT_ROM_BASE &&
                                vector_value < memory_map_pkg::BOOT_ROM_BASE + `PRISM_BOOT_ROM_BYTES;
                        end
                        if (report.retired[lane].instruction == 32'h30445073 /* csrwi mie,8 */) begin
                            saw_msie = 1;
                        end
                        if (report.retired[lane].instruction == 32'h30046073 /* csrsi mstatus,8 */) begin
                            saw_mie = 1;
                        end
                        if (report.retired[lane].instruction==32'hf14022f3 /* csrrs x5,mhartid,x0 */) begin
                            assert (report.retired[lane].rd_value==1)
                                else begin
                                    $fatal(1,"mhartid");
                                end
                            saw_hart=1;
                        end
                        if (report.retired[lane].instruction==32'h10500073 /* wfi */) begin
                            saw_wfi=1;
                            assert (saw_msie && saw_mie && saw_vector)
                            else begin
                                $fatal(1, "Secondary wakeup context");
                            end
                        end
                        if (report.retired[lane].rd_write && report.retired[lane].rd == 2) begin
                            assert (report.retired[lane].rd_value ==
                                memory_map_pkg::RAM_BASE + `PRISM_RAM_BYTES - 2048) // runtime stack_bytes
                            else begin
                                $fatal(1, "Secondary private stack");
                            end
                            saw_stack = 1;
                        end
                        assert (!report.retired[lane].memory_completed)
                            else begin
                                $fatal(1,"Secondary hart touched shared state");
                            end
                    end
                end
                assert (!memory.data_read && !memory.data_write)
                    else begin
                        $fatal(1,"Secondary hart issued a data access");
                    end
            end
        end
        initial begin
            restart_application=1;
            debug_bus.valid = 1'b0;
            debug_bus.operation = memory_bus_pkg::MEMORY_READ;
            debug_bus.address = '0;
            debug_bus.write_data = '0;
            debug_bus.byte_enable = '0;
            repeat (4) begin
                @(negedge clk);
            end

            n_rst=1;
            repeat (10000) begin
                @(negedge clk);
            end

            assert (saw_hart && saw_wfi && saw_stack)
                else begin
                    $fatal(1,"Secondary hart failed to park");
                end
            assert (boot_primary_status == {1'b1, 8'ha5})
                else begin
                    $fatal(1,"Main initialization/return failed status=%h",boot_primary_status);
                end
            $display("PASS: hart 0 receives ROM traps/stack/BSS and returning main parks in ROM");
            $display("PASS: ROM parks hart 1 with a private stack, trap vector and enabled MSIP wake");
            $finish;
        end
    `undef PRISM_BOOT_CORE
`else
    initial begin
        $fatal(1, "boot_hart requires a one-hart Base SoC");
    end
`endif
