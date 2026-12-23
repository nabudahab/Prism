// Inject failing beats while the tile runs twelve memory and CSR scenarios. Check precise
// faults, MWBERR, interrupt 16 and inactive lanes of the three-lane report. The five
// line-loss scenarios (EVICT through CLEAR_RACE) run only with a line-allocating data
// cache of two ways and 16-byte lines and print SKIP for other geometries; the uncached
// transport runs the others and must never report a lost line.
// Run: make sim source/core_tiles/base/core.toml BENCH=core_tile_tb CASE=directed

            bit done = 1'b0;

`ifdef PRISM_HAS_DCACHE
            localparam bit ALLOCATING_DATA = 1;
            localparam int LINE_BYTES = 1 << (dcache_uarch_pkg::DBLK_W + dcache_uarch_pkg::DBYT_W);
            localparam int SET_STRIDE = dcache_uarch_pkg::NUM_SETS * LINE_BYTES;
            // Each clean or halt scan spends one more edge on every set beyond the
            // baseline eight-set cache; FENCE runs two scans and the other scenarios one.
            localparam int EXTRA_SCAN_EDGES = dcache_uarch_pkg::NUM_SETS > 8 ? dcache_uarch_pkg::NUM_SETS - 8 : 0;
            // The line-loss programs dirty two lines of one set and name 16-byte line addresses.
            localparam int DATA_WAYS = dcache_uarch_pkg::DWAYS;
            localparam bit LINE_LOSS_GEOMETRY = LINE_BYTES == 16 && DATA_WAYS == 2;
`else
            localparam bit ALLOCATING_DATA = 0;
            localparam int DATA_WAYS = 0;
            localparam bit LINE_LOSS_GEOMETRY = 0;
            // Sizes the RAM model and the unused line-loss programs.
            localparam int LINE_BYTES = 16;
            localparam int SET_STRIDE = 64;
            localparam int EXTRA_SCAN_EDGES = 0;
`endif
            localparam int MODEL_WORDS = 4 * SET_STRIDE / 4;
            logic clk = 0;
            logic n_rst = 0;
            always #5 begin
                if (!done) begin
                    clk = !clk;
                end
            end
            cache_fabric_if bus();
            coherent_bus_if coherent();
            assign coherent.shared = 1'b0;
            assign coherent.upgrade_wait = 1'b0;
            assign coherent.lock_wait = 1'b0;
            assign coherent.snoop_command = coherence_pkg::SNOOP_NONE;
            assign coherent.snoop_address = '0;
            datapath_report_if #(.LANES(3)) report();
            logic halted;
            logic flushed;
            core_tile #(.EXTENSIONS(EXTENSIONS)) DUT(.clk(clk), .n_rst(n_rst), .cache_bus(bus), .coherent(coherent), .report(report),
                .halted(halted), .flushed(flushed), .soft_irq(1'b0), .timer_irq(1'b0), .external_irq(1'b0));

            word_t code[0:127];
            word_t ram[0:MODEL_WORDS-1];
            logic enabled = 0; // inject errors
            logic fail_write = 0; // match writes instead of reads
            logic fail_all_writes = 0; // every write fails
            word_t fail_address; // beat address that fails
            assign bus.instruction_wait = 0;
            assign bus.instruction_error = 0;
            assign bus.instruction_data = {code[bus.instruction_address[8:2] + 1], code[bus.instruction_address[8:2]]};
            assign bus.data_wait = 0;
            assign bus.data_error = enabled && (fail_all_writes ? bus.data_write :
                bus.data_address == fail_address && (fail_write ? bus.data_write : bus.data_read));
            assign bus.data_read_data = bus.data_address - 32'h80000000 < MODEL_WORDS * 4
                ? {ram[((bus.data_address - 32'h80000000) >> 2) + 1], ram[(bus.data_address - 32'h80000000) >> 2]}
                : 64'b0;

            int retirements = 0;
            int mret_records = 0;
            int traps = 0; // hardware trap entries, including interrupts
            int completed_stores = 0; // stores completed with hit

            // A cache loss and its address must reach the CSR inputs within the same
            // registered report interval, including during a stalled MWBERR writer.
            // A lost line is a failed write-back beat, or a failed refill beat while
            // the hart holds no data access: that refill belongs to a store that
            // completed into a store queue. No program here holds a data access
            // during such a refill.
            always @(posedge clk) begin : check_error_handoff
                bit lost_line;
                bit writeback_beat;
                bit queued_refill_beat;
                word_t line_address;
                if (n_rst) begin
`ifdef PRISM_HAS_DCACHE
                    writeback_beat = (DUT.data_cache.state == dcache_uarch_pkg::DCACHE_WB_LOW ||
                        DUT.data_cache.state == dcache_uarch_pkg::DCACHE_WB_HIGH) && bus.data_write;
                    queued_refill_beat = (DUT.data_cache.state == dcache_uarch_pkg::DCACHE_FILL_LOW ||
                        DUT.data_cache.state == dcache_uarch_pkg::DCACHE_FILL_HIGH) && bus.data_read &&
                        !DUT.data.read_enable && !DUT.data.write_enable;
`else
                    // Every uncached beat belongs to the hart's held access.
                    writeback_beat = 1'b0;
                    queued_refill_beat = 1'b0;
`endif
                    lost_line = (writeback_beat || queued_refill_beat) && !bus.data_wait && bus.data_error;
                    line_address = bus.data_address & ~word_t'(LINE_BYTES - 1);
                    #1;
                    assert (DUT.core.csrfif.writeback_error == lost_line)
                    else begin
                        $fatal(1, "Write-back error missed its registered CSR report interval");
                    end
                    if (lost_line) begin
                        assert (DUT.core.csrfif.writeback_error_line == line_address)
                        else begin
                            $fatal(1, "CSR report does not name the completed lost line");
                        end
                    end
                end
            end

            always @(posedge clk) begin : check_error_capture
                bit report_held;
                bit deferred_before;
                bit valid_before;
                word_t expected_line;
                if (n_rst && DUT.core.csrfif.writeback_error) begin
                    report_held = DUT.core.csrfif.writeback_error_hold;
                    deferred_before = DUT.core.csrFile.deferred_valid;
                    valid_before = DUT.core.csrFile.state.mwberr[0];
                    expected_line = DUT.core.csrfif.writeback_error_line;
                    #1;
                    if (report_held) begin
                        assert (DUT.core.csrFile.deferred_valid &&
                            (deferred_before || DUT.core.csrFile.deferred_line == expected_line))
                        else begin
                            $fatal(1, "MWBERR hold failed to defer the rising-edge loss");
                        end
                    end
                    else if (!deferred_before && !valid_before) begin
                        assert (DUT.core.csrFile.state.mwberr == (expected_line | 32'b1))
                        else begin
                            $fatal(1, "MWBERR missed the following rising edge after a loss");
                        end
                    end
                end
            end

            always @(posedge clk) begin
                if (n_rst && DUT.data.write_enable && DUT.data.hit) begin
                    completed_stores++;
                end
            end

            always @(negedge clk) begin
                if (n_rst) begin
                    if (DUT.core.csrfif.trap_enter) begin
                        traps++;
                    end

                    #2;
                    assert (report.retired[2:1] == '0)
                    else begin
                        $fatal(1, "Scalar producer published outside lane zero");
                    end

                    if (report.retired[0].valid && !report.retired[0].trap) begin
                        retirements++;
                        if (report.retired[0].instruction == 32'h30200073) begin // mret
                            mret_records++;
                        end
                    end
                end
            end

            typedef enum {
                LOAD, STORE, DEVICE, OLDER_FAULT, MISSING_CSR, READ_ONLY_WRITE, READ_ONLY_READ,
                EVICT, EVICT_IRQ, FENCE, WFI_FLUSH, CLEAR_RACE
            } scenario_t;

            word_t eviction_resume_pc;
            logic evicting_load_done; // EVICT_IRQ's third-line load has completed
            logic loss_after_load; // and the victim's lost write-back was reported after that

            // A cache can write the victim back before its refill or buffer it and
            // write it back afterwards.
            always @(posedge clk or negedge n_rst) begin
                if (!n_rst) begin
                    evicting_load_done <= 1'b0;
                    loss_after_load <= 1'b0;
                end
                else begin
                    if (DUT.data.read_enable && DUT.data.hit && DUT.data.address == memory_map_pkg::RAM_BASE + 2 * SET_STRIDE) begin
                        evicting_load_done <= 1'b1;
                    end
                    if (DUT.core.csrfif.writeback_error) begin
                        loss_after_load <= evicting_load_done;
                    end
                end
            end

            // A full-width address keeps a cache set stride outside the signed
            // load/store immediate range usable on both RV32I and RV32E.
            task automatic emit_address(ref int i, input logic [4:0] rd, input word_t address);
                word_t upper;
                upper = address + 32'h800; // compensate sign extension of the low 12 bits
                code[i++] = {upper[31:12], rd, 7'b0110111}; // lui rd,%hi(address)
                code[i++] = {address[11:0], rd, 3'b000, rd, 7'b0010011}; // addi rd,rd,%lo(address)
            endtask

            // Program for each scenario after a common prologue; unused words spin in
            // place, so stray control flow reaches the cycle limit.
            task automatic load(input scenario_t scenario);
                int i;
                for (int j = 0; j < 128; j++) begin
                    code[j] = 32'h0000006f; // jal x0,0
                end
                code[0] = 32'h800000b7; // lui x1,0x80000
                code[1] = 32'h10000113; // addi x2,x0,0x100
                code[2] = 32'h30511073; // csrw mtvec,x2
                code[3] = 32'h02a00193; // addi x3,x0,42
                i = 4;
                if (scenario == EVICT_IRQ) begin
                    code[i++] = 32'h00010137; // lui x2,0x10: mie bit 16
                    code[i++] = 32'h30411073; // csrw mie,x2
                    code[i++] = 32'h30046073; // csrsi mstatus,8
                end

                case (scenario)
                    LOAD: begin
                        code[i++] = 32'h0000a283; // lw x5,0(x1): refill fails
                        code[i++] = 32'h00130313; // addi x6,x6,1
                    end

                    STORE: begin
                        code[i++] = 32'h0000a023; // sw x0,0(x1): refill or store beat fails
                        code[i++] = 32'h00130313; // addi x6,x6,1
                    end

                    DEVICE: begin
                        code[i++] = 32'h40000437; // lui x8,0x40000
                        code[i++] = 32'h00042283; // lw x5,0(x8): device read fails
                        code[i++] = 32'h00130313; // addi x6,x6,1
                    end

                    OLDER_FAULT: begin
                        code[i++] = 32'h0000a283; // lw x5,0(x1): refill fails
                        code[i++] = 32'h7c1024f3; // csrr x9,0x7c1: younger, illegal
                        code[i++] = 32'h00130313; // addi x6,x6,1
                    end

                    MISSING_CSR: begin
                        code[i++] = 32'h7c1024f3; // csrr x9,0x7c1: no such CSR
                        code[i++] = 32'h00130313; // addi x6,x6,1
                    end

                    READ_ONLY_WRITE: begin
                        code[i++] = 32'hf1401073; // csrw mhartid,x0
                        code[i++] = 32'h00130313; // addi x6,x6,1
                    end

                    READ_ONLY_READ: begin
                        code[i++] = 32'hf14024f3; // csrr x9,mhartid
                        code[i++] = 32'hc0002573; // csrr x10,cycle
                        code[i++] = 32'hf11025f3; // csrr x11,mvendorid
                        code[i++] = 32'h32002673; // csrr x12,mcountinhibit
                        code[i++] = 32'h00130313; // addi x6,x6,1
                    end

                    EVICT, EVICT_IRQ, CLEAR_RACE: begin
                        // Dirty both resident lines before fetching a third line in the same set.
                        emit_address(i, 5'd9, memory_map_pkg::RAM_BASE + SET_STRIDE);
                        emit_address(i, 5'd10, memory_map_pkg::RAM_BASE + 2 * SET_STRIDE);
                        code[i++] = 32'h0000a403; // lw x8,0(x1)
                        code[i++] = 32'h0004a403; // lw x8,0(x9)
                        code[i++] = 32'h0030a023; // sw x3,0(x1)
                        code[i++] = 32'h0034a023; // sw x3,0(x9)
                        code[i++] = 32'h00052283; // lw x5,0(x10): victim write-back fails
                        eviction_resume_pc = 4 * i;
                        if (scenario == CLEAR_RACE) begin
                            // The clear directly behind the load must preserve the concurrent loss.
                            code[i++] = 32'h7c01f3f3; // csrrci x7,mwberr,3
                            code[i++] = 32'h00130313; // addi x6,x6,1
                        end
                        else begin
                            code[i++] = 32'h00130313; // addi x6,x6,1
                            code[i++] = 32'h7c0023f3; // csrr x7,mwberr
                        end
                    end

                    FENCE: begin
                        code[i++] = 32'h0030a023; // sw x3,0(x1)
                        code[i++] = 32'h0ff0000f; // fence iorw,iorw: clean write-back fails
                        code[i++] = 32'h00130313; // addi x6,x6,1
                        code[i++] = 32'h7c0023f3; // csrr x7,mwberr
                    end

                    WFI_FLUSH: begin
                        code[i++] = 32'h0030a023; // sw x3,0(x1): simulation cleanup fails
                    end

                endcase
                code[i++] = 32'h30405073; // csrwi mie,0
                code[i] = 32'h10500073; // wfi
                code[64] = 32'h342026f3; // 0x100: csrr x13,mcause
                code[65] = 32'h34102773; // csrr x14,mepc
                code[66] = 32'h343027f3; // csrr x15,mtval
                code[67] = 32'h0006c663; // blt x13,x0,+12: interrupts return through 0x118
                code[68] = 32'h30405073; // csrwi mie,0
                code[69] = 32'h10500073; // wfi
                code[70] = 32'h7c01f3f3; // 0x118: csrrci x7,mwberr,3
                code[71] = 32'h00120213; // addi x4,x4,1
                code[72] = 32'h30200073; // mret
            endtask

            // Each scenario reaches terminal cleanup before its scoreboard is inspected.
            task automatic run(input scenario_t scenario);
                int cycles;
                @(negedge clk);
                n_rst = 0;
                load(scenario);
                for (int j = 0; j < MODEL_WORDS; j++) begin
                    ram[j] = 32'h5a000000 | j;
                end
                retirements = 0;
                mret_records = 0;
                traps = 0;
                completed_stores = 0;
                repeat (3) begin
                    @(negedge clk);
                end

                n_rst = 1;
                cycles = 0;
                while (!flushed) begin
                    @(negedge clk);
                    cycles++;
                    assert (cycles < 2000 + (scenario == FENCE ? 2 : 1) * EXTRA_SCAN_EDGES)
                    else begin
                        $fatal(1, "Scenario %s did not finish: pc=%h", scenario.name(), core_tile_tb.directed.memory_fault.DUT.core.pc);
                    end
                end
                @(negedge clk);
                #3;
            endtask

            function automatic word_t x(input int index);
                return core_tile_tb.directed.memory_fault.DUT.core.registerFile.regs[index];
            endfunction

            // Exactly one synchronous trap: cause, mepc and mtval, and no younger
            // retirement. A younger fault taken first would add a second entry.
            task automatic check_trap(input scenario_t scenario,
                    input word_t cause,
                    input word_t pc,
                    input word_t value
                );
                assert (traps == 1 && x(13) == cause && x(14) == pc && x(15) == value && x(6) == 0)
                else begin
                    $fatal(1, "%s: traps=%0d mcause=%h mepc=%h mtval=%h x6=%0d, expected %h %h %h",
                        scenario.name(), traps, x(13), x(14), x(15), x(6), cause, pc, value);
                end
            endtask

            // Successful completion preserves the lost line in MWBERR through terminal cleanup.
            task automatic check_lost(input scenario_t scenario, input word_t record);
                assert (traps == 0 && x(6) == (scenario == WFI_FLUSH ? 0 : 1) &&
                    core_tile_tb.directed.memory_fault.DUT.core.csrFile.state.mwberr == record)
                else begin
                    $fatal(1, "%s: mcause=%h x6=%0d mwberr=%h, expected %h", scenario.name(),
                        core_tile_tb.directed.memory_fault.DUT.core.csrFile.state.mcause, x(6), core_tile_tb.directed.memory_fault.DUT.core.csrFile.state.mwberr, record);
                end
            endtask

            initial begin
`ifdef PRISM_HAS_DCACHE
                assert (MODEL_WORDS * 4 <= `PRISM_RAM_BYTES && memory_map_pkg::RAM_BASE == 32'h80000000)
                else begin
                    $fatal(1, "Memory-fault fixture needs four set strides within RAM at 0x80000000");
                end
                assert ((SET_STRIDE / LINE_BYTES) % dcache_uarch_pkg::NUM_SETS == 0 &&
                    SET_STRIDE != 2 * SET_STRIDE)
                else begin
                    $fatal(1, "Eviction lines must share a set with distinct tags");
                end
`endif
                enabled = 1;
                fail_write = 0;
                fail_all_writes = 0;

                fail_address = 32'h80000000;
                run(LOAD);
                check_trap(LOAD, 5, 16, 32'h80000000);

                // A cache fails a later refill beat, or the only beat of an eight-byte
                // line; a store whose refill fails completes only by entering a store
                // queue. The uncached transport fails the store's own write beat.
                if (ALLOCATING_DATA) begin
                    fail_address = LINE_BYTES > 8 ? 32'h80000008 : 32'h80000000;
                end
                else begin
                    fail_write = 1;
                    fail_address = 32'h80000000;
                end
                run(STORE);
                fail_write = 0;
                if (completed_stores == 0) begin
                    check_trap(STORE, 7, 16, 32'h80000000);
                    $display("STORE policy: precise fault");
                end
                else begin
                    assert (completed_stores == 1)
                    else begin
                        $fatal(1, "Queued store completed more than once");
                    end
                    check_lost(STORE, 32'h80000001);
                    $display("STORE policy: queued completion and deferred lost line");
                end

                fail_address = 32'h40000000;
                run(DEVICE);
                check_trap(DEVICE, 5, 20, 32'h40000000);

                fail_address = 32'h80000000;
                run(OLDER_FAULT);
                check_trap(OLDER_FAULT, 5, 16, 32'h80000000);

                run(MISSING_CSR);
                check_trap(MISSING_CSR, 2, 16, 32'h7c1024f3); // mtval: csrrs x9,0x7c1,x0

                run(READ_ONLY_WRITE);
                check_trap(READ_ONLY_WRITE, 2, 16, 32'hf1401073); // mtval: csrrw x0,mhartid,x0

                run(READ_ONLY_READ);
                assert (traps == 0 && x(6) == 1 && x(11) == 0 && x(12) == 0 && x(10) != 0)
                else begin
                    $fatal(1, "Read-only CSR reads trapped or returned wrong values");
                end

                if (ALLOCATING_DATA && !LINE_LOSS_GEOMETRY) begin
                    $display("SKIP: memory_fault line-loss scenarios: need two ways of 16-byte lines, not %0d of %0d bytes",
                        DATA_WAYS, LINE_BYTES);
                    $display("CASE: Base precise data faults and CSR legality");
                end
                else if (ALLOCATING_DATA) begin
                    fail_write = 1;
                    fail_address = 32'h80000000;
                    run(EVICT);
                    check_lost(EVICT, 32'h80000001);
                    assert (x(7) == 32'h80000001)
                    else begin
                        $fatal(1, "EVICT: program read mwberr=%h", x(7));
                    end

                    fail_address = 32'h80000008;
                    run(EVICT_IRQ);
                    // The handler cleared VALID; the program's later read still sees LINE.
                    // A loss reported before the load completes interrupts the next instruction. A
                    // later report can let the addi after the load retire, but not the read of MWBERR.
                    assert (traps == 1 && x(13) == 32'h80000010 &&
                        (x(14) == eviction_resume_pc || (loss_after_load && x(14) == eviction_resume_pc + 4)) && x(4) == 1 && x(7) == 32'h80000000 && x(6) == 1 &&
                        DUT.core.csrFile.state.mwberr == 32'h80000000 && mret_records == 1)
                    else begin
                        $fatal(1, "EVICT_IRQ: mcause=%h mepc=%h loss after load=%b handled=%0d x7=%h mwberr=%h mret records=%0d",
                            x(13), x(14), loss_after_load, x(4), x(7), DUT.core.csrFile.state.mwberr, mret_records);
                    end

                    fail_all_writes = 1;
                    run(FENCE);
                    check_lost(FENCE, 32'h80000001);
                    run(WFI_FLUSH);
                    check_lost(WFI_FLUSH, 32'h80000001);

                    fail_all_writes = 0;
                    fail_address = 32'h80000000;
                    run(CLEAR_RACE);
                    assert (x(7) == 0)
                    else begin
                        $fatal(1, "CLEAR_RACE: csrrci read the record (%h); the race was not set up", x(7));
                    end

                    check_lost(CLEAR_RACE, 32'h80000001);
                    $display("CASE: Base precise data faults, CSR legality, lost write-backs and MWBERR interrupt");
                end
                else begin
                    $display("CASE: Base precise data faults and CSR legality on the uncached data transport");
                end
                done = 1'b1;
            end

            initial begin
                // Twelve scenarios perform 13 clean/halt scans at 10 ns per edge.
                #(2000000 + 13 * 10 * longint'(EXTRA_SCAN_EDGES));
                if (!done) begin
                    $fatal(1, "memory_fault timeout");
                end
            end
