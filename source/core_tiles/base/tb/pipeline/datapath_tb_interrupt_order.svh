// The datapath runs CSR writes with pending interrupts against immediate cache responses.
// Check the interrupt boundary and saved PC after older writes change interrupt
// eligibility.
// Run: make sim source/core_tiles/base/core.toml BENCH=datapath_tb CASE=directed

            bit done = 1'b0;

            logic clk = 0;
            logic n_rst = 0;
            logic timer_irq = 0;
            logic external_irq = 0;
            always #5 begin
                if (!done) begin
                    clk = !clk;
                end
            end
            icache_if fetch();
            dcache_if data();
            datapath #(.EXTENSIONS(EXTENSIONS)) DUT(.clk(clk), .n_rst(n_rst), .icache(fetch), .dcache(data),
                .soft_irq(1'b0), .timer_irq(timer_irq), .external_irq(external_irq));
            word_t rom[128];
            word_t registers_seen[32];
            int mode;
            int entries;
            int returns;
            int cycles;
            int control_waits;
            int retirements;
            int reported_returns;
            word_t expected_pc;
            word_t expected_cause;
            word_t expected_target;
            assign fetch.hit = n_rst && fetch.read_enable;
            assign fetch.access_fault = 0;
            assign fetch.read_data = rom[fetch.address[8:2]];
            assign fetch.invalidate_done = fetch.invalidate;
            assign data.hit = 0;
            assign data.access_fault = 0;
            assign data.writeback_failed = 0;
            assign data.writeback_failed_line = 0;
            assign data.lock_wait = 1'b0;
            assign data.snooped = 1'b0;
            assign data.snooped_address = '0;
            assign data.read_data = 0;
            assign data.clean_done = data.clean;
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
            // Control writes hold younger decode until eligibility is committed.
            // Count accepted entries; every one is an interrupt.
            logic entry_committed;
            always @(posedge clk) begin
                entry_committed <= n_rst && DUT.trap_request_valid;
                if (n_rst) begin
                    cycles++;
                    if (DUT.mret_accept) begin
                        returns++;
                    end
                    if (DUT.decode_csr_wait && timer_irq) begin
                        control_waits++;
                    end

                    if (DUT.irq_accept || DUT.trap_accept) begin
                        entries++;
                        assert(mode >= 2)
                        else begin
                            $fatal(1, "Older disabling CSR failed to mask IRQ mode=%0d", mode);
                        end

                        if (DUT.irq_accept) begin
                            assert(DUT.irq_pc == expected_pc && DUT.irq_cause == expected_cause)
                            else begin
                                $fatal(1, "Wrong CSR-ordered interrupt boundary mode=%0d pc=%h", mode, DUT.irq_pc);
                            end
                        end
                        else begin
                            $fatal(1, "Unexpected synchronous trap mode=%0d", mode);
                        end
                    end
                    assert(cycles < 500)
                    else begin
                        $fatal(1, "CSR/IRQ ordering timeout mode=%0d", mode);
                    end
                end
            end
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
                    end
                    assert(DUT.csrFile.state.minstret == 64'(retirements) && reported_returns == returns)
                    else begin
                        $fatal(1, "CSR/IRQ retirement mismatch");
                    end

                    // The preceding rising edge applies trap context and redirects together.
                    if (entry_committed) begin
                        assert(DUT.pc == expected_target &&
                            DUT.csrFile.state.mepc == expected_pc && DUT.csrFile.state.mcause == expected_cause)
                        else begin
                            $fatal(1, "Trap used stale/younger CSR context mode=%0d", mode);
                        end

                        timer_irq = 0;
                        external_irq = 0;
                    end
                end
            end
            initial begin
                // Mode key (assert IRQ while the instruction at 0x40 occupies MEM):
                // CSR control writes hold ID; other modes admit one younger instruction
                // while the pending device level reaches registered eligibility.
                // 0: older mie=0 cancels a held timer candidate.
                // 1: older mstatus=0 cancels a held timer candidate.
                // 2: older mtvec=0x180 redirects entry to the handler at 0x180.
                // 3: older mstatus=0x88 supplies the MIE/MPIE context transformed by entry.
                // 4: older mie enable admits the already pending timer at mepc=0x44.
                // 5: older global MIE enable admits the pending timer at mepc=0x44.
                // 6: the timer is taken at a younger ECALL that has not reached MEM, and
                //    the handler skips that PC, so the ECALL never traps.
                // 7: disabled external pending cannot outrank the enabled timer.
                for (mode = 0; mode < 8; mode++) begin
                    n_rst = 0;
                    timer_irq = 0;
                    external_irq = 0;
                    entries = 0;
                    returns = 0;
                    cycles = 0;
                    control_waits = 0;
                    retirements = 0;
                    reported_returns = 0;
                    rom = '{default:32'h13}; // addi x0,x0,0
                    registers_seen = '{default:0};
                    rom[0] = addi(1, 0, 'h100);
                    rom[1] = csr('h305, 0, 1, 1); // csrrw x0,mtvec,x1
                    rom[2] = addi(2, 0, 128);
                    rom[3] = csr('h304, 0, mode == 4 ? 0 : 2, 1); // csrrw x0,mie,x2 (x0 in mode 4)
                    rom[4] = addi(3, 0, 8);
                    rom[5] = csr('h300, 0, mode == 5 ? 0 : 3, 1); // csrrw x0,mstatus,x3 (x0 in mode 5)
                    rom[6] = addi(4, 0, 'h180);
                    rom[7] = addi(5, 0, 'h88);
                    case (mode)
                        0: begin
                            rom['h40 >> 2] = csr('h304, 0, 0, 1); // csrrw x0,mie,x0
                        end

                        1: begin
                            rom['h40 >> 2] = csr('h300, 0, 0, 1); // csrrw x0,mstatus,x0
                        end

                        2: begin
                            rom['h40 >> 2] = csr('h305, 0, 4, 1); // csrrw x0,mtvec,x4
                        end

                        3: begin
                            rom['h40 >> 2] = csr('h300, 0, 5, 1); // csrrw x0,mstatus,x5
                        end

                        4: begin
                            rom['h40 >> 2] = csr('h304, 0, 2, 1); // csrrw x0,mie,x2
                        end

                        5: begin
                            rom['h40 >> 2] = csr('h300, 0, 3, 1); // csrrw x0,mstatus,x3
                        end

                        default: begin
                            rom['h40 >> 2] = addi(6, 6, 1);
                        end
                    endcase
                    rom['h44 >> 2] = mode == 6 ? 32'h00000073 : addi(10, 10, 1); // mode 6: ecall
                    rom['h48 >> 2] = addi(11, 11, 1);
                    rom['h4c >> 2] = addi(12, 12, 1);
                    rom['h50 >> 2] = 32'h30405073; // csrwi mie,0
                    rom['h54 >> 2] = 32'h10500073; // wfi
                    // Install identical handlers at both possible vectors. Only ECALL advances
                    // mepc by four; interrupt return retries the captured instruction boundary.
                    for (int handler = 'h100; handler <= 'h180; handler += 'h80) begin
                        rom[(handler + 0) >> 2] = csr('h342, 13, 0, 2); // csrrs x13,mcause,x0
                        rom[(handler + 4) >> 2] = csr('h341, 14, 0, 2); // csrrs x14,mepc,x0
                        rom[(handler + 8) >> 2] = csr('h300, 15, 0, 2); // csrrs x15,mstatus,x0
                        rom[(handler + 12) >> 2] = mode == 6 ? addi(7, 14, 4) : 32'h13; // else addi x0,x0,0
                        // Mode 6: csrrw x0,mepc,x7; otherwise addi x0,x0,0.
                        rom[(handler + 16) >> 2] = mode == 6 ? csr('h341, 0, 7, 1) : 32'h13;
                        rom[(handler + 20) >> 2] = 32'h30200073; // mret
                    end
                    expected_pc = mode inside {2, 7} ? 'h48 : 'h44;
                    expected_cause = 32'h80000007;
                    expected_target = mode == 2 ? 'h180 : 'h100;
                    repeat (3) begin
                        @(negedge clk);
                    end

                    #1;
                    n_rst = 1;
                    wait(DUT.exmem_r.valid && DUT.exmem_r.instruction.pc == 'h40);
                    #1;
                    timer_irq = 1;
                    external_irq = mode == 7;
                    wait(data.halt);
                    @(negedge clk);
                    #3;
                    assert(registers_seen[10] == (mode == 6 ? 0 : 1) &&
                        registers_seen[11] == 1 && registers_seen[12] == 1)
                    else begin
                        $fatal(1, "Lost/repeated main instruction mode=%0d", mode);
                    end

                    if (mode < 2) begin
                        assert(entries == 0 && returns == 0 && control_waits > 0 && DUT.csrfif.mip_value[MIP_MTIP_BIT])
                        else begin
                            $fatal(1, "Masked candidate not canceled mode=%0d", mode);
                        end
                    end
                    else begin
                        assert(entries == 1 && returns == 1 && registers_seen[13] == expected_cause &&
                            registers_seen[14] == expected_pc && registers_seen[15] == (MSTATUS_MPP_MASK | MSTATUS_MPIE_MASK))
                        else begin
                            $fatal(1, "Incorrect ordered trap context mode=%0d", mode);
                        end
                    end
                    $display("CASE: Base IRQ ordering mode=%0d older CSR enable/vector/status and younger ECALL", mode);
                end
                done = 1'b1;
            end
            initial begin
                #100000;
                if (!done) begin
                    $fatal(1, "CSR/IRQ test timeout");
                end
            end
