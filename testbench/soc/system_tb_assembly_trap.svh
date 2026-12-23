// Assembly trap case: ROM/RAM images, 100-MHz shared clock, asynchronous reset
// and accepting external MMIO. Check trap and MRET records, firmware signatures
// and peripheral isolation. RAM_LAT selects memory latency; RESIDENT_BOOT restarts
// a ROM ABI application. Firmware checks mcause, mepc, mtval and saved registers.
// The checks read the records, the RAM and halted, so a core may publish a record
// in a later cycle than the state change it describes, up to the one that raises
// halted. Only the timeout message reads the core's CSRs and PC.
// Run: make sim configs/base.toml BENCH=system_tb CASE=trap_ecall_lat1
`ifdef PRISM_SYSTEM_TRAP
`ifdef PRISM_TILE_ARRAY
    `define PRISM_TRAP_CORE system_tb.assembly_trap.DUT.CPU.cluster.tile_0.implementation.core
`else
    `define PRISM_TRAP_CORE system_tb.assembly_trap.DUT.CPU.harts[0].tile.core
`endif
    bit case_done = 0;
    import riscv_pkg::*;
    import memory_map_pkg::*;
    import soc_config_pkg::*;
    import datapath_report_pkg::*;
    logic clk = 0;
    logic n_rst = 1;
    always #5 begin
        clk = !clk;
    end
    memory_port_if test_port();
    logic halted;
    mmio_if mmio();
    word_t debug_data;
    bit resident_boot = $test$plusargs("RESIDENT_BOOT");
    assign mmio.ready = 1;
    assign mmio.error = 0;
    assign mmio.read_data = 64'hffffffff_ffffffff; // .word 0xffffffff (illegal).
    system #(.ENABLE_APP_RESTART(1), .MEM_INIT_FILE(""), .BOOT_ROM_INIT_FILE(""), .ENABLE_MMIO(1), .RAM_LAT(RAM_LAT)) DUT(
        .clk(clk), .n_rst(n_rst), .RESTART_APPLICATION(resident_boot), .test_port(test_port), .halted(halted), .dbg_addr('0), .dbg_write(1'b0), .dbg_data_in('0),
        `include "soc_default_connections.vh"
        .dbg_data_out(debug_data), .mmio(mmio)
    );
    word_t ram_words[RAM_BYTES/4];
    word_t rom_words[BOOT_ROM_BYTES/4];
    string image;
    string boot;
    string trace;
    int stream;
    int cycles = 0;
    int traps = 0;
    int returns = 0;
    retirement_t trap_records[$];
    bit expect_handler = 0;
    word_t handler_pc;
    int expected_traps;
    int max_cycles = 50000;
    word_t signature;
    bit saw_rom = 0;
    bit saw_ram = 0;
    initial begin
        system_tb.assembly_trap.test_port.valid = 1'b0;
        system_tb.assembly_trap.test_port.operation = memory_bus_pkg::MEMORY_READ;
        system_tb.assembly_trap.test_port.address = '0;
        system_tb.assembly_trap.test_port.write_data = '0;
        system_tb.assembly_trap.test_port.byte_enable = '0;
        if (!$value$plusargs("IMAGE=%s", image) || !$value$plusargs("BOOT=%s", boot) ||
            !$value$plusargs("TRACE=%s", trace) || !$value$plusargs("SIGNATURE=%h", signature) ||
            !$value$plusargs("EXPECTED_TRAPS=%d", expected_traps)) begin
            $fatal(1, "Missing firmware arguments");
        end
        void'($value$plusargs("MAX_CYCLES=%d", max_cycles));
        stream = $fopen(trace, "w");
        if (!stream) begin
            $fatal(1, "Cannot create trap trace");
        end
        $fdisplay(stream, "event,cycle,pc,cause,target");
        #1;
        n_rst = 0;
        $readmemh(image, ram_words);
        $readmemh(boot, rom_words);
        for (int i = 0; i < RAM_BYTES/8; i++) begin
            system_tb.assembly_trap.DUT.RAM.memory.storage[i] = {ram_words[2*i+1],ram_words[2*i]};
        end

        for (int i = 0; i < BOOT_ROM_BYTES/8; i++) begin
            system_tb.assembly_trap.DUT.ROM.memory.storage[i] = {rom_words[2*i+1],rom_words[2*i]};
        end

        repeat (4) begin
            @(negedge clk);
        end

        n_rst = 1;
    end
    always @(negedge clk) begin
        retirement_t report;
        #1;
        if (n_rst && !case_done) begin
            for (int lane = 0; lane < $size(system_tb.assembly_trap.DUT.CPU.reports[0].retired); lane++) begin
                report = system_tb.assembly_trap.DUT.CPU.reports[0].retired[lane];
                if (report.valid) begin
                    saw_rom |= report.pc >= BOOT_ROM_BASE && report.pc < BOOT_ROM_BASE+BOOT_ROM_BYTES;
                    saw_ram |= report.pc >= RAM_BASE && report.pc < RAM_BASE+RAM_BYTES;
                    // The event after a trap entry runs at the entry's target.
                    if (expect_handler) begin
                        assert (report.pc == handler_pc)
                        else begin
                            $fatal(1, "Trap target %08x differs from next event PC %08x", handler_pc, report.pc);
                        end
                    end
                    expect_handler = report.trap;
                    handler_pc = report.pc_after;
                end
                if (report.valid && report.trap) begin
                    assert (!report.rd_write && !report.memory_completed && !report.halt)
                    else begin
                        $fatal(1, "Trap report has retirement effects at order %0d", report.order);
                    end
                    trap_records.push_back(report);
                    traps++;
                    $fdisplay(stream,"trap,%0d,%08x,%08x,%08x", cycles,
                        report.pc, report.cause, report.pc_after);
                    $fflush(stream);
                end
                if (report.valid && !report.trap && report.instruction == 32'h30200073) begin // mret
                    returns++;
                    $fdisplay(stream,"mret,%0d,%08x,0,%08x", cycles,
                        report.pc, report.pc_after);
                    $fflush(stream);
                end
            end
            cycles++;
            assert (!system_tb.assembly_trap.mmio.valid)
                else begin
                    $fatal(1,"Trap test accessed a peripheral (instruction fetch must be rejected)");
                end
            if (system_tb.assembly_trap.halted) begin
                // trap_test.inc reserves 512 bytes at trap_signature.
                assert (signature >= RAM_BASE && signature + 512 <= RAM_BASE + RAM_BYTES)
                    else begin
                        $fatal(1,"Bad signature address");
                    end
                for (int i = 0; i < 7; i++) begin
                    $display("SIGNATURE[%0d]=%08x", i, system_tb.assembly_trap.DUT.RAM.inspect_word((signature-RAM_BASE)/4+i));
                end

                // Signature word 0 is 0x54524150 ("TRAP" in ASCII, T in the top
                // byte); word 1 counts handled traps and word 2 holds the failure
                // code, zero on success.
                assert (saw_rom && saw_ram && traps == expected_traps && returns == expected_traps &&
                system_tb.assembly_trap.DUT.RAM.inspect_word((signature-RAM_BASE)/4) == 32'h54524150 &&
                system_tb.assembly_trap.DUT.RAM.inspect_word((signature-RAM_BASE)/4+1) == 32'(expected_traps) &&
                system_tb.assembly_trap.DUT.RAM.inspect_word((signature-RAM_BASE)/4+2) == 0)
                    else begin
                        $fatal(1,"Assembly failed: traps=%0d returns=%0d expected=%0d", traps, returns, expected_traps);
                    end

                // Both handlers save each handled entry's cause and mepc at
                // byte 64 + 16 * entry in the signature, in entry order.
                for (int entry = 0; entry < traps; entry++) begin
                    int word_index;
                    word_index = int'((signature - RAM_BASE) / 4) + 16 + 4 * entry;
                    assert (trap_records[entry].cause == system_tb.assembly_trap.DUT.RAM.inspect_word(word_index) &&
                        trap_records[entry].pc == system_tb.assembly_trap.DUT.RAM.inspect_word(word_index + 1))
                    else begin
                        $fatal(1, "Trap %0d report differs from firmware signature: cause=%08x pc=%08x",
                            entry, trap_records[entry].cause, trap_records[entry].pc);
                    end
                end
                $fclose(stream);
                case_done = 1;
                $display("PASS system_tb CASE=assembly_trap");
                $finish;
            end
            if (!case_done && cycles >= max_cycles) begin
                $display("TIMEOUT pc=%08x mepc=%08x cause=%08x value=%08x memory_trap=%b trap_enter=%b",
                    `PRISM_TRAP_CORE.pc, `PRISM_TRAP_CORE.csrfif.mepc_value,
                    `PRISM_TRAP_CORE.csrFile.state.mcause,
                    `PRISM_TRAP_CORE.csrFile.state.mtval,
                    `PRISM_TRAP_CORE.memory_trap, `PRISM_TRAP_CORE.csrfif.trap_enter);
                $fatal(1,"Assembly trap timeout");
            end
        end
    end
    `undef PRISM_TRAP_CORE
`else
    initial begin
        $fatal(1, "Assembly trap cases require a one-hart Base SoC");
    end
`endif
