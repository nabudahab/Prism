// core_tile uses a local ROM/RAM model with independent 5/17-cycle I/D waits.
// A wrong-path WFI precedes a timer wake, a store and a WFI with MIE cleared.
// +FINISH_ON_WFI checks terminal cleanup; its absence checks ordinary waiting.
// CACHELESS derives from the selected data transport and checks store visibility.
// Hazard3's inactive retirement report leaves execution checks to backing RAM.
// Run: make sim configs/base.toml BENCH=core_tile_tb CASE=masked_wfi_ordinary
// Run: make sim verification/configs/singlecycle.toml BENCH=core_tile_tb CASE=masked_wfi_ordinary
// Run: make sim verification/configs/hazard3.toml BENCH=core_tile_tb CASE=masked_wfi_ordinary
// Run: make sim verification/configs/qerv.toml BENCH=core_tile_tb CASE=masked_wfi_ordinary
if (!PROGRAM && (CASE == "" || CASE == "masked_wfi")) begin : masked_wfi
`ifdef PRISM_HAS_DCACHE
    localparam bit CACHELESS = 0;
    // The cycle limit covers a terminal scan of eight sets; the scan spends one
    // more edge on each further set.
    localparam int EXTRA_SCAN_EDGES = dcache_uarch_pkg::NUM_SETS > 8 ? dcache_uarch_pkg::NUM_SETS - 8 : 0;
`else
    localparam bit CACHELESS = 1;
    localparam int EXTRA_SCAN_EDGES = 0;
`endif
    bit done = 1'b0;
    logic clk = 0;
    logic n_rst = 0;
    logic timer_irq = 0;
    cache_fabric_if bus();
    coherent_bus_if coherent();
    datapath_report_if #(.LANES(`PRISM_RETIREMENT_LANES)) report();
    logic halted;
    logic flushed;
    logic [31:0] memory[256]; // 1 KiB; word 64 is RAM_BASE + 0x100
    int instruction_age = 0;
    int data_age = 0;
    int writes = 0;
    int cycles = 0;
    int terminals = 0;
    int stores_seen = 0;
    bit finish_enabled;

    always #5 begin
        if (!done) begin
            clk = !clk;
        end
    end

    assign coherent.shared = 1'b0;
    assign coherent.upgrade_wait = 1'b0;
    assign coherent.lock_wait = 1'b0;
    assign coherent.snoop_command = coherence_pkg::SNOOP_NONE;
    assign coherent.snoop_address = '0;

    core_tile #(.RESET_PC(32'h80000000)) DUT (
        .clk(clk), .n_rst(n_rst), .cache_bus(bus), .coherent(coherent), .report(report),
        .halted(halted), .flushed(flushed), .timer_irq(timer_irq),
        .soft_irq(1'b0), .external_irq(1'b0)
    );

    assign bus.instruction_wait = !n_rst || instruction_age < 5;
    assign bus.data_wait = !n_rst || data_age < 17;
    assign bus.instruction_error = 0;
    assign bus.data_error = 0;
    assign bus.instruction_data = {memory[bus.instruction_address[9:2] + 1],
        memory[bus.instruction_address[9:2]]};
    assign bus.data_read_data = {memory[bus.data_address[9:2] + 1],
        memory[bus.data_address[9:2]]};

    always @(posedge clk) begin
        if (n_rst) begin
            cycles++;
            if (!bus.instruction_read || !bus.instruction_wait) begin
                instruction_age <= 0;
            end
            else begin
                instruction_age <= instruction_age + 1;
            end

            if (!(bus.data_read || bus.data_write) || !bus.data_wait) begin
                data_age <= 0;
            end
            else begin
                data_age <= data_age + 1;
            end

            if (bus.data_write && !bus.data_wait) begin
                writes++;
                // Beat lane l writes byte l%4 of word (address+l)/4.
                for (int lane = 0; lane < 8; lane++) begin
                    if (bus.data_mask[lane]) begin
                        memory[(bus.data_address[9:0] + lane) >> 2][8*(lane % 4) +: 8]
                            <= bus.data_write_data[8*lane +: 8];
                    end
                end
            end

            if (flushed) begin
                assert (halted && !bus.instruction_read && !bus.data_read && !bus.data_write)
                else begin
                    $fatal(1, "Cleanup acknowledged with live traffic");
                end
            end

            assert (cycles < 2000 + EXTRA_SCAN_EDGES)
            else begin
                $fatal(1, "Masked-WFI tile timeout");
            end
        end
    end

    always @(negedge clk) begin
        if (n_rst) begin
            #2; // falling-edge retirement publication settles
            for (int lane = 0; lane < $size(report.retired); lane++) begin
                automatic datapath_report_pkg::retirement_t entry = report.retired[lane];
                if (entry.valid && entry.write_mask != 0) begin
                    stores_seen++;
                end
                if (entry.valid && entry.halt) begin
                    terminals++;
                    assert (entry.instruction == 32'h10500073 && // wfi at memory[9]
                        entry.pc == 32'h80000024 && entry.pc_after == 32'h80000028 &&
                        !entry.rd_write && !entry.memory_completed)
                    else begin
                        $fatal(1, "Wrong terminal WFI record");
                    end
                end
            end
        end
    end

    initial begin
        finish_enabled = $test$plusargs("FINISH_ON_WFI");
        memory = '{default:32'h00000013}; // addi x0,x0,0
        memory[64] = 0;
        memory[65] = 0;
        memory[0] = 32'h0080006f; // jal x0,+8; skip the wrong-path WFI with mie=0
        memory[1] = 32'h10500073; // wfi
        memory[2] = 32'h08000293; // addi x5,x0,128
        memory[3] = 32'h30429073; // csrrw x0,mie,x5
        memory[4] = 32'h10500073; // wfi; timer wakes with global MIE=0
        memory[5] = 32'h80000337; // lui x6,0x80000
        memory[6] = 32'h05500393; // addi x7,x0,85
        memory[7] = 32'h10732023; // sw x7,256(x6)
        memory[8] = 32'h30405073; // csrrwi x0,mie,0
        memory[9] = 32'h10500073; // wfi
        memory[10] = 32'h10032023; // sw x0,256(x6); younger store stays suppressed
        repeat (4) begin
            @(negedge clk);
        end

        n_rst = 1;
        repeat (150) begin
            @(negedge clk);
        end

        assert (!halted && !flushed && writes == 0 && terminals == 0)
        else begin
            $fatal(1, "Wrong-path or enabled-source WFI terminated");
        end
        timer_irq = 1;
        if (finish_enabled) begin
            wait (halted);
            #1;
            if (!CACHELESS) begin
                assert (memory[64] == 0 && writes == 0)
                else begin
                    $fatal(1, "Dirty store did not remain cached until cleanup");
                end
            end
            wait (flushed);
            @(negedge clk);
            #3;
            assert (memory[64] == 'h55 && terminals <= 1 && writes > 0)
            else begin
                $fatal(1, "RAM/terminal result mismatch");
            end
`ifndef PRISM_NATIVE_HAZARD3
            assert (terminals == 1)
            else begin
                $fatal(1, "Missing terminal WFI record");
            end
`endif
            repeat (5) begin
                @(negedge clk);
            end

            assert (halted && flushed && memory[64] == 'h55)
            else begin
                $fatal(1, "Completion did not persist");
            end
        end
        else begin
            repeat (300) begin
                @(negedge clk);
            end

            assert (!halted && !flushed && terminals == 0)
            else begin
                $fatal(1, "Ordinary masked WFI terminated");
            end
            assert (writes == (CACHELESS ? 1 : 0) && memory[64] == (CACHELESS ? 'h55 : 0))
            else begin
                $fatal(1, "Ordinary masked WFI wrote back or executed younger store");
            end
        end
`ifndef PRISM_NATIVE_HAZARD3
        assert (stores_seen == 1)
        else begin
            $fatal(1, "Wait did not resume or younger store escaped");
        end
`endif
        n_rst = 0;
        repeat (2) begin
            @(negedge clk);
        end

        #1;
        assert (!halted && !flushed)
        else begin
            $fatal(1, "Reset retained terminal completion");
        end
        $display("CASE core_tile masked_wfi enabled=%0d writes=%0d terminals=%0d cycles=%0d",
            finish_enabled, writes, terminals, cycles);
        done = 1'b1;
    end
end
