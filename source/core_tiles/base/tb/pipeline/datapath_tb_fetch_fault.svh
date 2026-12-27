// Inject a fetch fault at PC 8 or 16. Trial 1 also holds an older load. Check the fault
// packet, older MTVEC write and trap redirect. Failed lookups return illegal, CSR
// and jump encodings to check that none holds CSR updates or trains the predictor.
// Run: make sim source/core_tiles/base/core.toml BENCH=datapath_tb CASE=directed

            bit done = 1'b0;
            localparam int TRIALS = 5;
            int case_index = 0;
            bit stall;
            word_t fault_pc;
            always_comb begin
                stall = case_index == 1;
                fault_pc = stall ? 32'd16 : 32'd8;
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
            logic allow_data = 0;
            assign fetch.access_fault = n_rst && fetch.read_enable && fetch.address == fault_pc;
            assign fetch.invalidate_done = fetch.invalidate;
            assign fetch.hit = n_rst && fetch.read_enable && !fetch.access_fault;
            always_comb begin
                case (fetch.address)
                    0: begin
                        fetch.read_data = stall ? 32'h20000093 : 32'h10000093; // addi x1,x0,512; addi x1,x0,256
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
                // read_data is unspecified on an access fault.
                if (fetch.access_fault) begin
                    case (case_index)
                        2: begin
                            fetch.read_data = 32'hb000e073; // csrrsi x0,mcycle,1
                        end

                        3: begin
                            fetch.read_data = 32'h7c01f073; // csrrci x0,mwberr,3
                        end

                        4: begin
                            fetch.read_data = 32'h0000006f; // jal x0,0
                        end

                        default: begin
                            fetch.read_data = 32'h00000000; // illegal zero instruction
                        end
                    endcase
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
            assign data.clean_done = data.clean;
            int captures = 0;
            int fault_packets = 0;
            logic [63:0] elapsed;
            // A failed fetch enters the pipeline as an occupied packet that
            // carries the access fault and cleared controls. The trap is taken
            // from MEM, after the older mtvec producer has committed.
            always @(posedge clk or negedge n_rst) begin
                if (!n_rst) begin
                    fault_packets <= 0;
                    elapsed <= '0;
                end
                else begin
                    // No instruction in this program writes MCYCLE or MWBERR.
                    assert (DUT.csrFile.state.mcycle == elapsed && !DUT.csrfif.writeback_error_hold)
                    else begin
                        $fatal(1, "Fault data held CSR updates in trial %0d at cycle %0d, mcycle=%0d",
                            case_index, elapsed, DUT.csrFile.state.mcycle);
                    end
                    elapsed <= elapsed + 64'd1;
                    if (DUT.idex_r.valid && DUT.idex_r.instruction.pc == fault_pc) begin
                        fault_packets <= fault_packets + 1;
                        assert (DUT.idex_r.control == '0 && DUT.idex_r.exception.valid &&
                            DUT.idex_r.exception.cause == trap_causes_pkg::INSTRUCTION_ACCESS_FAULT[7:0])
                        else begin
                            $fatal(1, "Failed fetch kept decoded controls or lost its fault");
                        end
                        assert (!(DUT.bpif.feedback.enable && DUT.bpif.feedback.opcode inside {BTYPE, JAL}))
                        else begin
                            $fatal(1, "Failed fetch trained the branch predictor");
                        end
                    end
                    if (DUT.trap_accept) begin
                        assert (DUT.exmem_r.instruction.pc == fault_pc && DUT.exmem_exception.mtval == fault_pc &&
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
            always @(negedge clk or negedge n_rst) begin
                if (!n_rst) begin
                    captures <= 0;
                end
                else if (DUT.csrfif.trap_enter) begin
                    captures <= captures + 1;
                    assert (DUT.csrfif.trap_cause == 1 && DUT.csrfif.mtvec_value == 'h100 &&
                        DUT.csrfif.trap_pc == fault_pc && DUT.csrfif.trap_value == fault_pc)
                    else begin
                        $fatal(1, "Bad fetch trap record or missed older mtvec writer");
                    end
                end
            end
            initial begin
                for (int trial = 0; trial < TRIALS; trial++) begin
                    n_rst = 0;
                    case_index = trial;
                    allow_data = 0;
                    repeat (2) begin
                        @(negedge clk);
                    end
                    n_rst = 1;
                    if (stall) begin
                        wait (fetch.access_fault && DUT.ifid_r.valid);
                        repeat (4) begin
                            @(negedge clk);
                            #1;
                            assert (DUT.pc == fault_pc && DUT.ifid_r.valid && !DUT.trap_request_valid)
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
                    assert (DUT.pc == 'h100 && DUT.csrfif.mepc_value == fault_pc &&
                        DUT.csrFile.state.mcause == 1 && DUT.csrFile.state.mtval == fault_pc &&
                        !DUT.trap_request_valid && !DUT.ifid_r.valid && !DUT.idex_r.valid && !DUT.exmem_r.valid)
                    else begin
                        $fatal(1, "Fetch fault CSR capture and redirect differ at the commit edge");
                    end
                    wait (data.halt);
                    @(negedge clk);
                    #1;
                    assert (captures == 1 && fault_packets > 0 &&
                        DUT.csrfif.mepc_value == fault_pc && DUT.csrFile.state.mcause == 1 &&
                        DUT.csrFile.state.mtval == fault_pc)
                    else begin
                        $fatal(1, "Missing automatic fetch trap/handler observations");
                    end

                    $display("CASE: fetch fault rides to MEM; older mtvec write commits before entry (trial=%0d stall=%0d)", trial, stall);
                end
                done = 1'b1;
            end
            initial begin
                #(3000 * TRIALS);
                if (!done) begin
                    $fatal(1, "Fetch fault timeout");
                end
            end
