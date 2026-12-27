// The datapath executes three changes to MTVEC before ECALL. Check the committed vector
// used for trap entry.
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
            // PC 0: lui x1,0x1 (x1=0x1000).
            // PC 4: csrrw x0,mtvec,x1.
            // PC 8: csrrsi x0,mtvec,16 (set vector bit 4 -> 0x1010).
            // PC 12: csrrci x0,mtvec,16 (clear bit 4 -> 0x1000).
            // PC 16: ecall; PCs 20/24 mask interrupts and wait on the discarded path.
            word_t instructions[7] = '{32'h000010b7, 32'h30509073, 32'h30586073, // lui x1,0x1; csrrw x0,mtvec,x1; csrrsi x0,mtvec,16
                32'h30587073, 32'h00000073, // csrrci x0,mtvec,16; ecall
                32'h30405073, // csrwi mie,0
                32'h10500073}; // wfi
            assign fetch.access_fault = 0;
            assign fetch.invalidate_done = fetch.invalidate;
            assign fetch.hit = n_rst && fetch.read_enable;
            assign fetch.read_data = fetch.address < 28 ? instructions[fetch.address >> 2] : 32'h13; // addi x0,x0,0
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
            int writes_seen = 0;
            bit saw_trap = 0;
            // Each CSR writer leaves ID with MEM and WB empty, so its old value
            // is the older writer's committed result. The ECALL's entry then
            // redirects to the youngest committed vector.
            always @(posedge clk) begin
                if (n_rst) begin
                    if (DUT.ex_fire && DUT.idex_r.control.csr.write) begin
                        assert (!DUT.exmem_r.valid && !DUT.memwb_r.valid)
                        else begin
                            $fatal(1, "CSR writer entered EX behind older work");
                        end
                        case (DUT.idex_r.instruction.pc)
                            4: begin
                                assert (DUT.execute_result.csr.write_data == 32'h1000)
                                else begin
                                    $fatal(1, "CSRRW EX result");
                                end
                            end

                            8: begin
                                assert (DUT.execute_result.csr.write_data == 32'h1010)
                                else begin
                                    $fatal(1, "CSRRSI must use the older committed mtvec");
                                end
                            end

                            12: begin
                                assert (DUT.execute_result.csr.write_data == 32'h1000)
                                else begin
                                    $fatal(1, "CSRRCI must use the newest committed mtvec");
                                end
                            end

                            default: begin
                                $fatal(1, "Unexpected CSR writer");
                            end
                        endcase
                        writes_seen++;
                    end
                    if (DUT.csrfif.trap_enter) begin
                        saw_trap = 1;
                        assert (DUT.csrfif.trap_pc == 16 && DUT.csrfif.mtvec_value == 32'h1000)
                        else begin
                            $fatal(1, "Trap entry missed an older mtvec write");
                        end
                    end
                end
            end
            initial begin
                repeat (2) begin
                    @(negedge clk);
                end
                n_rst = 1;
                wait (saw_trap);
                repeat (5) begin
                    @(negedge clk);
                end

                assert (writes_seen == 3 && saw_trap && DUT.csrfif.mtvec_value == 32'h1000 &&
                    DUT.pc >= 32'h1000 && DUT.csrfif.mepc_value == 16)
                else begin
                    $fatal(1, "Missing mtvec ordering/commit observations");
                end

                $display("CASE: CSRRW/CSRRSI/CSRRCI mtvec writes commit in order before the trap target is read");
                done = 1'b1;
            end
            initial begin
                #2000;
                if (!done) begin
                    $fatal(1, "mtvec pipeline timeout");
                end
            end
