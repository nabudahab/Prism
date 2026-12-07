// The tile rearms the timer in software. Use I/D waits of 3/12 and 12/3 cycles and check
// all three timer interrupts.
// Run: make sim source/core_tiles/base/core.toml BENCH=core_tile_tb CASE=directed

            bit done = 1'b0;
            localparam int INSTRUCTION_WAIT = case_index == 0 ? 3 : 12;
            localparam int DATA_WAIT = case_index == 0 ? 12 : 3;
`ifdef PRISM_HAS_DCACHE
            // The cycle limits cover a terminal scan of eight sets; the scan spends one
            // more edge on each further set.
            localparam int EXTRA_SCAN_EDGES = dcache_uarch_pkg::NUM_SETS > 8 ? dcache_uarch_pkg::NUM_SETS - 8 : 0;
`else
            localparam int EXTRA_SCAN_EDGES = 0;
`endif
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
            datapath_report_if report();
            mmio_if timer_bus();
            logic timer_irq;
            logic halted;
            logic flushed;
            core_tile #(.EXTENSIONS(EXTENSIONS)) DUT(.clk(clk), .n_rst(n_rst), .cache_bus(bus), .coherent(coherent), .report(report),
                .halted(halted), .flushed(flushed), .soft_irq(1'b0),
                .timer_irq(timer_irq), .external_irq(1'b0));
            timer timer_device(.bus(timer_bus), .timer_irq(timer_irq));
            word_t rom[256];
            word_t ram[64];
            word_t registers_seen[32];
            word_t expected_pc = 0;
            word_t resume_pc = 0;
            int instruction_age = 0;
            int data_age = 0;
            int cycles = 0;
            int entries = 0;
            int returns = 0;
            int retirements = 0;
            int reported_returns = 0;
            int clears = 0;
            int low_compare_writes = 0;
            int high_compare_writes = 0;
            int memory_stores = 0;
            bit awaiting_resume = 0;
            wire data_active = bus.data_read || bus.data_write;
            wire timer_selected = bus.data_address >= TIMER_BASE && bus.data_address < TIMER_BASE + 16;
            assign bus.instruction_wait = !n_rst || instruction_age < INSTRUCTION_WAIT;
            assign bus.instruction_error = 0;
            assign bus.instruction_data = {rom[(bus.instruction_address + 4) >> 2], rom[bus.instruction_address >> 2]};
            assign bus.data_wait = !n_rst || data_age < DATA_WAIT;
            assign bus.data_error = timer_selected && timer_bus.error;
            assign bus.data_read_data = timer_selected ? timer_bus.read_data :
            {ram[bus.data_address[7:2] + 1], ram[bus.data_address[7:2]]};
            assign timer_bus.clk = clk;
            assign timer_bus.n_rst = n_rst;
            assign timer_bus.valid = data_active && timer_selected && !bus.data_wait;
            assign timer_bus.write = bus.data_write;
            assign timer_bus.address = bus.data_address;
            assign timer_bus.write_data = bus.data_write_data;
            assign timer_bus.byte_enable = bus.data_mask;

            function automatic word_t addi(input int rd,
                input int rs,
                input int imm);
                return {12'(imm), 5'(rs), 3'b000, 5'(rd), 7'h13};
            endfunction
            // CSR builder: op 1=CSRRW, 2=CSRRS, 3=CSRRC; 5/6/7 use immediate zimm.
            // Addresses used here: 0x300 mstatus, 0x304 mie, 0x305 mtvec,
            // 0x341 mepc, 0x342 mcause, 0x344 mip.
            function automatic word_t csr(input int address,
                input int rd,
                input int rs,
                input int op);
                return {12'(address), 5'(rs), 3'(op), 5'(rd), 7'h73};
            endfunction
            function automatic word_t sw(input int rs2,
                input int rs1,
                input int imm);
                return {7'(imm >> 5), 5'(rs2), 5'(rs1), 3'b010, 5'(imm), 7'h23};
            endfunction
            // Branch builder: funct3 op 0=BEQ, 1=BNE, 4=BLT; imm is a byte displacement.
            function automatic word_t branch(input int rs1,
                input int rs2,
                input int imm,
                input int op);
                return {1'(imm >> 12), 6'(imm >> 5), 5'(rs2), 5'(rs1),
                    3'(op), 4'(imm >> 1), 1'(imm >> 11), 7'h63};
            endfunction

            // Score the architectural control-flow sequence independently of internal
            // valid/squash signals. Interrupt entry substitutes the handler PC; MRET
            // restores the saved boundary. Every ordinary instruction must occur once.
            logic return_committed;
            always @(posedge clk) begin
                return_committed <= n_rst && DUT.core.mret_accept;
                if (n_rst) begin
                    cycles++;
                    if (!bus.instruction_read || !bus.instruction_wait) begin
                        instruction_age <= 0;
                    end
                    else begin
                        instruction_age <= instruction_age + 1;
                    end

                    if (!data_active || !bus.data_wait) begin
                        data_age <= 0;
                    end
                    else begin
                        data_age <= data_age + 1;
                    end

                    if (bus.data_write && !bus.data_wait) begin
                        if (timer_selected) begin
                            assert(timer_bus.ready && !timer_bus.error)
                            else begin
                                $fatal(1, "Timer MMIO rejected");
                            end

                            if (bus.data_mask == 8'h0f) begin
                                low_compare_writes++;
                            end
                            else if (bus.data_mask == 8'hf0) begin
                                high_compare_writes++;
                            end
                            else begin
                                $fatal(1, "Unexpected timer lane mask");
                            end

                            if (entries > 0 && timer_irq && bus.data_mask == 8'hf0 && bus.data_write_data[63:32] == '1) begin
                                clears++;
                            end
                        end
                        else begin
                            assert(bus.data_address >= RAM_BASE && bus.data_address < RAM_BASE + 256)
                            else begin
                                $fatal(1, "Unexpected data destination");
                            end

                            for (int lane = 0; lane < 8; lane++) begin
                                if (bus.data_mask[lane]) begin
                                    ram[(bus.data_address[7:0] + lane) >> 2][8*(lane % 4) +: 8]
                                    <= bus.data_write_data[8*lane +: 8];
                                end
                            end
                        end
                    end
                    if (DUT.core.irq_accept) begin
                        assert(timer_irq && DUT.core.irq_cause == 32'h80000007 &&
                            !DUT.core.exmem_r.valid && !DUT.core.memwb_r.valid)
                        else begin
                            $fatal(1, "Invalid timer entry");
                        end

                        assert(DUT.core.irq_pc == expected_pc && entries == returns)
                        else begin
                            $fatal(1, "Timer entry lost architectural boundary expected=%h got=%h", expected_pc, DUT.core.irq_pc);
                        end

                        resume_pc = expected_pc;
                        expected_pc = 'h200;
                        awaiting_resume = 1;
                        entries++;
                    end
                    assert (cycles < 15000 + EXTRA_SCAN_EDGES)
                    else begin
                        $fatal(1, "Real timer timeout entries=%0d pc=%h expected=%h mtime=%h mtimecmp=%h",
                            entries, DUT.core.pc, expected_pc, timer_device.mtime, timer_device.mtimecmp);
                    end
                end
            end

            always @(negedge clk) begin
                if (n_rst) begin
                    #2;
                    if (report.retired[0].valid && !report.retired[0].trap) begin
                        assert(report.retired[0].pc == expected_pc)
                        else begin
                            $fatal(1, "Lost/repeated instruction: expected=%h got=%h", expected_pc, report.retired[0].pc);
                        end

                        expected_pc = report.retired[0].pc_after;
                        retirements++;
                        if (report.retired[0].instruction == 32'h30200073) begin // mret
                            assert(report.retired[0].pc == 'h220 && report.retired[0].pc_after == resume_pc)
                            else begin
                                $fatal(1, "MRET record pc=%h pc_after=%h resume=%h",
                                    report.retired[0].pc, report.retired[0].pc_after, resume_pc);
                            end

                            reported_returns++;
                        end
                        if (report.retired[0].rd_write) begin
                            registers_seen[report.retired[0].rd] = report.retired[0].rd_value;
                        end

                        if (report.retired[0].write_mask != 0 && report.retired[0].memory_address == RAM_BASE) begin
                            memory_stores++;
                        end

                        if (awaiting_resume && report.retired[0].pc == resume_pc) begin
                            awaiting_resume = 0;
                        end

                        if (report.retired[0].pc == 'h21c) begin
                            assert(registers_seen[9] == 32'h80000007 && registers_seen[10] == resume_pc &&
                                registers_seen[11] == (MSTATUS_MPP_MASK | MSTATUS_MPIE_MASK) &&
                                registers_seen[1][MIP_MTIP_BIT])
                            else begin
                                $fatal(1, "Handler observed incorrect timer trap CSRs");
                            end
                        end
                        if (report.retired[0].halt) begin
                            assert(entries == 3 && returns == 3 && reported_returns == 3 && clears == 3 && !awaiting_resume &&
                                registers_seen[8] == 3 && registers_seen[12] == registers_seen[13] &&
                                registers_seen[4] == registers_seen[12] && memory_stores == int'(registers_seen[12]) &&
                                low_compare_writes == 4 && high_compare_writes == 7 &&
                                DUT.core.csrFile.state.mstatus[MSTATUS_MIE_BIT])
                            else begin
                                $fatal(1, "Periodic timer/result mismatch entries=%0d returns=%0d clears=%0d stores=%0d x12=%0d x13=%0d low=%0d high=%0d",
                                    entries, returns, clears, memory_stores, registers_seen[12], registers_seen[13], low_compare_writes, high_compare_writes);
                            end

                            wait(flushed);
                            assert(ram[0] == registers_seen[12])
                            else begin
                                $fatal(1, "Final dirty data was lost");
                            end

                            $display("CASE: Base real timer: 3 software-rearmed interrupts, exact resume, cache/MMIO waits I=%0d D=%0d", INSTRUCTION_WAIT, DATA_WAIT);
                            done = 1'b1;
                        end
                    end
                    if (return_committed) begin
                        assert(!timer_irq && !DUT.core.csrfif.mip_value[MIP_MTIP_BIT])
                        else begin
                            $fatal(1, "Handler failed to clear timer before MRET irq=%b mip=%h compare=%h", timer_irq, DUT.core.csrfif.mip_value, timer_device.mtimecmp);
                        end

                        returns++;
                    end
                    assert(DUT.core.csrFile.state.minstret == 64'(retirements) && reported_returns == returns)
                    else begin
                        $fatal(1, "Integrated timer retirement counter mismatch");
                    end
                end
            end

            initial begin
                rom = '{default:32'h13}; // addi x0,x0,0
                ram = '{default:0};
                registers_seen = '{default:0};
                // Program mtimecmp high first to clear its reset-pending level. The loop arms
                // three deadlines, stores a progress count and waits for the handler count to change.
                // Timer offsets: 0/4 are mtime low/high, 8/12 are mtimecmp low/high.
                rom[0] = {TIMER_BASE[31:12], 5'd5, 7'h37};
                rom[1] = addi(5, 5, int'(TIMER_BASE[11:0]));
                rom[2] = addi(6, 0, -1);
                rom[3] = sw(6, 5, 12); // high first: clear reset-pending timer
                rom[4] = sw(6, 5, 8);
                rom[5] = addi(1, 0, 'h200);
                rom[6] = csr('h305, 0, 1, 1); // csrrw x0,mtvec,x1
                rom[7] = addi(2, 0, 128);
                rom[8] = csr('h304, 0, 2, 1); // csrrw x0,mie,x2
                rom[9] = addi(3, 0, 8);
                rom[10] = csr('h300, 0, 3, 2); // csrrs x0,mstatus,x3
                rom[11] = {RAM_BASE[31:12], 5'd7, 7'h37};
                rom['h40 >> 2] = addi(14, 8, 0);
                rom['h44 >> 2] = 32'h0002a303; // lw x6,0(x5)
                rom['h48 >> 2] = addi(6, 6, 60);
                rom['h4c >> 2] = sw(6, 5, 8);
                rom['h50 >> 2] = sw(0, 5, 12); // clear high half to arm deadline
                rom['h54 >> 2] = addi(12, 12, 1);
                rom['h58 >> 2] = sw(12, 7, 0);
                rom['h5c >> 2] = addi(13, 13, 1);
                rom['h60 >> 2] = branch(8, 14, -12, 0);
                rom['h64 >> 2] = addi(15, 0, 3);
                rom['h68 >> 2] = branch(8, 15, -40, 1);
                rom['h6c >> 2] = 32'h0003a203; // lw x4,0(x7)
                rom['h70 >> 2] = 32'h30405073; // csrwi mie,0
                rom['h74 >> 2] = 32'h10500073; // wfi
                // Handler snapshots cause/resume/status/pending bits, increments its count,
                // then raises mtimecmp high to clear the device level before MRET. It reuses
                // x1 and x2, which only the setup before rom[10] enables interrupts reads.
                rom['h200 >> 2] = csr('h342, 9, 0, 2); // csrrs x9,mcause,x0
                rom['h204 >> 2] = csr('h341, 10, 0, 2); // csrrs x10,mepc,x0
                rom['h208 >> 2] = csr('h300, 11, 0, 2); // csrrs x11,mstatus,x0
                rom['h20c >> 2] = csr('h344, 1, 0, 2); // csrrs x1,mip,x0
                rom['h210 >> 2] = addi(8, 8, 1);
                rom['h214 >> 2] = addi(2, 0, -1);
                rom['h218 >> 2] = sw(2, 5, 12); // device service clears level; entry did not
                rom['h21c >> 2] = 32'h00000013; // addi x0,x0,0
                rom['h220 >> 2] = 32'h30200073; // mret
                repeat (3) begin
                    @(negedge clk);
                end

                #1;
                n_rst = 1;
            end
            initial begin
                #(2000000 + 10 * longint'(EXTRA_SCAN_EDGES)); // 10 ns per edge
                if (!done) begin
                    $fatal(1, "Real timer test timeout");
                end
            end
