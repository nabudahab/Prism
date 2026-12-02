// An ALU and jump loop runs against a zero-wait fabric. Check one retirement per edge
// after warmup and inactive lanes of a three-lane report.
// Run: make sim verification/configs/singlecycle.toml BENCH=core_tile_tb CASE=directed

            bit done = 0;
            logic clk = 0;
            logic n_rst = 0;
            logic halted;
            logic flushed;
            // Stop this fixture after its checks while the other cases complete.
            always #5 begin
                if (!done) begin
                    clk = ~clk;
                end
            end
            cache_fabric_if bus();
            coherent_bus_if coherent();
            assign coherent.shared = 1'b0;
            assign coherent.upgrade_wait = 1'b0;
            assign coherent.lock_wait = 1'b0;
            assign coherent.snoop_command = coherence_pkg::SNOOP_NONE;
            assign coherent.snoop_address = '0;
            datapath_report_if #(.LANES(3)) report();
            core_tile DUT(.clk(clk), .n_rst(n_rst), .cache_bus(bus), .coherent(coherent), .report(report),
                .halted(halted), .flushed(flushed), .soft_irq(1'b0), .timer_irq(1'b0), .external_irq(1'b0));
            assign bus.instruction_wait = 0;
            assign bus.instruction_error = 0;
            assign bus.instruction_data = bus.instruction_address == 0 ? 64'hffdff06f00108093 /* low: addi x1,x1,1; high: jal x0,-4 */ : 64'h0000001300000013 /* two addi x0,x0,0 NOPs */;
            assign bus.data_wait = 0;
            assign bus.data_error = 0;
            assign bus.data_read_data = 0;
            int cycles = 0;
            int count = 0;
            int last = 0;
            localparam int FETCH_CYCLES = 1;

            // Sixteen retirements warm the instruction path before rate checks.
            always @(negedge clk) begin
                #1;
                if (n_rst) begin
                    cycles++;
                    assert (report.retired[2:1] == '0)
                    else begin
                        $fatal(1, "Scalar producer published outside lane zero");
                    end

                    if (report.retired[0].valid && !report.retired[0].trap) begin
                        count++;
                        if (count > 16 && cycles != last + FETCH_CYCLES) begin
                            $fatal(1, "Instruction took %0d clocks with a ready instruction path", cycles-last);
                        end
                        if (report.retired[0].pc != ((count & 1) != 0 ? 0 : 4)) begin
                            $fatal(1, "Unexpected PC at retirement %0d", count);
                        end
                        last = cycles;
                        if (count == 30) begin
                            $display("CASE ALU/jump retirement every %0d clocks", FETCH_CYCLES);
                            done = 1'b1;
                        end
                    end
                end
            end
            initial begin
                repeat (3) begin
                    @(negedge clk);
                end

                n_rst = 1;
            end
            initial begin
                #10000;
                if (!done) begin
                    $fatal(1, "Timed out");
                end
            end
