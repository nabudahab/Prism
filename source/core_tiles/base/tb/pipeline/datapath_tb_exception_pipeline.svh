// The fixture forces trap_accept low while the Base datapath receives alignment and
// decode faults. Check held fault metadata in MEM and suppression of younger side
// effects.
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
            assign data.hit = n_rst && (data.read_enable || data.write_enable);
            assign data.access_fault = 0;
            assign data.writeback_failed = 0;
            assign data.writeback_failed_line = 0;
            assign data.lock_wait = 1'b0;
            assign data.snooped = 1'b0;
            assign data.snooped_address = '0;
            assign data.read_data = 0;
            assign data.flushed = data.halt;
            assign data.clean_done = data.clean;
            // Causes: 2 illegal, 3 breakpoint, 4 load alignment, 6 store
            // alignment, 11 machine ECALL. The fault is checked once its
            // instruction holds MEM.
            task automatic check(input word_t insn,
                input bit fault,
                input logic [7:0] cause,
                input word_t mtval);
                @(negedge clk);
                n_rst = 0;
                instruction = insn;
                repeat (2) begin
                    @(negedge clk);
                end
                n_rst = 1;
                if (fault) begin
                    wait (datapath_tb.directed.exception_pipeline.DUT.memory_trap);
                    repeat (4) begin
                        @(negedge clk);
                        #1;
                        assert (datapath_tb.directed.exception_pipeline.DUT.memory_trap &&
                            {24'b0, datapath_tb.directed.exception_pipeline.DUT.exmem_exception.cause} == {24'b0, cause} && datapath_tb.directed.exception_pipeline.DUT.exmem_r.instruction.pc == 0 && datapath_tb.directed.exception_pipeline.DUT.exmem_exception.mtval == mtval)
                        else begin
                            $fatal(1, "Fault not retained: instruction=%h", insn);
                        end

                        assert (!datapath_tb.directed.exception_pipeline.data.read_enable && !datapath_tb.directed.exception_pipeline.data.write_enable && !datapath_tb.directed.exception_pipeline.data.halt && !datapath_tb.directed.exception_pipeline.DUT.trap_request_valid)
                        else begin
                            $fatal(1, "Fault or younger WFI produced effects");
                        end

                        assert (datapath_tb.directed.exception_pipeline.DUT.csrFile.state.minstret == 0)
                        else begin
                            $fatal(1, "Faulting or squashed instruction incremented minstret");
                        end
                    end
                end
                else begin
                    wait (datapath_tb.directed.exception_pipeline.data.halt);
                    assert (!datapath_tb.directed.exception_pipeline.DUT.memory_trap)
                    else begin
                        $fatal(1, "Aligned access faulted: %h", insn);
                    end
                end
            endtask
            initial begin
                #1; // Apply hierarchical overrides after interface initialization.
                // Isolate fault detection/retention from trap entry.
                force DUT.trap_accept = 1'b0;
                instruction = 32'h13; // addi x0,x0,0
                check(32'h00102083, 1, 4, 1); // lw x1,1(x0)
                check(32'h00101103, 1, 4, 1); // lh x2,1(x0)
                check(32'h00100183, 0, 0, 0); // lb x3,1(x0)
                check(32'h00402203, 0, 0, 0); // lw x4,4(x0)
                check(32'h000010a3, 1, 6, 1); // sh x0,1(x0)
                check(32'h000000a3, 0, 0, 0); // sb x0,1(x0)
                check(32'h00002123, 1, 6, 2); // sw x0,2(x0)
                // amoadd.d x3,x2,(x1) with A; amoadd.w x3,x2,(x1) without it.
                check(EXTENSIONS[0] ? 32'h0020b1af : 32'h0020a1af, 1, 2,
                    EXTENSIONS[0] ? 32'h0020b1af : 32'h0020a1af);
                check(32'h0000007f, 1, 2, 32'h0000007f); // .word 0x7f (illegal)
                check(32'hffffffff, 1, 2, 32'hffffffff); // .word 0xffffffff (illegal)
                check(32'h00000073, 1, 11, 0); // ecall
                check(32'h00100073, 1, 3, 0); // ebreak
                $display("CASE: alignment/decode faults held until acceptance, younger instructions suppressed");
                done = 1'b1;
            end
            initial begin
                #10000;
                if (!done) begin
                    $fatal(1, "Exception pipeline timeout");
                end
            end
