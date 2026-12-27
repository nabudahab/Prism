// The tile runs one load/store program over a data channel that waits two cycles per
// beat and raises data_error on every waiting cycle. RAM lines A, C and B start at
// RAM_BASE and share one set when the cacheable window holds three lines one set
// stride apart; otherwise they are consecutive lines and the conflict coverage prints
// SKIP. The refill beat holding B's loaded word fails. A device beat at MMIO_BASE
// holds eight byte lanes, MMIO_BASE+16 returns a free-running cycle count and a write
// to MMIO_BASE+24 fails. The program uses x1-x15 only, so RV32E builds run it.
// Check each load's retired value, the device bytes, the single counter read and the
// two precise faults recorded by the trap handler, all from the retirement report.
// Run: make sim source/core_tiles/base/core.toml BENCH=core_tile_tb CASE=directed

            bit done = 1'b0;

            localparam longint RAM_BYTES = `PRISM_RAM_BYTES;
`ifdef PRISM_HAS_DCACHE
            localparam int LINE_BYTES = 1 << (dcache_uarch_pkg::DBLK_W + dcache_uarch_pkg::DBYT_W);
            localparam longint SET_STRIDE = longint'(dcache_uarch_pkg::NUM_SETS) * LINE_BYTES;
            localparam bit CONFLICTS = RAM_BYTES >= 2 * SET_STRIDE + LINE_BYTES;
            localparam word_t LINE_STRIDE = CONFLICTS ? word_t'(SET_STRIDE) : word_t'(LINE_BYTES);
            // The cycle limits cover a terminal scan of eight sets; the scan spends one
            // more edge on each further set.
            localparam int EXTRA_SCAN_EDGES = dcache_uarch_pkg::NUM_SETS > 8 ? dcache_uarch_pkg::NUM_SETS - 8 : 0;
`else
            // Each pair of beats gets its own address in the uncached memory model.
            localparam int LINE_BYTES = 16;
            localparam word_t LINE_STRIDE = LINE_BYTES;
            localparam int EXTRA_SCAN_EDGES = 0;
`endif
            localparam int DELAY = 2; // waiting cycles before each data beat completes
            localparam word_t LINE_A = memory_map_pkg::RAM_BASE;
            localparam word_t LINE_C = LINE_A + LINE_STRIDE;
            localparam word_t LINE_B = LINE_A + 2 * LINE_STRIDE;
            localparam word_t FAILING_REFILL = LINE_B + 8; // beat holding B's loaded word
            localparam word_t DEVICE = memory_map_pkg::MMIO_BASE; // eight byte lanes
            localparam word_t COUNTER = DEVICE + 16; // read: cycle count in both words
            localparam word_t FAILING = DEVICE + 24; // write completes with data_error
            localparam word_t HANDLER = 32'h100;
            localparam word_t SENTINEL = 32'h123; // x9 before B's faulting load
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
            logic [7:0] device_bytes[0:7];
            word_t ticks = 0;
            word_t ticks_at_completion = 0; // count returned by the counter read's completion
            int counter_reads = 0; // completed counter reads
            int data_age = 0; // waiting cycles of the current data beat
            int noisy_refill_cycles = 0; // waiting refill cycles with data_error high
            int failed_refill_beats = 0; // completions of B's failing beat
            datapath_report_pkg::retirement_t records[$]; // valid report lanes in architectural order

            // PCs of the checked instructions, filled by load_program.
            word_t checked_pc[0:15];
            word_t checked_value[0:15];
            string checked_access[0:15];
            int checks = 0;
            word_t counter_pc;
            word_t faulting_load_pc;
            word_t faulting_store_pc;

            logic data_request;
            logic data_completion;
            logic failing_beat;
            assign data_request = bus.data_read || bus.data_write;
            assign data_completion = data_request && !bus.data_wait;
            assign failing_beat = (bus.data_read && bus.data_address == FAILING_REFILL) ||
                (bus.data_write && bus.data_address == FAILING);

            // RAM is read-only in this program; each word holds a pattern of its address.
            function automatic word_t ram_at(input word_t address);
                return (address & ~word_t'(3)) ^ 32'h5a5a5a5a;
            endfunction

            function automatic logic [63:0] read_beat(input word_t address);
                logic [63:0] beat;
                beat = '0;
                if (memory_map_pkg::is_cacheable(address)) begin
                    beat = {ram_at(address + 4), ram_at(address)};
                end
                else if (address == DEVICE) begin
                    for (int lane = 0; lane < 8; lane++) begin
                        beat[8*lane +: 8] = device_bytes[lane];
                    end
                end
                else if (address == COUNTER) begin
                    beat = {ticks, ticks};
                end
                return beat;
            endfunction

            function automatic word_t load(input int funct3,
                input int rd,
                input int rs1,
                input int imm);
                return {12'(imm), 5'(rs1), 3'(funct3), 5'(rd), 7'b0000011};
            endfunction

            function automatic word_t store(input int funct3,
                input int rs2,
                input int rs1,
                input int imm);
                return {7'(imm >> 5), 5'(rs2), 5'(rs1), 3'(funct3), 5'(imm), 7'b0100011};
            endfunction

            // Upper part of a lui/addi pair; +0x800 compensates addi's sign extension.
            function automatic word_t lui(input int rd, input word_t value);
                word_t rounded;
                rounded = value + 32'h800;
                return {rounded[31:12], 5'(rd), 7'b0110111};
            endfunction

            function automatic word_t addi(input int rd, input int rs1, input int imm);
                return {12'(imm), 5'(rs1), 3'b000, 5'(rd), 7'b0010011};
            endfunction

            function automatic word_t csrr(input int rd, input int csr);
                return {12'(csr), 5'd0, 3'b010, 5'(rd), 7'b1110011};
            endfunction

            function automatic word_t csrw(input int csr, input int rs1);
                return {12'(csr), 5'(rs1), 3'b001, 5'd0, 7'b1110011};
            endfunction

            // data_error is high on every waiting cycle; it fails only the beats
            // that complete while failing_beat is set.
            assign bus.instruction_wait = 0;
            assign bus.instruction_error = 0;
            assign bus.instruction_data = {code[bus.instruction_address[8:2] + 1], code[bus.instruction_address[8:2]]};
            assign bus.data_wait = data_request && data_age < DELAY;
            assign bus.data_error = bus.data_wait || failing_beat;
            always_comb begin
                bus.data_read_data = read_beat(bus.data_address);
            end

            always @(posedge clk) begin : data_target
                if (!n_rst) begin
                    data_age <= 0;
                end
                else begin
                    ticks <= ticks + 1;
                    if (data_completion || !data_request) begin
                        data_age <= 0;
                    end
                    else begin
                        data_age <= data_age + 1;
                    end

                    if (bus.data_read && bus.data_wait && memory_map_pkg::is_cacheable(bus.data_address)) begin
                        noisy_refill_cycles <= noisy_refill_cycles + 1;
                    end

                    if (bus.data_read && data_completion && bus.data_address == FAILING_REFILL) begin
                        failed_refill_beats <= failed_refill_beats + 1;
                    end

                    if (bus.data_read && data_completion && bus.data_address == COUNTER) begin
                        ticks_at_completion <= ticks;
                        counter_reads <= counter_reads + 1;
                    end

                    if (bus.data_write && data_completion && !failing_beat) begin
                        for (int lane = 0; lane < 8; lane++) begin
                            if (bus.data_mask[lane] && bus.data_address == DEVICE) begin
                                device_bytes[lane] <= bus.data_write_data[8*lane +: 8];
                            end
                        end
                    end
                end
            end

            // Consumers take valid lanes once per cycle, in ascending order, after
            // the producer's rising-edge publication.
            always @(negedge clk) begin : report_consumer
                if (n_rst) begin
                    for (int lane = 0; lane < $size(report.retired); lane++) begin
                        if (report.retired[lane].valid) begin
                            records.push_back(report.retired[lane]);
                        end
                    end
                end
            end

            task automatic expect_load(input word_t pc, input word_t expected, input string access);
                checked_pc[checks] = pc;
                checked_value[checks] = expected;
                checked_access[checks] = access;
                checks++;
            endtask

            // Lines A and C fill one set when CONFLICTS holds, so B's refill must
            // choose a victim among them. The trap handler at HANDLER reads mcause,
            // mtval and mepc into x11-x13 and resumes after the faulting instruction.
            task automatic load_program();
                int i;
                for (int j = 0; j < 128; j++) begin
                    code[j] = 32'h0000006f; // jal x0,0
                end
                i = 0;
                code[i++] = addi(5, 0, HANDLER); // addi x5,x0,0x100
                code[i++] = csrw(12'h305, 5); // csrw mtvec,x5
                code[i++] = lui(1, LINE_A); // lui x1,%hi(LINE_A)
                code[i++] = addi(1, 1, LINE_A[11:0]); // addi x1,x1,%lo(LINE_A)
                code[i++] = lui(2, LINE_C); // lui x2,%hi(LINE_C)
                code[i++] = addi(2, 2, LINE_C[11:0]); // addi x2,x2,%lo(LINE_C)
                code[i++] = lui(4, LINE_B); // lui x4,%hi(LINE_B)
                code[i++] = addi(4, 4, LINE_B[11:0]); // addi x4,x4,%lo(LINE_B)
                code[i++] = lui(8, DEVICE); // lui x8,%hi(DEVICE)
                code[i++] = addi(8, 8, DEVICE[11:0]); // addi x8,x8,%lo(DEVICE)
                code[i++] = addi(3, 0, 42); // addi x3,x0,42
                code[i++] = addi(9, 0, SENTINEL); // addi x9,x0,0x123
                expect_load(4 * i, ram_at(LINE_A), "refill with data_error while waiting");
                code[i++] = load(2, 5, 1, 0); // lw x5,0(x1): A
                expect_load(4 * i, ram_at(LINE_C), "second line of the set");
                code[i++] = load(2, 6, 2, 0); // lw x6,0(x2): C
                expect_load(4 * i, ram_at(LINE_A + 12), "warm read of A after C");
                code[i++] = load(2, 7, 1, 12); // lw x7,12(x1)
                expect_load(4 * i, ram_at(LINE_C + 12), "warm read of C after A");
                code[i++] = load(2, 5, 2, 12); // lw x5,12(x2)
                expect_load(4 * i, ram_at(LINE_A + 4), "warm read of A after C");
                code[i++] = load(2, 6, 1, 4); // lw x6,4(x1)
                expect_load(4 * i, ram_at(LINE_C + 4), "warm read of C after A");
                code[i++] = load(2, 7, 2, 4); // lw x7,4(x2)
                faulting_load_pc = 4 * i;
                code[i++] = load(2, 9, 4, 8); // lw x9,8(x4): B, its beat fails
                expect_load(4 * i, ram_at(LINE_A), "A after B's failed refill");
                code[i++] = load(2, 5, 1, 0); // lw x5,0(x1)
                expect_load(4 * i, ram_at(LINE_A + 4), "A after B's failed refill");
                code[i++] = load(2, 6, 1, 4); // lw x6,4(x1)
                expect_load(4 * i, ram_at(LINE_C), "C after B's failed refill");
                code[i++] = load(2, 7, 2, 0); // lw x7,0(x2)
                expect_load(4 * i, 32'h00008877, "lhu from device lanes 6 and 7");
                code[i++] = load(5, 5, 8, 6); // lhu x5,6(x8)
                code[i++] = store(0, 3, 8, 1); // sb x3,1(x8)
                code[i++] = store(0, 3, 8, 7); // sb x3,7(x8)
                expect_load(4 * i, 32'h44332a11, "device bytes after sb to lane 1");
                code[i++] = load(2, 6, 8, 0); // lw x6,0(x8)
                expect_load(4 * i, 32'h2a776655, "device bytes after sb to lane 7");
                code[i++] = load(2, 7, 8, 4); // lw x7,4(x8)
                faulting_store_pc = 4 * i;
                code[i++] = store(2, 3, 8, 24); // sw x3,24(x8): device write fails
                counter_pc = 4 * i;
                code[i++] = load(2, 10, 8, 16); // lw x10,16(x8): counter
                code[i++] = 32'h30405073; // csrwi mie,0
                code[i] = 32'h10500073; // wfi
                i = HANDLER / 4;
                code[i++] = csrr(11, 12'h342); // csrr x11,mcause
                code[i++] = csrr(12, 12'h343); // csrr x12,mtval
                code[i++] = csrr(13, 12'h341); // csrr x13,mepc
                code[i++] = addi(13, 13, 4); // addi x13,x13,4
                code[i++] = csrw(12'h341, 13); // csrw mepc,x13
                code[i] = 32'h30200073; // mret
            endtask

            // Each checked instruction retires exactly once with its expected rd value.
            task automatic check_retired(input word_t pc, input word_t expected, input string access);
                int retired = 0;
                word_t value = 0;
                foreach (records[k]) begin
                    if (!records[k].trap && records[k].pc == pc) begin
                        retired++;
                        assert (records[k].rd_write && records[k].rd == code[pc >> 2][11:7])
                        else begin
                            $fatal(1, "%s: pc=%h did not write its architectural destination x%0d",
                                access, pc, code[pc >> 2][11:7]);
                        end
                        value = records[k].rd_value;
                    end
                end
                assert (retired == 1 && value == expected)
                else begin
                    $fatal(1, "%s: pc=%h retired %0d times with %h, expected once with %h",
                        access, pc, retired, value, expected);
                end
            endtask

            initial begin
                int cycles;
                bit fits;
                word_t mcause_seen[$]; // handler reads, one per trap
                word_t mtval_seen[$];
                word_t mepc_seen[$];
                word_t x9;
                int faulting_retirements;

                fits = RAM_BYTES >= 3 * LINE_BYTES && DEVICE % 8 == 0 &&
                    memory_map_pkg::MMIO_LAST - DEVICE >= 31 &&
                    !memory_map_pkg::is_cacheable(DEVICE) && !memory_map_pkg::is_cacheable(DEVICE + 31);
                if (!fits) begin
                    $display("SKIP: data_access: needs three RAM lines and 32 uncached bytes at an 8-byte-aligned MMIO_BASE");
                    done = 1'b1;
                end
                else begin
`ifdef PRISM_HAS_DCACHE
                    if (!CONFLICTS) begin
                        $display("SKIP: data_access conflicting lines: the RAM window holds fewer than three lines of one set");
                    end
`endif
                    load_program();
                    for (int lane = 0; lane < 8; lane++) begin
                        device_bytes[lane] = 8'h11 * (lane + 1);
                    end
                    repeat (3) begin
                        @(negedge clk);
                    end

                    n_rst = 1;
                    cycles = 0;
                    while (!flushed) begin
                        @(negedge clk);
                        cycles++;
                        assert (cycles < 4000 + EXTRA_SCAN_EDGES)
                        else begin
                            $fatal(1, "data_access did not finish after %0d report records", records.size());
                        end
                    end
                    @(negedge clk);
                    #3;

                    assert (noisy_refill_cycles > 0 && failed_refill_beats > 0)
                    else begin
                        $fatal(1, "data_access: fixture missed its error-while-waiting refill or B's failing beat");
                    end
                    for (int k = 0; k < checks; k++) begin
                        check_retired(checked_pc[k], checked_value[k], checked_access[k]);
                    end
                    assert (counter_reads == 1)
                    else begin
                        $fatal(1, "data_access: counter read completed %0d times", counter_reads);
                    end
                    check_retired(counter_pc, ticks_at_completion, "device read at its completion");

                    x9 = 0;
                    faulting_retirements = 0;
                    foreach (records[k]) begin
                        if (!records[k].trap && (records[k].pc == faulting_load_pc || records[k].pc == faulting_store_pc)) begin
                            faulting_retirements++;
                        end

                        if (!records[k].trap && records[k].rd_write && records[k].rd == 9) begin
                            x9 = records[k].rd_value;
                        end

                        if (!records[k].trap && records[k].pc == HANDLER) begin
                            mcause_seen.push_back(records[k].rd_value);
                        end

                        if (!records[k].trap && records[k].pc == HANDLER + 4) begin
                            mtval_seen.push_back(records[k].rd_value);
                        end

                        if (!records[k].trap && records[k].pc == HANDLER + 8) begin
                            mepc_seen.push_back(records[k].rd_value);
                        end
                    end
                    assert (faulting_retirements == 0 && x9 == SENTINEL)
                    else begin
                        $fatal(1, "data_access: faulting accesses retired %0d times; x9=%h, expected %h",
                            faulting_retirements, x9, SENTINEL);
                    end

                    // First trap: B's load access fault. Second: the failed device store.
                    assert (mcause_seen.size() == 2 && mtval_seen.size() == 2 && mepc_seen.size() == 2 &&
                        mcause_seen[0] == 5 && mtval_seen[0] == FAILING_REFILL && mepc_seen[0] == faulting_load_pc &&
                        mcause_seen[1] == 7 && mtval_seen[1] == FAILING && mepc_seen[1] == faulting_store_pc)
                    else begin
                        $fatal(1, "data_access: handler entries=%0d; expected mcause 5/7, mtval %h/%h, mepc %h/%h",
                            mcause_seen.size(), FAILING_REFILL, FAILING, faulting_load_pc, faulting_store_pc);
                    end
                    $display("CASE: Base data accesses over delayed beats with error while waiting, failed refills and device lanes");
                    done = 1'b1;
                end
            end

            initial begin
                #(2000000 + 10 * longint'(EXTRA_SCAN_EDGES)); // 10 ns per edge
                if (!done) begin
                    $fatal(1, "data_access timeout");
                end
            end
