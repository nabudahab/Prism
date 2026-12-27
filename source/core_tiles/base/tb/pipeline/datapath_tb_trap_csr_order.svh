// Four sequential trials write MEPC, MCAUSE, MTVAL or MSTATUS before hardware trap entry.
// Check that the older write commits before the trap state becomes visible.
// Run: make sim source/core_tiles/base/core.toml BENCH=datapath_tb CASE=directed

            bit done = 1'b0;
            int case_index = 0;
            logic [11:0] csr_address;
            always_comb begin
                csr_address = case_index == 0 ? 12'h341 : case_index == 1 ? 12'h342 :
                    case_index == 2 ? 12'h343 : 12'h300;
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
                        fetch.read_data = 32'h30509073; // csrrw x0,mtvec,x1
                    end

                    8: begin
                        fetch.read_data = 32'h08800193; // addi x3,x0,136
                    end

                    12: begin
                        fetch.read_data = {csr_address, 5'd3, 3'b001, 5'd0, 7'h73}; // csrrw x0,csr_address,x3
                    end

                    16: begin
                        fetch.read_data = 32'h00000073; // ecall
                    end

                    'h100: begin
                        fetch.read_data = {csr_address, 5'd0, 3'b010, 5'd10, 7'h73}; // csrrs x10,csr_address,x0
                    end

                    'h104: begin
                        fetch.read_data = 32'h30405073; // csrwi mie,0
                    end

                    'h108: begin
                        fetch.read_data = 32'h10500073; // wfi
                    end

                    default: begin
                        fetch.read_data = 32'h13; // addi x0,x0,0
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
            int captures = 0;
            bit older_committed = 0; // The CSR write at PC 12 has retired.
            bit saw_read = 0;
            word_t expected;
            always_comb begin
                // Expected hardware-entry values replace the older software write. The MSTATUS
                // write sets MIE before entry, which copies it into MPIE and clears MIE.
                case (csr_address)
                    CSR_MEPC: begin
                        expected = 16;
                    end

                    CSR_MCAUSE: begin
                        expected = 11;
                    end

                    CSR_MTVAL: begin
                        expected = 0;
                    end

                    CSR_MSTATUS: begin
                        expected = MSTATUS_MPP_MASK | MSTATUS_MPIE_MASK;
                    end

                    default: begin
                        expected = 0;
                    end
                endcase
            end
            always @(negedge clk or negedge n_rst) begin
                if (!n_rst) begin
                    captures <= 0;
                    older_committed <= 1'b0;
                    saw_read <= 1'b0;
                end
                else begin
                    if (DUT.csrfif.trap_enter) begin
                        captures <= captures + 1;
                        assert (older_committed)
                        else begin
                            $fatal(1, "Entry overtook an older trap-state write");
                        end
                    end
                    if (DUT.retire_fire && DUT.memwb_r.instruction.pc == 12) begin
                        older_committed <= 1'b1;
                    end

                    if (DUT.wb_write.enable && DUT.memwb_r.instruction.pc == 'h100) begin
                        saw_read <= 1'b1;
                        assert (DUT.wb_write.value == expected)
                        else begin
                            $fatal(1, "Older CSR write overwrote trap state address=%h expected=%h got=%h", csr_address, expected, DUT.wb_write.value);
                        end
                    end
                end
            end
            initial begin
                for (int trial = 0; trial < 4; trial++) begin
                    n_rst = 0;
                    case_index = trial;
                    repeat (2) begin
                        @(negedge clk);
                    end
                    n_rst = 1;
                    wait (data.halt);
                    @(negedge clk);
                    #1;
                    assert (captures == 1 && older_committed && saw_read)
                    else begin
                        $fatal(1, "Missing CSR ordering observations");
                    end

                    $display("CASE: older CSR %h write commits before trap saves new state", csr_address);
                end
                done = 1'b1;
            end
            initial begin
                #(3000 * 4);
                if (!done) begin
                    $fatal(1, "CSR trap ordering timeout");
                end
            end
