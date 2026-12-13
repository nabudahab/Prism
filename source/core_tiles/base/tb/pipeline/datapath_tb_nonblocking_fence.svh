// Base executes fences with an always-ready instruction source and delayed data
// and clean responses. Check register and branch progress, ordered probes,
// single retirement, FENCE.I restart, reset, faults, IRQ entry and terminal
// WFI. A lost write-back on the last clean must reach the next CSR snapshot.
// One forced early_access grant checks a fault before the clean independently
// of the admission policy. The tile bench checks dirty RAM visibility.
// Run: make sim source/core_tiles/base/core.toml BENCH=datapath_tb CASE=directed

            bit done = 1'b0;
            logic clk = 1'b0;
            logic n_rst = 1'b0;
            icache_if fetch();
            dcache_if data();
            word_t rom[32];
            int clean_age;
            int access_age;
            int cleans;
            int invalidations;
            int probes;
            int transfers;
            int next_word;
            bit arithmetic_overlap;
            bit branch_overlap;
            bit early_load;
            bit irq_trial = 1'b0;
            bit fault_trial = 1'b0;
            bit fail_load = 1'b0;

            always #5 begin
                if (!done) begin
                    clk = !clk;
                end
            end

            datapath DUT (
                .clk(clk), .n_rst(n_rst), .icache(fetch), .dcache(data),
                .soft_irq(irq_trial && (data.clean || cleans == 1)),
                .timer_irq(1'b0), .external_irq(1'b0)
            );

            assign fetch.hit = n_rst && fetch.read_enable;
            assign fetch.read_data = rom[fetch.address[6:2]];
            assign fetch.access_fault = 1'b0;
            assign fetch.invalidate_done = fetch.invalidate;
            assign data.writeback_failed_line = memory_map_pkg::RAM_BASE;
            assign data.lock_wait = 1'b0;
            assign data.snooped = 1'b0;
            assign data.snooped_address = '0;
            assign data.flushed = data.halt;
            assign data.read_data = 32'd9;
            assign data.access_fault = fail_load && data.read_enable && access_age == 2;
            // Two wait edges exercise request retention. Ten more leave time
            // for the taken branch to reach WB before the first clean ends.
            assign data.hit = (data.read_enable || data.write_enable) && access_age == 2 && !data.access_fault;
            assign data.clean_done = data.clean && clean_age == 10;

            always @(posedge clk) begin
                // Model a registered loss on the last edge of the sixth clean.
                data.writeback_failed <= n_rst && data.clean_done && cleans == 5;
                if (!n_rst) begin
                    clean_age <= 0;
                    access_age <= 0;
                    cleans <= 0;
                    invalidations <= 0;
                    probes <= 0;
                    transfers <= 0;
                    early_load <= 1'b0;
                end
                else begin
                    assert (clean_age == 0 || data.clean)
                    else begin
                        $fatal(1, "Clean dropped before acknowledgement");
                    end
                    if (data.clean) begin
                        assert (transfers == probes && !data.probe_accept && !data.lock &&
                            !data.read_enable && !data.write_enable && !data.halt)
                        else begin
                            $fatal(1, "Data port conflict during clean %0d", cleans);
                        end
                    end
                    if (data.clean_done) begin
                        cleans <= cleans + 1;
                        clean_age <= 0;
                    end
                    else if (data.clean) begin
                        clean_age <= clean_age + 1;
                    end
                    if (fetch.invalidate) begin
                        assert (cleans == 4 && !fetch.read_enable)
                        else begin
                            $fatal(1, "FENCE.I invalidated out of order");
                        end
                        invalidations <= invalidations + 1;
                    end

                    if (data.probe_accept) begin
                        // The last load follows FENCE W,W. A selective policy
                        // can admit it before clean 5, or wait for that clean.
                        assert (data.probe_address == memory_map_pkg::RAM_BASE &&
                            ((fail_load && probes == 1 && cleans == 0) ||
                            (probes < 3 && cleans == probes) ||
                            (probes == 3 && cleans inside {4, 5})))
                        else begin
                            $fatal(1, "Probe %0d after %0d clean acknowledgements", probes, cleans);
                        end
                        if (probes == 3) begin
                            early_load <= cleans == 4;
                        end
                        probes <= probes + 1;
                    end
                    if (data.read_enable || data.write_enable) begin
                        assert (probes == transfers + 1 && data.address == memory_map_pkg::RAM_BASE &&
                            data.write_enable == (transfers == 0 || transfers == 2))
                        else begin
                            $fatal(1, "Lost or reordered access %0d", transfers);
                        end
                        if (transfers == 2) begin
                            // The preceding load leaves WB while the store waits in EX.
                            assert (data.write_data == 9)
                            else begin
                                $fatal(1, "Held store lost its forwarded operand");
                            end
                        end
                        if (data.hit || data.access_fault) begin
                            access_age <= 0;
                            transfers <= transfers + 1;
                        end
                        else begin
                            access_age <= access_age + 1;
                        end
                    end
                end
            end

            always @(negedge clk) begin
                if (!n_rst) begin
                    next_word = 0;
                    arithmetic_overlap = 1'b0;
                    branch_overlap = 1'b0;
                end
                else if (DUT.retired.valid) begin
                    assert (DUT.retired.pc == 4 * next_word)
                    else begin
                        $fatal(1, "Expected retirement at word %0d, got PC %h", next_word, DUT.retired.pc);
                    end
                    if (irq_trial && next_word == 3) begin
                        assert (DUT.retired.trap && cleans == 1 && !DUT.fence_pending && probes == 0 &&
                            DUT.retired.cause == (trap_causes_pkg::INTERRUPT_BIT | trap_causes_pkg::IRQ_SOFTWARE))
                        else begin
                            $fatal(1, "IRQ passed the clean or let the interrupted load issue");
                        end
                    end
                    else if (fault_trial && next_word == 4) begin
                        assert (DUT.retired.trap && cleans == 1 && !data.clean &&
                            (fail_load ? (DUT.retired.cause == trap_causes_pkg::LOAD_ACCESS_FAULT &&
                            transfers == 2) : DUT.retired.cause == trap_causes_pkg::ILLEGAL_INSTRUCTION))
                        else begin
                            $fatal(1, "Younger fault bypassed fence completion");
                        end
                    end
                    else begin
                        assert (!DUT.retired.trap && DUT.retired.instruction == rom[next_word])
                        else begin
                            $fatal(1, "Unexpected instruction or trap at word %0d", next_word);
                        end
                    end
                    if (next_word == 5) begin
                        arithmetic_overlap = data.clean && DUT.retired.rd_write && DUT.retired.rd_value == 42;
                    end
                    if (next_word == 6) begin
                        branch_overlap = data.clean;
                    end
                    if (next_word == 8 || next_word == 14) begin
                        assert (DUT.retired.rd_write && DUT.retired.rd_value == 9)
                        else begin
                            $fatal(1, "Load at word %0d lost its response", next_word);
                        end
                    end
                    if (next_word == 16) begin
                        assert (DUT.retired.rd_write && DUT.retired.rd_value == (memory_map_pkg::RAM_BASE | 1))
                        else begin
                            $fatal(1, "MWBERR read-and-clear missed the final write-back loss");
                        end
                    end
                    next_word = next_word == 6 ? 8 : next_word + 1;
                end
            end

            initial begin
                rom = '{default:32'h00000013}; // addi x0,x0,0
                // Interrupt a held load before it can access the data port.
                rom[0] = 32'h30446073; // csrsi mie,8
                rom[1] = 32'h30046073; // csrsi mstatus,8
                rom[2] = 32'h0ff0000f; // fence iorw,iorw
                rom[3] = 32'h00002203; // lw x4,0(x0)
                repeat (2) begin
                    @(negedge clk);
                end
                #1;
                irq_trial = 1'b1;
                n_rst = 1'b1;
                wait (next_word == 4);
                #1;
                n_rst = 1'b0;
                irq_trial = 1'b0;

                // Round the upper immediate for ADDI's signed low 12 bits.
                rom[0] = ((memory_map_pkg::RAM_BASE + 32'h800) & 32'hfffff000) | 32'hb7; // lui x1,%hi(RAM_BASE)
                rom[1] = {memory_map_pkg::RAM_BASE[11:0], 20'h08093}; // addi x1,x1,%lo(RAM_BASE)
                rom[2] = 32'h0000a023; // sw x0,0(x1)
                rom[3] = 32'h0ff0000f; // fence iorw,iorw
                rom[4] = 32'h00000000; // illegal instruction
                repeat (3) begin
                    @(negedge clk);
                end

                // Reset in the middle of the first clean, then replay it
                // with an illegal successor that must wait for trap entry.
                fault_trial = 1'b1;
                n_rst = 1'b1;
                wait (clean_age == 3);
                @(negedge clk);
                n_rst = 1'b0;
                #1;
                assert (!data.clean && !fetch.invalidate && !DUT.fence_pending)
                else begin
                    $fatal(1, "Reset left a fence request pending");
                end
                repeat (2) begin
                    @(negedge clk);
                end
                #1;
                n_rst = 1'b1;
                wait (next_word == 5);
                #1;
                n_rst = 1'b0;
                // An admitted load that faults still releases the data port.
                // The older clean must finish before the handler starts.
                fail_load = 1'b1;
                rom[3] = 32'h0110000f; // fence w,w
                rom[4] = 32'h0000a203; // lw x4,0(x1)
                repeat (2) begin
                    @(negedge clk);
                end
                #1;
                n_rst = 1'b1;
                wait (DUT.fence_in_mem && DUT.idex_r.valid && DUT.idex_r.control.memory.read);
                @(negedge clk);
                force DUT.early_access = 1'b1;
                @(negedge clk);
                release DUT.early_access;
                wait (next_word == 5);
                #1;
                n_rst = 1'b0;
                fail_load = 1'b0;
                fault_trial = 1'b0;

                rom[3] = 32'h0ff0000f; // fence iorw,iorw
                rom[4] = 32'h02800113; // addi x2,x0,40
                rom[5] = 32'h00210193; // addi x3,x2,2
                // JALR keeps the younger fence speculative even with always-taken prediction.
                rom[6] = PREDICTOR == "always_taken" ? 32'h02000067 : 32'h00000463; // jalr x0,32(x0) or beq x0,x0,+8
                rom[7] = 32'h0ff0000f; // fence iorw,iorw (wrong path)
                rom[8] = 32'h0000a203; // lw x4,0(x1)
                rom[9] = 32'h0330000f; // fence rw,rw
                rom[10] = 32'h0040a023; // sw x4,0(x1)
                rom[11] = 32'h0ff0000f; // fence iorw,iorw
                rom[12] = 32'h0000100f; // fence.i
                rom[13] = 32'h0110000f; // fence w,w
                rom[14] = 32'h0000a283; // lw x5,0(x1)
                rom[15] = 32'h0ff0000f; // fence iorw,iorw
                rom[16] = 32'h7c01f3f3; // csrrci x7,mwberr,3
                rom[17] = 32'h10500073; // wfi
                repeat (2) begin
                    @(negedge clk);
                end
                #1;
                n_rst = 1'b1;
                wait (data.halt);
                @(negedge clk);
                #1;
                assert (arithmetic_overlap && branch_overlap && next_word == 18 && cleans == 6 &&
                    invalidations == 1 && probes == 4 && transfers == 4)
                else begin
                    $fatal(1, "Fence ordering: ALU=%b branch=%b word=%0d cleans=%0d invalidations=%0d probes=%0d transfers=%0d",
                        arithmetic_overlap, branch_overlap, next_word, cleans, invalidations, probes, transfers);
                end
                $display("CASE: FENCE arithmetic and branch overlap, ordered data and traps, early RAM load=%b", early_load);
                done = 1'b1;
            end

            initial begin
                // Allow six cleans, the IRQ and fault trials, reset and pipeline drain.
                repeat (300) begin
                    @(posedge clk);
                end
                $fatal(1, "Non-blocking FENCE timeout at word %0d after %0d cleans", next_word, cleans);
            end
