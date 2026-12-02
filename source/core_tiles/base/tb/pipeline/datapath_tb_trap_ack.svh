// Drive five fault types with forced or natural trap acceptance and an optional older
// load. Trials 0 through 19 check fault stability and the trap commit edge. Trial 20
// checks cancellation of a wrong-path ECALL.
// Run: make sim source/core_tiles/base/core.toml BENCH=datapath_tb CASE=directed

            bit done = 1'b0;
            // Fault key: 0=ECALL, 1=EBREAK, 2=illegal word, 3=misaligned LW, 4=misaligned SH.
            localparam int FAULT = (case_index % 20) / 4;
            localparam logic [31:0] FAULT_INSN = FAULT == 0 ? 32'h00000073 : // ecall
                FAULT == 1 ? 32'h00100073 : // ebreak
                FAULT == 2 ? 32'hffffffff : // illegal word
                FAULT == 3 ? 32'h00102083 : 32'h000010a3; // lw x1,1(x0); sh x0,1(x0)
            localparam logic [7:0] EXPECT_CAUSE = FAULT == 0 ? 11 : FAULT == 1 ? 3 :
                FAULT == 2 ? 2 : FAULT == 3 ? 4 : 6;
            localparam logic [31:0] EXPECT_MTVAL = FAULT == 2 ? FAULT_INSN : FAULT >= 3 ? 1 : 0;
            localparam bit CANCEL_WITH_BRANCH = case_index == 20;
            localparam bit OLDER_LOAD = case_index < 20 && case_index % 4 >= 2;
            localparam bit AUTOMATIC = case_index % 2 != 0;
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
            assign fetch.hit = n_rst && fetch.read_enable;
            assign fetch.access_fault = 0;
            always_comb begin
                case (fetch.address)
                    0: begin
                        fetch.read_data = 32'h10000093; // addi x1,x0,256
                    end

                    4: begin
                        fetch.read_data = CANCEL_WITH_BRANCH ? 32'h00108663 : 32'h30509073; // beq x1,x1,+12; csrrw x0,mtvec,x1
                    end

                    8: begin
                        fetch.read_data = OLDER_LOAD ? 32'h00002103 : FAULT_INSN; // lw x2,0(x0)
                    end

                    12: begin
                        fetch.read_data = OLDER_LOAD ? FAULT_INSN : 32'h00002023; // sw x0,0(x0); Younger store must not escape.
                    end

                    16: begin
                        fetch.read_data = OLDER_LOAD ? 32'h00002023 : 32'h30405073; // sw x0,0(x0); csrwi mie,0
                    end

                    20: begin
                        fetch.read_data = OLDER_LOAD ? 32'h30405073 : 32'h10500073; // csrwi mie,0; wfi
                    end

                    24: begin
                        fetch.read_data = 32'h10500073; // wfi
                    end

                    'h100: begin
                        fetch.read_data = 32'h34102573; // csrrs x10,mepc,x0
                    end

                    'h104: begin
                        fetch.read_data = 32'h342025f3; // csrrs x11,mcause,x0
                    end

                    'h108: begin
                        fetch.read_data = 32'h34302673; // csrrs x12,mtval,x0
                    end

                    'h10c: begin
                        fetch.read_data = 32'h30405073; // csrwi mie,0
                    end

                    'h110: begin
                        fetch.read_data = 32'h10500073; // wfi
                    end

                    default: begin
                        fetch.read_data = 32'h13; // addi x0,x0,0
                    end
                endcase
            end
            logic allow_data = 0;
            assign data.hit = (data.read_enable || data.write_enable) && (!OLDER_LOAD || allow_data);
            assign data.access_fault = 0;
            assign data.writeback_failed = 0;
            assign data.writeback_failed_line = 0;
            assign data.lock_wait = 1'b0;
            assign data.snooped = 1'b0;
            assign data.snooped_address = '0;
            assign data.read_data = 0;
            assign data.flushed = data.halt;
            localparam word_t FAULT_PC = OLDER_LOAD ? 12 : 8;
            bit saw_cancel = 0;
            int captures = 0;
            int completed_loads = 0;
            bit saw_pc_read = 0;
            bit saw_cause_read = 0;
            bit saw_value_read = 0;
            always @(negedge clk) begin
                if (n_rst && DUT.csrfif.trap_enter) begin
                    captures++;
                end
            end

            // Watch the handler's WB values independently of the trap payload checks.
            // Every observed store is younger than the selected fault and must be suppressed.
            always @(posedge clk) begin
                if (n_rst) begin
                    if (data.read_enable && data.hit) begin
                        completed_loads++;
                    end
                    if (DUT.redirect_ex && DUT.ifid_r.valid && DUT.ifid_r.instruction.encoding.raw == 32'h00000073) begin // ecall
                        saw_cancel = 1;
                    end

                    assert (!data.write_enable)
                    else begin
                        $fatal(1, "Younger store escaped squash");
                    end

                    if (DUT.memwb_r.valid && DUT.wb_write.enable) begin
                        case (DUT.memwb_r.instruction.pc)
                            'h100: begin
                                saw_pc_read = 1;
                                assert (DUT.wb_write.value == FAULT_PC)
                                else begin
                                    $fatal(1, "Handler read wrong mepc");
                                end
                            end

                            'h104: begin
                                saw_cause_read = 1;
                                assert (DUT.wb_write.value == {24'b0, EXPECT_CAUSE})
                                else begin
                                    $fatal(1, "Handler read wrong cause");
                                end
                            end

                            'h108: begin
                                saw_value_read = 1;
                                assert (DUT.wb_write.value == EXPECT_MTVAL)
                                else begin
                                    $fatal(1, "Handler read wrong mtval");
                                end
                            end

                            default: begin
                                ;
                            end
                        endcase
                    end
                end
            end
            initial begin : stimulus
                #1; // Apply hierarchical overrides after interface initialization.
                // Deliberately hold acceptance to test metadata retention first.
                if (!AUTOMATIC && !CANCEL_WITH_BRANCH) begin
                    force DUT.trap_accept = 1'b0;
                end

                repeat (2) begin
                    @(negedge clk);
                end
                n_rst = 1;
                if (CANCEL_WITH_BRANCH) begin
                    wait (data.halt);
                    @(negedge clk);
                    #1;
                    assert (saw_cancel && captures == 0 && DUT.csrfif.mepc_value == 0)
                    else begin
                        $fatal(1, "Older branch did not cancel wrong-path trap");
                    end

                    $display("CASE: older branch cancels wrong-path exception before CSR capture");
                    done = 1'b1;
                    disable stimulus;
                end
                if (OLDER_LOAD) begin
                    // The older read occupies MEM, so the fault behind it cannot
                    // trap until the read completes.
                    wait (data.read_enable);
                    repeat (2) begin
                        @(posedge clk);
                        #1;
                        assert (!DUT.memory_trap && !data.hit && !DUT.trap_request_valid && captures == 0)
                        else begin
                            $fatal(1, "Trap accepted before the older load completed");
                        end
                    end
                    @(negedge clk);
                    allow_data = 1;
                    @(posedge clk);
                    #1;
                    assert (completed_loads == 1)
                    else begin
                        $fatal(1, "Older load did not complete before the fault reached MEM");
                    end
                end
                wait (DUT.memory_trap);
                if (!AUTOMATIC) begin
                    repeat (4) begin
                        @(posedge clk);
                        #1;
                        assert (DUT.memory_trap &&
                            DUT.exmem_r.instruction.pc == FAULT_PC && DUT.exmem_exception.cause == EXPECT_CAUSE &&
                            DUT.exmem_exception.mtval == EXPECT_MTVAL && !DUT.trap_request_valid)
                        else begin
                            $fatal(1, "Fault changed/disappeared before acceptance");
                        end
                    end
                    assert (DUT.csrfif.mtvec_value == 'h100 && DUT.csrfif.mepc_value == 0)
                    else begin
                        $fatal(1, "Older mtvec write not committed or trap captured too early");
                    end

                    // Release acceptance to isolate the CSR-capture/redirect edge ordering.
                    release DUT.trap_accept;
                    #1;
                    assert (DUT.trap_accept && !DUT.csrfif.trap_enter && !DUT.trap_request_valid)
                    else begin
                        $fatal(1, "Acceptance must wait for the rising-edge request register");
                    end
                end
                wait (DUT.csrfif.trap_enter);
                // Request validity starts at acceptance; CSR state must still wait
                // for the next rising edge, and the faulting packet remains in MEM.
                assert (DUT.trap_request_valid && DUT.csrfif.mepc_value == 0 && DUT.pc != 'h100 &&
                    DUT.memory_trap)
                else begin
                    $fatal(1, "Registered request updated CSRs before the commit edge");
                end

                @(negedge clk);
                #1;
                assert (DUT.trap_request_valid && DUT.csrfif.mepc_value == 0 && DUT.memory_trap)
                else begin
                    $fatal(1, "Entry request changed before the commit edge");
                end

                @(posedge clk);
                #1;
                assert (DUT.pc == 'h100 && DUT.csrfif.mepc_value == FAULT_PC &&
                    DUT.csrFile.state.mcause == {24'b0, EXPECT_CAUSE} && DUT.csrFile.state.mtval == EXPECT_MTVAL &&
                    !DUT.trap_request_valid && !DUT.ifid_r.valid && !DUT.idex_r.valid && !DUT.exmem_r.valid)
                else begin
                    $fatal(1, "Registered redirect/invalidation failed");
                end

                if (OLDER_LOAD) begin
                    assert (completed_loads == 1)
                    else begin
                        $fatal(1, "Older load must complete exactly once before redirect");
                    end
                end
                wait (data.halt);
                repeat (2) begin
                    @(negedge clk);
                end

                assert (captures == 1 && saw_pc_read && saw_cause_read && saw_value_read)
                else begin
                    $fatal(1, "Missing handler observations or repeated trap entry");
                end

                $display("CASE: shared rising-edge CSR capture and squash/redirect, handler CSR reads (cause %0d)", EXPECT_CAUSE);
                done = 1'b1;
            end
            initial begin
                #3000;
                if (!done) begin
                    $fatal(1, "Trap acknowledgement timeout");
                end
            end
