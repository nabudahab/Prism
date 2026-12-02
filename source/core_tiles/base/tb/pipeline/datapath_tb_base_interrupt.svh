// The Base datapath executes IRQ and MRET sequences with delayed data completion. Check
// interrupt boundaries, source priority and retirement accounting.
// Run: make sim source/core_tiles/base/core.toml BENCH=datapath_tb CASE=directed

            bit done = 1'b0;

            logic clk = 0;
            logic n_rst = 0;
            always #5 begin
                if (!done) begin
                    clk = !clk;
                end
            end
            logic soft_irq = 0;
            logic timer_irq = 0;
            logic external_irq = 0;
            logic fetch_allowed = 0;
            icache_if fetch();
            dcache_if data();
            datapath #(.EXTENSIONS(EXTENSIONS)) DUT(.clk(clk), .n_rst(n_rst), .icache(fetch), .dcache(data),
                .soft_irq(soft_irq), .timer_irq(timer_irq), .external_irq(external_irq));
            word_t rom[256];
            word_t registers_seen[32];
            bit retired_main[256];
            int trial = 0;
            int cycles = 0;
            int age = 0;
            int traps = 0;
            int returns = 0;
            int writes = 0;
            int loads = 0;
            int holds = 0;
            int retirements = 0;
            int reported_returns = 0;
            word_t saved_mepc;
            word_t expected_cause;
            word_t saved_address;
            logic [1:0] saved_op;
            bit armed = 0;
            bit older_retired = 0;
            bit entry_seen = 0;
            wire active = data.read_enable || data.write_enable;
            wire same_request = data.address == saved_address &&
                {data.write_enable, data.read_enable} == saved_op;
            assign fetch.hit = n_rst && fetch.read_enable && fetch_allowed;
            assign fetch.access_fault = 0;
            assign fetch.read_data = rom[fetch.address[9:2]];
            assign data.hit = n_rst && active && same_request && age >= 16;
            assign data.access_fault = 0;
            assign data.writeback_failed = 0;
            assign data.writeback_failed_line = 0;
            assign data.lock_wait = 1'b0;
            assign data.snooped = 1'b0;
            assign data.snooped_address = '0;
            assign data.read_data = 32'h1234abcd;
            assign data.clean_done = data.clean;
            assign fetch.invalidate_done = fetch.invalidate;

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

            // Track delayed requests and accepted memory effects; IRQ hold must suppress EX
            // requests/redirects until older MEM/WB work has drained.
            logic entry_committed;
            always @(posedge clk) begin
                entry_committed <= n_rst && DUT.trap_request_valid;
                if (n_rst) begin
                    cycles++;
                    if (DUT.mret_accept) begin
                        returns++;
                    end
                    if (!active || !same_request) begin
                        saved_address <= data.address;
                        saved_op <= {data.write_enable, data.read_enable};
                        age <= 0;
                    end
                    else begin
                        age <= age + 1;
                    end

                    if (active && data.hit) begin
                        if (data.write_enable) begin
                            assert(data.address == 'h204 && data.write_data == 37)
                            else begin
                                $fatal(1, "Wrong-path or corrupt store trial=%0d", trial);
                            end

                            writes++;
                        end
                        else begin
                            loads++;
                        end
                    end
                    if (DUT.irq_hold && DUT.idex_r.valid) begin
                        holds++;
                        assert(!DUT.ex_fire && !data.probe_accept && !DUT.exmem_n.valid && !DUT.redirect_ex)
                        else begin
                            $fatal(1, "Interrupted EX produced a request/redirect");
                        end
                    end
                    if (DUT.irq_accept) begin
                        assert(armed && !DUT.exmem_r.valid && !DUT.memwb_r.valid)
                        else begin
                            $fatal(1, "Entry overtook older instructions");
                        end

                        assert(DUT.irq_cause == expected_cause)
                        else begin
                            $fatal(1, "Interrupt priority mismatch");
                        end

                        saved_mepc = DUT.irq_pc;
                        if (trial < 6 || trial >= 8) begin
                            assert(older_retired && loads == (trial == 8 ? 0 : 1) && saved_mepc == 'h44 && writes == (trial == 8 ? 1 : 0))
                            else begin
                                $fatal(1, "Wrong EX boundary trial=%0d pc=%h", trial, saved_mepc);
                            end
                        end
                        else begin
                            assert(saved_mepc == 'h40)
                            else begin
                                $fatal(1, "Wrong empty-EX boundary trial=%0d pc=%h", trial, saved_mepc);
                            end
                        end
                        assert(!retired_main[saved_mepc >> 2])
                        else begin
                            $fatal(1, "Interrupted instruction retired");
                        end

                        traps++;
                        entry_seen = 1;
                    end
                    assert(cycles < 1500)
                    else begin
                        $fatal(1, "Interrupt timeout trial=%0d", trial);
                    end
                end
            end

            // Sample the retirement record and counter after their shared commit edge.
            always @(negedge clk) begin
                if (n_rst) begin
                    #2;
                    if (DUT.retired.valid && !DUT.retired.trap) begin
                        retirements++;
                        if (DUT.retired.instruction == 32'h30200073) begin // mret
                            reported_returns++;
                        end

                        if (DUT.retired.rd_write) begin
                            registers_seen[DUT.retired.rd] = DUT.retired.rd_value;
                        end

                        if (DUT.retired.pc < 'h100) begin
                            assert(!retired_main[DUT.retired.pc >> 2])
                            else begin
                                $fatal(1, "Main instruction retired twice @%h", DUT.retired.pc);
                            end

                            retired_main[DUT.retired.pc >> 2] = 1;
                            if (DUT.retired.pc == 'h40) begin
                                older_retired = 1;
                            end
                        end
                    end
                    assert(DUT.csrFile.state.minstret == 64'(retirements) && reported_returns == returns)
                    else begin
                        $fatal(1, "Lost/duplicated retirement around entry/MRET counter=%0d reports=%0d returns=%0d", DUT.csrFile.state.minstret, retirements, returns);
                    end

                    // The preceding rising edge applies trap context and redirects together.
                    if (entry_committed && entry_seen) begin
                        assert(DUT.csrFile.state.mepc == saved_mepc &&
                            DUT.csrFile.state.mcause == expected_cause && DUT.csrFile.state.mtval == 0 &&
                            DUT.csrFile.state.mstatus == (MSTATUS_MPP_MASK | MSTATUS_MPIE_MASK))
                        else begin
                            $fatal(1, "Incorrect hardware trap context");
                        end

                        assert(DUT.csrfif.mtvec_value == 'h100)
                        else begin
                            $fatal(1, "Interrupted EX mtvec write affected entry target");
                        end

                        // Source clearing is external to trap entry. Hold it through the
                        // entry edge, then remove it so MRET can resume this trial once.
                        if (trial != 9 || traps == 2) begin
                            soft_irq = 0;
                            timer_irq = 0;
                            external_irq = 0;
                        end
                    end
                end
            end

            initial begin
                // Trial key (the source stays pending through entry; trial 9 through two entries):
                // 0: timer IRQ interrupts a store held in EX behind an older load.
                // 1: timer IRQ interrupts a taken branch; its resumed redirect skips poisoned work.
                // 2: timer IRQ interrupts an mtvec write that waits in ID behind the load;
                //    entry still uses committed mtvec=0x100.
                // 3: timer IRQ interrupts an MSTATUS clear that waits in ID; the resumed
                //    clear disables MIE.
                // 4: software+timer pending; software cause 3 wins over timer cause 7.
                // 5: external+software+timer pending; external cause 11 wins.
                // 6: timer IRQ at an empty EX with one held decode packet, mepc=0x40.
                // 7: timer IRQ with empty decode/backend; the fetch PC supplies mepc=0x40.
                // 8: timer IRQ follows an older delayed store; resume performs the younger store once.
                // 9: a level held across MRET re-enters before the interrupted store executes.
                for (trial = 0; trial < 10; trial++) begin
                    n_rst = 0;
                    fetch_allowed = 0;
                    soft_irq = 0;
                    timer_irq = 0;
                    external_irq = 0;
                    cycles = 0;
                    age = 0;
                    traps = 0;
                    returns = 0;
                    writes = 0;
                    loads = 0;
                    holds = 0;
                    retirements = 0;
                    reported_returns = 0;
                    armed = 0;
                    older_retired = 0;
                    entry_seen = 0;
                    saved_address = 0;
                    saved_op = 0;
                    saved_mepc = 0;
                    registers_seen = '{default:0};
                    retired_main = '{default:0};
                    rom = '{default:32'h13}; // addi x0,x0,0
                    rom[0] = addi(1, 0, 'h100);
                    rom[1] = csr('h305, 0, 1, 1); // csrrw x0,mtvec,x1
                    // mie=0x888 enables machine software/timer/external bits 3/7/11.
                    rom[2] = 32'h00001137; // lui x2,0x1
                    rom[3] = addi(2, 2, -'h778);
                    rom[4] = csr('h304, 0, 2, 1); // csrrw x0,mie,x2
                    rom[5] = addi(3, 0, 8);
                    rom[6] = csr('h300, 0, 3, 2); // csrrs x0,mstatus,x3
                    rom[7] = addi(5, 0, 'h200);
                    rom[8] = addi(6, 0, 37);
                    rom[9] = addi(4, 0, 'h180);
                    rom['h40 >> 2] = trial == 8 ? sw(6, 5, 4) : 32'h0002a383; // trial 8: sw x6,4(x5); else lw x7,0(x5)
                    // Trial 1: beq x0,x0,+12. Trial 2: csrrw x0,mtvec,x4.
                    // Trial 3: csrrc x0,mstatus,x3. Otherwise: sw x6,4(x5).
                    rom['h44 >> 2] = trial == 1 ? 32'h00000663 :
                    trial == 2 ? csr('h305, 0, 4, 1) :
                    trial == 3 ? csr('h300, 0, 3, 3) : sw(6, 5, 4);
                    rom['h48 >> 2] = trial == 1 ? sw(0, 5, 8) : addi(8, 8, 1);
                    rom['h4c >> 2] = trial == 1 ? 32'h00000000 : addi(9, 9, 1); // illegal zero instruction
                    rom['h50 >> 2] = addi(10, 10, 1);
                    rom['h54 >> 2] = 32'h30405073; // csrwi mie,0
                    rom['h58 >> 2] = 32'h10500073; // wfi
                    rom['h100 >> 2] = csr('h342, 11, 0, 2); // csrrs x11,mcause,x0
                    rom['h104 >> 2] = csr('h341, 12, 0, 2); // csrrs x12,mepc,x0
                    rom['h108 >> 2] = csr('h300, 13, 0, 2); // csrrs x13,mstatus,x0
                    rom['h10c >> 2] = addi(14, 14, 1);
                    rom['h110 >> 2] = 32'h30200073; // mret
                    // Exercise the individual sources and their simultaneous priority.
                    // mcause bit 31 marks an interrupt; low causes are MSIP=3, MTIP=7, MEIP=11.
                    expected_cause = trial == 4 ? 32'h80000003 :
                    trial == 5 ? 32'h8000000b : 32'h80000007;
                    repeat (3) begin
                        @(negedge clk);
                    end

                    #1;
                    n_rst = 1;
                    // Pending bits remain readable while both enable layers are off.
                    soft_irq = 1;
                    timer_irq = 1;
                    external_irq = 1;
                    repeat (4) begin
                        @(negedge clk);
                    end

                    #1;
                    assert(DUT.csrfif.mip_value == 'h888 && traps == 0)
                    else begin
                        $fatal(1, "Masked sources absent from mip or took a trap");
                    end

                    soft_irq = 0;
                    timer_irq = 0;
                    external_irq = 0;
                    fetch_allowed = 1;
                    if (trial == 2 || trial == 3) begin
                        wait(DUT.ifid_r.valid && DUT.ifid_r.instruction.pc == 'h44 && !DUT.idex_r.valid &&
                            active && !data.hit);
                        @(negedge clk);
                        #1;
                    end
                    else if (trial < 6 || trial >= 8) begin
                        wait(DUT.idex_r.valid && DUT.idex_r.instruction.pc == 'h44 && active && !data.hit);
                        @(negedge clk);
                        #1;
                    end
                    else begin
                        // Stop at an empty EX with either held decode or no packet.
                        wait(fetch.address == 'h40);
                        fetch_allowed = 0;
                        if (trial == 6) begin
                            // Admit exactly one decode packet; backend has drained.
                            wait(!DUT.idex_r.valid && !DUT.exmem_r.valid && !DUT.memwb_r.valid);
                            @(negedge clk);
                            #1;
                            fetch_allowed = 1;
                            @(posedge clk);
                            #1;
                            fetch_allowed = 0;
                            assert(DUT.ifid_r.valid && !DUT.idex_r.valid)
                            else begin
                                $fatal(1, "Missing held decode boundary");
                            end
                        end
                        else begin
                            wait(!DUT.ifid_r.valid && !DUT.idex_r.valid && !DUT.exmem_r.valid && !DUT.memwb_r.valid);
                            @(negedge clk);
                            #1;
                        end
                    end
                    armed = 1;
                    soft_irq = trial == 4 || trial == 5;
                    external_irq = trial == 5;
                    timer_irq = 1;
                    wait(entry_seen);
                    fetch_allowed = 1;
                    wait(data.halt);
                    @(negedge clk);
                    #3;
                    assert(traps == (trial == 9 ? 2 : 1) && returns == traps && reported_returns == returns &&
                        (trial >= 6 || trial == 2 || trial == 3 || holds > 0) && registers_seen[11] == expected_cause &&
                        registers_seen[12] == saved_mepc && registers_seen[13] == (MSTATUS_MPP_MASK | MSTATUS_MPIE_MASK) &&
                        registers_seen[14] == 32'(traps) && registers_seen[10] == 1)
                    else begin
                        $fatal(1, "Handler/resume mismatch trial=%0d traps=%0d returns=%0d", trial, traps, returns);
                    end

                    assert(writes == ((trial == 1 || trial == 2 || trial == 3) ? 0 : (trial == 8 ? 2 : 1)) && loads == (trial == 8 ? 0 : 1))
                    else begin
                        $fatal(1, "Memory effects duplicated or missing trial=%0d", trial);
                    end

                    if (trial == 1) begin
                        assert(!retired_main['h48 >> 2] && !retired_main['h4c >> 2])
                        else begin
                            $fatal(1, "Wrong branch path survived interrupt");
                        end
                    end

                    assert(DUT.csrFile.state.mstatus[MSTATUS_MIE_BIT] == (trial != 3))
                    else begin
                        $fatal(1, "MRET/resumed CSR enable mismatch");
                    end

                    $display("CASE: Base IRQ trial=%0d exact EX/empty boundary, source=%h, memory and MRET", trial, expected_cause);
                end
                done = 1'b1;
            end
            initial begin
                #200000;
                if (!done) begin
                    $fatal(1, "Directed IRQ test timeout");
                end
            end
