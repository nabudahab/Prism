// Assemble verification/programs/rv32a.S through core_synthesis_top_tb_atomics.S
// and run it across the flat boundary with A: LR/SC, every AMO, an eight-pass
// LR/SC loop and three misaligned-atomic traps. A 10 ns clock drives the fixture
// with the gate-level harness's response delays; gate_level_memory uses its
// default +LATENCY and FINISH_ON_WFI stops the core at the program's final WFI.
// Checks that the run completes within MAX_CYCLES, that at least one write
// completes at the data cache while the hart holds the line lock, and the three
// words the program leaves in RAM.
// Run: make sim verification/configs/singlecycle.toml BENCH=source/core_tiles/singlecycle/checks/core_synthesis_top_tb.sv CASE=atomics

            localparam real PERIOD_NS = 10.0;
            localparam int RESET_CYCLES = 4;
            // rv32a.S retires fewer than 200 instructions; each takes a few memory latencies.
            localparam int MAX_CYCLES = 20000;
            // rv32a.S's data words at RAM offsets 0x1000, 0x1004 and 0x1008, as
            // gate_level_memory word indices.
            localparam int RESULT_WORDS = 3;
            localparam int RESULT_INDEX[RESULT_WORDS] = '{32'h400, 32'h401, 32'h402};
            // 0x1000: amomin.w leaves 0x80000000 and amomaxu.w with zero keeps it.
            // 0x1004: amoswap.w stores the word's own address; eight LR/SC passes add 3 each.
            // 0x1008: the handler's count of the three misaligned atomics.
            localparam logic [31:0] EXPECTED[RESULT_WORDS] = '{
                32'h80000000,
                memory_map_pkg::RAM_BASE + 32'h1004 + 32'd24,
                32'd3
            };
            int cycle = 0;
            int locked_writes = 0; // completed at the cache with data.lock high
            logic [31:0] last_pc = '0; // most recent retired or trapping PC
            datapath_report_pkg::retirement_t record;

            assign record = datapath_report_pkg::retirement_t'(retired);

            initial begin
                input_delay_ns = PERIOD_NS / 4.0;
                response_delay_ns = PERIOD_NS / 8.0;
                clk = 1'b0;
                n_rst = 1'b0;
                forever begin
                    #(PERIOD_NS / 2.0);
                    clk = !clk;
                end
            end

            // Release reset on a falling edge.
            initial begin
                #(PERIOD_NS * RESET_CYCLES);
                n_rst = 1'b1;
            end

            // The report publishes on the rising edge; sample it mid-cycle.
            always @(negedge clk) begin
                #1;
                if (n_rst && record.valid) begin
                    last_pc = record.pc;
                end
            end

            always @(posedge clk) begin
                if (n_rst) begin
                    cycle = cycle + 1;
                    if (data.lock && data.write_enable && data.hit) begin
                        locked_writes = locked_writes + 1;
                    end

                    if (run_complete) begin
                        if (locked_writes == 0) begin
                            $fatal(1, "No write completed at the data cache under the line lock");
                        end

                        for (int i = 0; i < RESULT_WORDS; i++) begin
                            if (memory.memory[RESULT_INDEX[i]] !== EXPECTED[i]) begin
                                $fatal(1, "RAM offset %h: %h, expected %h", RESULT_INDEX[i] * 4,
                                    memory.memory[RESULT_INDEX[i]], EXPECTED[i]);
                            end
                        end

                        $display("PASS core_synthesis_top_tb CASE=atomics: halted after %0d cycles, %0d locked writes",
                            cycle, locked_writes);
                        $finish;
                    end
                    else if (cycle >= MAX_CYCLES) begin
                        $fatal(1, "No halt after %0d cycles; last retired PC %h, lock %b, lock_wait %b",
                            cycle, last_pc, data.lock, data.lock_wait);
                    end
                end
            end
