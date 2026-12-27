// Drive five fault types with forced or natural trap acceptance and an optional older
// load. Trials 0 through 19 check fault stability and the trap commit edge. Trial 20
// checks cancellation of a wrong-path ECALL.
// Run: make sim source/core_tiles/base/core.toml BENCH=datapath_tb CASE=directed

            bit done = 1'b0;
            int case_index = 0;
            // Fault key: 0=ECALL, 1=EBREAK, 2=illegal word, 3=misaligned LW, 4=misaligned SH.
            int fault_kind;
            logic [31:0] fault_insn;
            logic [7:0] expect_cause;
            logic [31:0] expect_mtval;
            bit cancel_with_redirect;
            bit older_load;
            bit automatic_mode;
            word_t fault_pc;
            always_comb begin
                fault_kind = (case_index % 20) / 4;
                fault_insn = fault_kind == 0 ? 32'h00000073 : // ecall
                    fault_kind == 1 ? 32'h00100073 : // ebreak
                    fault_kind == 2 ? 32'hffffffff : // illegal word
                    fault_kind == 3 ? 32'h00102083 : 32'h000010a3; // lw x1,1(x0); sh x0,1(x0)
                expect_cause = fault_kind == 0 ? 8'd11 : fault_kind == 1 ? 8'd3 :
                    fault_kind == 2 ? 8'd2 : fault_kind == 3 ? 8'd4 : 8'd6;
                expect_mtval = fault_kind == 2 ? fault_insn : fault_kind >= 3 ? 32'd1 : 32'd0;
                cancel_with_redirect = case_index == 20;
                older_load = case_index < 20 && case_index % 4 >= 2;
                automatic_mode = case_index % 2 != 0;
                fault_pc = older_load ? 32'd12 : 32'd8;
            end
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
            assign fetch.invalidate_done = fetch.invalidate;
            always_comb begin
                case (fetch.address)
                    0: begin
                        fetch.read_data = 32'h10000093; // addi x1,x0,256
                    end

                    4: begin
                        if (!cancel_with_redirect) begin
                            fetch.read_data = 32'h30509073; // csrrw x0,mtvec,x1
                        end
                        else if (PREDICTOR == "always_taken") begin
                            fetch.read_data = 32'h01000067; // jalr x0,16(x0) leaves ECALL on the speculative path
                        end
                        else begin
                            fetch.read_data = 32'h00108663; // beq x1,x1,+12
                        end
                    end

                    8: begin
                        fetch.read_data = older_load ? 32'h00002103 : fault_insn; // lw x2,0(x0)
                    end

                    12: begin
                        fetch.read_data = older_load ? fault_insn : 32'h00002023; // sw x0,0(x0); Younger store must not escape.
                    end

                    16: begin
                        fetch.read_data = older_load ? 32'h00002023 : 32'h30405073; // sw x0,0(x0); csrwi mie,0
                    end

                    20: begin
                        fetch.read_data = older_load ? 32'h30405073 : 32'h10500073; // csrwi mie,0; wfi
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
            assign data.hit = (data.read_enable || data.write_enable) && (!older_load || allow_data);
            assign data.access_fault = 0;
            assign data.writeback_failed = 0;
            assign data.writeback_failed_line = 0;
            assign data.lock_wait = 1'b0;
            assign data.snooped = 1'b0;
            assign data.snooped_address = '0;
            assign data.read_data = 0;
            assign data.flushed = data.halt;
            assign data.clean_done = data.clean;
            bit saw_cancel = 0;
            int captures = 0;
            int completed_loads = 0;
            bit saw_pc_read = 0;
            bit saw_cause_read = 0;
            bit saw_value_read = 0;
            always @(negedge clk or negedge n_rst) begin
                if (!n_rst) begin
                    captures <= 0;
                end
                else if (DUT.csrfif.trap_enter) begin
                    captures <= captures + 1;
                end
            end

            // Watch the handler's WB values independently of the trap payload checks.
            // Every observed store is younger than the selected fault and must be suppressed.
            always @(posedge clk or negedge n_rst) begin
                if (!n_rst) begin
                    completed_loads <= 0;
                    saw_cancel <= 1'b0;
                    saw_pc_read <= 1'b0;
                    saw_cause_read <= 1'b0;
                    saw_value_read <= 1'b0;
                end
                else begin
                    if (data.read_enable && data.hit) begin
                        completed_loads <= completed_loads + 1;
                    end
                    if (DUT.redirect_ex && DUT.ifid_r.valid && DUT.ifid_r.instruction.encoding.raw == 32'h00000073) begin // ecall
                        saw_cancel <= 1'b1;
                    end

                    assert (!data.write_enable)
                    else begin
                        $fatal(1, "Younger store escaped squash");
                    end

                    if (DUT.memwb_r.valid && DUT.wb_write.enable) begin
                        case (DUT.memwb_r.instruction.pc)
                            'h100: begin
                                saw_pc_read <= 1'b1;
                                assert (DUT.wb_write.value == fault_pc)
                                else begin
                                    $fatal(1, "Handler read wrong mepc");
                                end
                            end

                            'h104: begin
                                saw_cause_read <= 1'b1;
                                assert (DUT.wb_write.value == {24'b0, expect_cause})
                                else begin
                                    $fatal(1, "Handler read wrong cause");
                                end
                            end

                            'h108: begin
                                saw_value_read <= 1'b1;
                                assert (DUT.wb_write.value == expect_mtval)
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
                for (int trial = 0; trial < 21; trial++) begin
                    n_rst = 0;
                    case_index = trial;
                    allow_data = 0;
                    #1;
                    // Deliberately hold acceptance to test metadata retention first.
                    if (!automatic_mode && !cancel_with_redirect) begin
                        force DUT.trap_accept = 1'b0;
                    end

                    repeat (2) begin
                        @(negedge clk);
                    end
                    n_rst = 1;
                    if (cancel_with_redirect) begin
                        wait (data.halt);
                        @(negedge clk);
                        #1;
                        assert (saw_cancel && captures == 0 && DUT.csrfif.mepc_value == 0)
                        else begin
                            $fatal(1, "Older redirect did not cancel wrong-path trap");
                        end

                        $display("CASE: older redirect cancels wrong-path exception before CSR capture");
                        continue;
                    end
                    if (older_load) begin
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
                    if (!automatic_mode) begin
                        repeat (4) begin
                            @(posedge clk);
                            #1;
                            assert (DUT.memory_trap &&
                                DUT.exmem_r.instruction.pc == fault_pc && DUT.exmem_exception.cause == expect_cause &&
                                DUT.exmem_exception.mtval == expect_mtval && !DUT.trap_request_valid)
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
                    assert (DUT.pc == 'h100 && DUT.csrfif.mepc_value == fault_pc &&
                        DUT.csrFile.state.mcause == {24'b0, expect_cause} && DUT.csrFile.state.mtval == expect_mtval &&
                        !DUT.trap_request_valid && !DUT.ifid_r.valid && !DUT.idex_r.valid && !DUT.exmem_r.valid)
                    else begin
                        $fatal(1, "Registered redirect/invalidation failed");
                    end

                    if (older_load) begin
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

                    $display("CASE: shared rising-edge CSR capture and squash/redirect, handler CSR reads (cause %0d)", expect_cause);
                end
                done = 1'b1;
            end
            initial begin
                #(3000 * 21);
                if (!done) begin
                    $fatal(1, "Trap acknowledgement timeout");
                end
            end
