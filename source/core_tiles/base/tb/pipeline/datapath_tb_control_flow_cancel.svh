// The datapath redirects over a younger MRET or ECALL. Trials 0 and 1 use immediate data.
// Trials 2 and 3 hold a load. Check suppression of the canceled instruction.
// Run: make sim source/core_tiles/base/core.toml BENCH=datapath_tb CASE=directed

            bit done = 1'b0;
            int case_index = 0;
            wire stalled = case_index >= 2;
            wire younger_mret = case_index % 2 == 0;
            // Put the canceled instruction on the predicted path. Always-taken
            // speculates to +12, while the other cold policies fall through.
            localparam bit PREDICT_FORWARD = PREDICTOR == "always_taken";
            wire word_t branch_pc = stalled ? 32'd4 : 32'd0;
            wire word_t younger_pc = branch_pc + (PREDICT_FORWARD ? 32'd12 : 32'd4);
            wire word_t resume_pc = branch_pc + (PREDICT_FORWARD ? 32'd4 : 32'd8);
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
            assign fetch.hit = n_rst && fetch.read_enable;
            assign fetch.access_fault = 0;
            assign fetch.invalidate_done = fetch.invalidate;
            always_comb begin
                fetch.read_data = 32'h10500073; // wfi
                if (fetch.address == resume_pc) begin
                    fetch.read_data = 32'h30405073; // csrwi mie,0
                end
                if (stalled && fetch.address == 0) begin
                    fetch.read_data = 32'h00002083; // lw x1,0(x0)
                end

                if (fetch.address == branch_pc) begin
                    fetch.read_data = PREDICT_FORWARD ? 32'h00001663 : 32'h00000463; // bne x0,x0,+12 or beq x0,x0,+8
                end

                if (fetch.address == younger_pc) begin
                    fetch.read_data = younger_mret ? 32'h30200073 : 32'h00000073; // mret; ecall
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
            assign data.clean_done = data.clean;
            bit saw_younger = 0;
            bit saw_blocked = 0;
            always @(posedge clk or negedge n_rst) begin
                if (!n_rst) begin
                    saw_younger <= 1'b0;
                    saw_blocked <= 1'b0;
                end
                else begin
                    if (DUT.ifid_r.valid && DUT.ifid_r.instruction.pc == younger_pc) begin
                        saw_younger <= 1'b1;
                    end

                    if (DUT.decode_csr_wait && DUT.ifid_r.valid && DUT.ifid_r.instruction.pc == younger_pc) begin
                        saw_blocked <= 1'b1;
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
                for (int trial = 0; trial < 4; trial++) begin
                    n_rst = 0;
                    case_index = trial;
                    allow_data = 0;
                    repeat (2) begin
                        @(negedge clk);
                    end
                    n_rst = 1;
                    // Keep the older load incomplete for four cycles with the branch in EX;
                    // the younger control instruction must remain unable to change trap CSRs.
                    if (stalled) begin
                        wait (DUT.idex_r.valid && DUT.idex_r.control.branch.kind != CMP_NONE && data.read_enable);
                        repeat (4) begin
                            @(negedge clk);
                        end
                    end
                    allow_data = 1;
                    wait (data.halt);
                    @(negedge clk);
                    #1;
                    assert (saw_younger && (younger_mret || !stalled || saw_blocked))
                    else begin
                        $fatal(1, "Missing cancellation/stalled-control observations");
                    end

                    $display("CASE: older branch cancels younger %s (stalled=%0d)", younger_mret ? "MRET" : "ECALL", stalled);
                end
                done = 1'b1;
            end
            initial begin
                #(3000 * 4);
                if (!done) begin
                    $fatal(1, "Control cancellation timeout");
                end
            end
