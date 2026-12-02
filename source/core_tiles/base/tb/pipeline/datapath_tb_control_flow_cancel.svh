// The datapath redirects over a younger MRET or ECALL. Trials 0 and 1 use immediate data.
// Trials 2 and 3 hold a load. Check suppression of the canceled instruction.
// Run: make sim source/core_tiles/base/core.toml BENCH=datapath_tb CASE=directed

            bit done = 1'b0;
            localparam bit STALLED = case_index >= 2;
            localparam bit YOUNGER_MRET = case_index % 2 == 0;
            logic clk = 0;
            logic n_rst = 0;
            logic allow_data = 0;
            always #5 begin
                if (!done) begin
                    clk = !clk;
                end
            end
            icache_if fetch();
            dcache_if data();
            datapath #(.EXTENSIONS(EXTENSIONS)) DUT(clk, n_rst, fetch, data, 1'b0, 1'b0, 1'b0);
            localparam word_t YOUNGER_PC = STALLED ? 8 : 4;
            assign fetch.hit = n_rst && fetch.read_enable;
            assign fetch.access_fault = 0;
            always_comb begin
                fetch.read_data = 32'h10500073; // wfi
                if (fetch.address == YOUNGER_PC + 4) begin
                    fetch.read_data = 32'h30405073; // csrwi mie,0
                end
                if (fetch.address == 0) begin
                    fetch.read_data = STALLED ? 32'h00002083 : 32'h00000463; // lw x1,0(x0); beq x0,x0,+8
                end

                if (STALLED && fetch.address == 4) begin
                    fetch.read_data = 32'h00000463; // beq x0,x0,+8
                end

                if (fetch.address == YOUNGER_PC) begin
                    fetch.read_data = YOUNGER_MRET ? 32'h30200073 : 32'h00000073; // mret; ecall
                end
            end
            assign data.hit = data.read_enable && allow_data;
            assign data.access_fault = 0;
            assign data.writeback_failed = 0;
            assign data.writeback_failed_line = 0;
            assign data.lock_wait = 1'b0;
            assign data.snooped = 1'b0;
            assign data.snooped_address = '0;
            assign data.read_data = 0;
            assign data.flushed = data.halt;
            bit saw_younger = 0;
            bit saw_blocked = 0;
            always @(posedge clk) begin
                if (n_rst) begin
                    if (DUT.ifid_r.valid && DUT.ifid_r.instruction.pc == YOUNGER_PC) begin
                        saw_younger = 1;
                    end

                    if (DUT.decode_csr_wait && DUT.ifid_r.valid && DUT.ifid_r.instruction.pc == YOUNGER_PC) begin
                        saw_blocked = 1;
                    end
                end
            end
            always @(negedge clk) begin
                if (n_rst) begin
                    assert (!DUT.csrfif.mret && !DUT.csrfif.trap_enter)
                    else begin
                        $fatal(1, "Wrong-path MRET/ECALL committed before older branch");
                    end
                end
            end

            initial begin
                repeat (2) begin
                    @(negedge clk);
                end
                n_rst = 1;
                // Keep the older load incomplete for four cycles with the branch in EX;
                // the younger control instruction must remain unable to change trap CSRs.
                if (STALLED) begin
                    wait (DUT.idex_r.valid && DUT.idex_r.control.branch.kind != CMP_NONE && data.read_enable);
                    repeat (4) begin
                        @(negedge clk);
                    end
                end
                allow_data = 1;
                wait (data.halt);
                @(negedge clk);
                #1;
                assert (saw_younger && (YOUNGER_MRET || !STALLED || saw_blocked))
                else begin
                    $fatal(1, "Missing cancellation/stalled-control observations");
                end

                $display("CASE: older branch cancels younger %s (stalled=%0d)", YOUNGER_MRET ? "MRET" : "ECALL", STALLED);
                done = 1'b1;
            end
            initial begin
                #3000;
                if (!done) begin
                    $fatal(1, "Control cancellation timeout");
                end
            end
