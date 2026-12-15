// core_tile fetches a mixed-width loop from a local memory model with one wait cycle
// per instruction beat. Check ordered retirement across word and beat boundaries
// under C. A core_tile_tb includes this file in its compressed_fetch block when the
// tile's ISA has C, and runs with +FINISH_ON_WFI so that the closing WFI raises
// flushed. The checks read retirement records.
// The supplied Singlecycle ISA omits C: add c to isa in
// source/core_tiles/singlecycle/core.toml to run this case on that tile.
// Run: make sim configs/base.toml BENCH=core_tile_tb CASE=directed
// Run: make sim verification/configs/singlecycle.toml BENCH=core_tile_tb CASE=directed

            bit done = 1'b0;
`ifdef PRISM_HAS_DCACHE
            // The timeout covers a terminal scan of eight sets; the scan spends one
            // more edge on each further set.
            localparam int EXTRA_SCAN_EDGES = dcache_uarch_pkg::NUM_SETS > 8 ? dcache_uarch_pkg::NUM_SETS - 8 : 0;
`else
            localparam int EXTRA_SCAN_EDGES = 0;
`endif

            logic clk = 0;
            logic n_rst = 0;
            // Stop this fixture after its checks while the other cases complete.
            always #5 begin
                if (!done) begin
                    clk = !clk;
                end
            end
            cache_fabric_if bus();
            coherent_bus_if coherent();
            assign coherent.shared = 1'b0;
            assign coherent.upgrade_wait = 1'b0;
            assign coherent.lock_wait = 1'b0;
            assign coherent.snoop_command = coherence_pkg::SNOOP_NONE;
            assign coherent.snoop_address = '0;
            datapath_report_if #(.LANES(`PRISM_RETIREMENT_LANES)) report();
            logic halted;
            logic flushed;
            core_tile DUT(.clk(clk), .n_rst(n_rst), .cache_bus(bus), .coherent(coherent),
                .report(report), .halted(halted), .flushed(flushed),
                .soft_irq(1'b0), .timer_irq(1'b0), .external_irq(1'b0));
            logic [63:0] mem[0:3];
            logic instruction_ready = 0; // each instruction beat waits one cycle
            logic [31:0] expected_pc[$];
            int count = 0;
            int iteration = 0; // loop passes started, which equals s0
            assign bus.instruction_wait = bus.instruction_read && !instruction_ready;
            assign bus.instruction_error = 0;
            assign bus.instruction_data = mem[bus.instruction_address[4:3]];
            assign bus.data_wait = 0;
            assign bus.data_error = 0;
            assign bus.data_read_data = 0;

            always @(posedge clk) begin
                instruction_ready <= bus.instruction_read && !instruction_ready;
            end

            always @(negedge clk) begin
                #1;
                for (int lane = 0; lane < $size(report.retired); lane++) begin
                    automatic datapath_report_pkg::retirement_t entry = report.retired[lane];
                    if (n_rst && entry.valid && !entry.trap) begin
                        automatic logic [31:0] pc = expected_pc.pop_front();
                        count++;
                        if (entry.pc != pc) begin
                            $fatal(1, "Retirement %0d at %h, expected %h", count, entry.pc, pc);
                        end

                        if (pc == 32'h06) begin
                            iteration++;
                        end

                        if (pc == 32'h0e && (entry.instruction != 32'h01040293 ||
                                entry.rd_value != 32'h10 + iteration)) begin
                            $fatal(1, "Straddled addi at 0x0e: instruction=%h t0=%h", entry.instruction,
                                entry.rd_value);
                        end
                    end
                end
            end

            initial begin
                mem[0] = 64'h0405003004934401; // 0x00 c.li s0,0; 0x02 addi s1,zero,3; 0x06 c.addi s0,1
                mem[1] = 64'h0293000100010001; // 0x08-0x0c c.nop x3; 0x0e addi t0,s0,16 (low half)
                mem[2] = 64'h5073f8ed14fd0104; // high half; 0x12 c.addi s1,-1; 0x14 c.bnez s1,0x06; 0x16 csrwi mie,0 (low half)
                mem[3] = 64'h0000105000733040; // high half; 0x1a wfi
                expected_pc = {32'h00, 32'h02};
                repeat (3) begin
                    expected_pc = {expected_pc, 32'h06, 32'h08, 32'h0a, 32'h0c, 32'h0e, 32'h12, 32'h14};
                end
                expected_pc = {expected_pc, 32'h16, 32'h1a};
                repeat (3) begin
                    @(negedge clk);
                end

                n_rst = 1;
                wait (flushed);
                @(negedge clk);
                #2;
                if (count != 25 || expected_pc.size() != 0) begin
                    $fatal(1, "Retired %0d instructions, expected 25", count);
                end
                $display("CASE: 32-bit instructions straddling words and beats through the tile's fetch path");
                done = 1'b1;
            end
            initial begin
                #(20000 + 10 * longint'(EXTRA_SCAN_EDGES)); // 10 ns per edge
                if (!done) begin
                    $fatal(1, "compressed_fetch timeout");
                end
            end
