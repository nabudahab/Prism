// Six datapaths order MRET against older MEPC, MSTATUS or MINSTRET writes. Odd trials
// follow MRET with ECALL. Check restored state, redirect and younger-instruction
// cancellation.
// Run: make sim source/core_tiles/base/core.toml BENCH=datapath_tb CASE=directed

            bit done = 1'b0;
            localparam bit STATUS_AT_RETURN = case_index / 2 == 1;
            localparam bit COUNTER_AT_RETURN = case_index / 2 == 2;
            localparam bit YOUNGER_ECALL = case_index % 2 != 0;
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
            localparam word_t RETURN_INSN_PC = STATUS_AT_RETURN ? 'h114 : (COUNTER_AT_RETURN ? 'h110 : 'h10c);
            assign fetch.hit = n_rst && fetch.read_enable;
            assign fetch.access_fault = 0;
            always_comb begin
                case (fetch.address)
                    0: begin
                        fetch.read_data = 32'h10000093; // addi x1,x0,256
                    end

                    4: begin
                        fetch.read_data = 32'h30509073; // csrrw x0,mtvec,x1
                    end

                    8: begin
                        fetch.read_data = 32'h00800113; // addi x2,x0,8
                    end

                    12: begin
                        fetch.read_data = 32'h30011073; // csrrw x0,mstatus,x2; mstatus.MIE = 1, immediately before ECALL
                    end

                    16: begin
                        fetch.read_data = 32'h00000073; // ecall
                    end

                    20: begin
                        fetch.read_data = 32'h05500713; // addi x14,x0,85; Return marker x14 = 0x55
                    end

                    24: begin
                        fetch.read_data = 32'h30405073; // csrwi mie,0
                    end

                    28: begin
                        fetch.read_data = 32'h10500073; // wfi
                    end

                    'h100: begin
                        fetch.read_data = 32'h341022f3; // csrrs x5,mepc,x0
                    end

                    'h104: begin
                        fetch.read_data = 32'h00428293; // addi x5,x5,4; Skip ECALL
                    end

                    'h108: begin
                        fetch.read_data = 32'h34129073; // csrrw x0,mepc,x5
                    end

                    'h10c: begin
                        fetch.read_data = COUNTER_AT_RETURN ? 32'hb023d073 : // csrrwi x0,minstret,7
                        (STATUS_AT_RETURN ? 32'h00000313 : 32'h30200073); // addi x6,x0,0; mret
                    end

                    'h110: begin
                        fetch.read_data = COUNTER_AT_RETURN ? 32'h30200073 : (STATUS_AT_RETURN ? 32'h30031073 : // mret; csrrw x0,mstatus,x6
                            (YOUNGER_ECALL ? 32'h00000073 : 32'h00002023)); // ecall; sw x0,0(x0)
                    end

                    'h114: begin
                        fetch.read_data = STATUS_AT_RETURN ? 32'h30200073 : 32'h00002023; // mret; sw x0,0(x0)
                    end

                    'h118: begin
                        fetch.read_data = 32'h00002023; // sw x0,0(x0)
                    end

                    default: begin
                        fetch.read_data = 32'h13; // addi x0,x0,0
                    end
                endcase
            end
            assign data.hit = data.read_enable || data.write_enable;
            assign data.access_fault = 0;
            assign data.writeback_failed = 0;
            assign data.writeback_failed_line = 0;
            assign data.lock_wait = 1'b0;
            assign data.snooped = 1'b0;
            assign data.snooped_address = '0;
            assign data.read_data = 0;
            assign data.flushed = data.halt;
            int traps = 0;
            int returns = 0;
            bit saw_marker = 0;
            bit saw_committed_target = 0;
            bit saw_status_wait = 0;
            bit saw_wb_return = 0;
            // Count hardware entry/return handshakes and reject all younger handler stores.
            // The status scenario holds decode until the older MSTATUS write commits.
            always @(negedge clk) begin
                if (n_rst) begin
                    assert (!data.write_enable)
                    else begin
                        $fatal(1, "Younger handler store executed");
                    end

                    if (DUT.csrfif.trap_enter) begin
                        traps++;
                        assert (!DUT.csrfif.mret)
                        else begin
                            $fatal(1, "Entry and return overlap");
                        end
                    end
                    if (DUT.ifid_r.valid && DUT.ifid_r.instruction.encoding.raw == 32'h30200073 && DUT.decode_csr_wait) begin
                        saw_status_wait = 1;
                        assert (!DUT.csrfif.mret)
                        else begin
                            $fatal(1, "Return passed an older MSTATUS write");
                        end
                    end
                    if (DUT.csrfif.mret) begin
                        returns++;
                        assert (DUT.memwb_r.instruction.pc == RETURN_INSN_PC && DUT.mret_request_target == 20)
                        else begin
                            $fatal(1, "Wrong WB return instruction/target");
                        end

                        assert (DUT.mret_request_target == 20)
                        else begin
                            $fatal(1, "WB MRET lost its target");
                        end
                    end
                    if (DUT.wb_write.enable && DUT.memwb_r.instruction.pc == 20) begin
                        saw_marker = 1;
                        assert (DUT.wb_write.value == 'h55)
                        else begin
                            $fatal(1, "Return marker value");
                        end
                    end
                end
            end
            // MRET leaves ID once the older MEPC write has committed, so EX
            // reads the committed target with MEM and WB empty. WB later
            // applies status and reports exactly this instruction.
            always @(posedge clk) begin
                if (n_rst && DUT.ex_fire && DUT.idex_r.control.mret) begin
                    assert (DUT.csrfif.mepc_value == 20 && !DUT.csrfif.mret &&
                        !DUT.exmem_r.valid && !DUT.memwb_r.valid)
                    else begin
                        $fatal(1, "EX MRET target, older work in flight or premature status update");
                    end
                    saw_committed_target = 1;
                end
                if (n_rst && DUT.mret_accept) begin
                    assert (DUT.retire_fire && DUT.memwb_r.control.mret &&
                        DUT.csrfif.retired && DUT.mret_request_target == 20)
                    else begin
                        $fatal(1, "Return did not share the WB retirement event");
                    end
                    saw_wb_return = 1;
                end
            end
            initial begin
                repeat (2) begin
                    @(negedge clk);
                end
                n_rst = 1;
                wait (data.halt);
                @(negedge clk);
                #1;
                // Four pre-trap instructions, three handler instructions, MRET,
                // return marker, CSRWI and WFI. ECALL and poisoned stores do not count.
                assert (DUT.csrFile.state.minstret == (STATUS_AT_RETURN ? 13 : 11) &&
                    saw_wb_return)
                else begin
                    $fatal(1, "Native count lost MRET/older WB or counted fault/squash: %0d",
                        DUT.csrFile.state.minstret);
                end

                assert (traps == 1 && returns == 1 && saw_marker &&
                    saw_committed_target && (!STATUS_AT_RETURN || saw_status_wait) &&
                    DUT.csrFile.state.mstatus[MSTATUS_MPIE_BIT] &&
                    DUT.csrFile.state.mstatus[MSTATUS_MIE_BIT] == !STATUS_AT_RETURN &&
                    DUT.csrfif.mepc_value == 20)
                else begin
                    $fatal(1, "Missing single return, status restoration, or committed target");
                end

                $display("CASE: ECALL/handler/MRET WB return, MEPC and status ordering (status=%0d younger_ecall=%0d)",
                    STATUS_AT_RETURN, YOUNGER_ECALL);
                done = 1'b1;
            end
            initial begin
                #3000;
                if (!done) begin
                    $fatal(1, "MRET pipeline timeout");
                end
            end
