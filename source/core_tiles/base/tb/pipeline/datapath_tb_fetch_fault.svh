// Inject a fetch fault at PC 8 or 16. Trial 1 also holds an older load. Check the fault
// packet, the older MTVEC write and the edge that commits the trap redirect.
// Run: make sim source/core_tiles/base/core.toml BENCH=datapath_tb CASE=directed

            bit done = 1'b0;
            localparam bit STALL = case_index != 0;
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
            localparam word_t FAULT_PC = STALL ? 16 : 8;
            logic allow_data = 0;
            assign fetch.access_fault = n_rst && fetch.read_enable && fetch.address == FAULT_PC;
            assign fetch.hit = n_rst && fetch.read_enable && !fetch.access_fault;
            always_comb begin
                case (fetch.address)
                    0: begin
                        fetch.read_data = STALL ? 32'h20000093 : 32'h10000093; // addi x1,x0,512; addi x1,x0,256
                    end

                    4: begin
                        fetch.read_data = 32'h30509073; // csrrw x0,mtvec,x1
                    end

                    8: begin
                        fetch.read_data = 32'h00002103; // lw x2,0(x0)
                    end

                    12: begin
                        fetch.read_data = 32'h30511073; // csrrw x0,mtvec,x2
                    end

                    'h100: begin
                        fetch.read_data = 32'h30405073; // csrwi mie,0
                    end

                    'h104: begin
                        fetch.read_data = 32'h10500073; // wfi
                    end

                    default: begin
                        fetch.read_data = 32'h13; // addi x0,x0,0
                    end
                endcase
                // Failed fetch data must have no decode effect, even if illegal.
                if (fetch.access_fault) begin
                    fetch.read_data = 32'h00000000; // illegal zero instruction
                end
            end
            assign data.hit = data.read_enable && allow_data;
            assign data.access_fault = 0;
            assign data.writeback_failed = 0;
            assign data.writeback_failed_line = 0;
            assign data.lock_wait = 1'b0;
            assign data.snooped = 1'b0;
            assign data.snooped_address = '0;
            assign data.read_data = 32'h100;
            assign data.flushed = data.halt;
            int captures = 0;
            int fault_packets = 0;
            // A failed fetch enters the pipeline as an occupied packet that
            // carries the access fault and cleared controls, so its
            // deliberately illegal payload has no decode effect. The trap is
            // taken from MEM, after the older mtvec producer has committed.
            always @(posedge clk) begin
                if (n_rst) begin
                    if (DUT.idex_r.valid && DUT.idex_r.instruction.pc == FAULT_PC) begin
                        fault_packets++;
                        assert (DUT.idex_r.control == '0 && DUT.idex_r.exception.valid &&
                            DUT.idex_r.exception.cause == trap_causes_pkg::INSTRUCTION_ACCESS_FAULT[7:0])
                        else begin
                            $fatal(1, "Failed fetch kept decoded controls or lost its fault");
                        end
                    end
                    if (DUT.trap_accept) begin
                        assert (DUT.exmem_r.instruction.pc == FAULT_PC && DUT.exmem_exception.mtval == FAULT_PC &&
                            DUT.exmem_exception.cause == trap_causes_pkg::INSTRUCTION_ACCESS_FAULT[7:0])
                        else begin
                            $fatal(1, "Trap accepted for the wrong packet");
                        end
                    end
                    assert (!data.write_enable)
                    else begin
                        $fatal(1, "Unexpected memory write");
                    end
                end
            end
            always @(negedge clk) begin
                if (n_rst && DUT.csrfif.trap_enter) begin
                    captures++;
                    assert (DUT.csrfif.trap_cause == 1 && DUT.csrfif.mtvec_value == 'h100 &&
                        DUT.csrfif.trap_pc == FAULT_PC && DUT.csrfif.trap_value == FAULT_PC)
                    else begin
                        $fatal(1, "Bad fetch trap record or missed older mtvec writer");
                    end
                end
            end
            initial begin
                repeat (2) begin
                    @(negedge clk);
                end
                n_rst = 1;
                if (STALL) begin
                    wait (fetch.access_fault && DUT.ifid_r.valid);
                    repeat (4) begin
                        @(negedge clk);
                        #1;
                        assert (DUT.pc == FAULT_PC && DUT.ifid_r.valid && !DUT.trap_request_valid)
                        else begin
                            $fatal(1, "Stalled older load must delay the fetch trap");
                        end
                    end
                end
                allow_data = 1;
                wait (DUT.trap_request_valid);
                @(negedge clk);
                #1;
                // The registered request precedes CSR capture and redirect by
                // one rising edge.
                assert (DUT.csrfif.mepc_value == 0)
                else begin
                    $fatal(1, "Fetch request changes CSR state before its commit edge");
                end
                @(posedge clk);
                #1;
                assert (DUT.pc == 'h100 && DUT.csrfif.mepc_value == FAULT_PC &&
                    DUT.csrFile.state.mcause == 1 && DUT.csrFile.state.mtval == FAULT_PC &&
                    !DUT.trap_request_valid && !DUT.ifid_r.valid && !DUT.idex_r.valid && !DUT.exmem_r.valid)
                else begin
                    $fatal(1, "Fetch fault CSR capture and redirect differ at the commit edge");
                end
                wait (data.halt);
                @(negedge clk);
                #1;
                assert (captures == 1 && fault_packets > 0 &&
                    DUT.csrfif.mepc_value == FAULT_PC && DUT.csrFile.state.mcause == 1 &&
                    DUT.csrFile.state.mtval == FAULT_PC)
                else begin
                    $fatal(1, "Missing automatic fetch trap/handler observations");
                end

                $display("CASE: fetch fault rides to MEM; older mtvec write commits before entry (stall=%0d)", STALL);
                done = 1'b1;
            end
            initial begin
                #3000;
                if (!done) begin
                    $fatal(1, "Fetch fault timeout");
                end
            end
