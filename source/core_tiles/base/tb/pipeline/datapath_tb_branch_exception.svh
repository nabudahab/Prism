// The datapath resolves branch, JAL and JALR targets while the fetch stub can fault.
// Check target alignment for the selected ISA and priority over speculative fetch faults.
// Run: make sim source/core_tiles/base/core.toml BENCH=datapath_tb CASE=directed

            bit done = 1'b0;

            logic clk = 0;
            logic n_rst = 0;
            always #5 begin
                if (!done) begin
                    clk = !clk;
                end
            end
            icache_if fetch();
            dcache_if data();
            datapath #(.EXTENSIONS(EXTENSIONS)) DUT(clk, n_rst, fetch, data, 1'b0, 1'b0, 1'b0);
            word_t instruction;
            assign fetch.access_fault = 0;
            assign fetch.invalidate_done = fetch.invalidate;
            assign fetch.hit = n_rst && fetch.read_enable;
            always_comb begin
                case (fetch.address)
                    0: begin
                        fetch.read_data = instruction;
                    end

                    4: begin
                        fetch.read_data = 32'h30405073; // csrwi mie,0
                    end

                    default: begin
                        fetch.read_data = 32'h10500073; // wfi
                    end
                endcase
            end
            assign data.hit = 0;
            assign data.access_fault = 0;
            assign data.writeback_failed = 0;
            assign data.writeback_failed_line = 0;
            assign data.lock_wait = 1'b0;
            assign data.snooped = 1'b0;
            assign data.snooped_address = '0;
            assign data.read_data = 0;
            assign data.flushed = data.halt;
            assign data.clean_done = data.clean;
            // Each case resets the datapath and selects one instruction at PC 0. A fault
            // advances through EX, holds in MEM and captures the bad target in mtval.
            task automatic check(input word_t insn,
                input bit fault,
                input word_t target);
                @(negedge clk);
                n_rst = 0;
                instruction = insn;
                repeat (2) begin
                    @(negedge clk);
                end
                n_rst = 1;
                wait (datapath_tb.directed.branch_exception.DUT.idex_r.valid && datapath_tb.directed.branch_exception.DUT.idex_r.instruction.pc == 0);
                #1;
                assert (datapath_tb.directed.branch_exception.DUT.branch_target_ex == target && datapath_tb.directed.branch_exception.DUT.execute_fault.valid == fault && datapath_tb.directed.branch_exception.DUT.ex_fire)
                else begin
                    $fatal(1, "Branch/jump fault detection: insn=%h target=%h", insn, datapath_tb.directed.branch_exception.DUT.branch_target_ex);
                end

                if (fault) begin
                    @(posedge clk);
                    #1;
                    assert (datapath_tb.directed.branch_exception.DUT.exmem_r.valid && datapath_tb.directed.branch_exception.DUT.exmem_r.control == '0 &&
                        datapath_tb.directed.branch_exception.DUT.memory_trap && datapath_tb.directed.branch_exception.DUT.exmem_exception.cause == 0 &&
                        datapath_tb.directed.branch_exception.DUT.exmem_r.instruction.pc == 0 && datapath_tb.directed.branch_exception.DUT.exmem_exception.mtval == target && !datapath_tb.directed.branch_exception.DUT.mem_fire)
                    else begin
                        $fatal(1, "Bad target attributed to wrong instruction or normal effects enabled");
                    end

                    wait (datapath_tb.directed.branch_exception.DUT.csrfif.trap_enter);
                    @(posedge clk);
                    #1;
                    assert (!datapath_tb.directed.branch_exception.DUT.trap_request_valid && datapath_tb.directed.branch_exception.DUT.csrFile.state.mcause == 0 &&
                        datapath_tb.directed.branch_exception.DUT.csrfif.mepc_value == 0 && datapath_tb.directed.branch_exception.DUT.csrFile.state.mtval == target)
                    else begin
                        $fatal(1, "Bad target trap capture");
                    end

                    assert (!datapath_tb.directed.branch_exception.DUT.idex_r.valid && !datapath_tb.directed.branch_exception.DUT.exmem_r.valid)
                    else begin
                        $fatal(1, "Acknowledged branch/link fault remained occupied");
                    end
                end
                else begin
                    assert (!datapath_tb.directed.branch_exception.DUT.execute_fault.valid)
                    else begin
                        $fatal(1, "Nonfaulting branch/jump raised exception");
                    end
                end
            endtask
            initial begin
                instruction = 32'h13; // addi x0,x0,0
                check(32'h00000163, !C_EXTENSION, 2); // beq x0,x0,+2
                check(32'h00001163, 0, 2); // bne x0,x0,+2
                check(32'h002000ef, !C_EXTENSION, 2); // jal x1,+2
                check(32'h004000ef, 0, 4); // jal x1,+4
                check(32'h002000e7, !C_EXTENSION, 2); // jalr x1,2(x0)
                check(32'h003000e7, !C_EXTENSION, 2); // jalr x1,3(x0); JALR clears bit zero before checking
                check(32'h001000e7, 0, 0); // jalr x1,1(x0)
                $display("CASE: taken/aligned branch and jump guards, JALR masking, fault attribution");
                done = 1'b1;
            end
            initial begin
                #3000;
                if (!done) begin
                    $fatal(1, "Branch exception timeout");
                end
            end
