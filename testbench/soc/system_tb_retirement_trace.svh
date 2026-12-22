// Retirement trace shared by the program and coherent workload fixtures of system_tb.
// +TRACE=<path> receives every valid retirement record and trap entry of every
// hart, in the order the harts' reports publish them: a record is sampled 1 ns
// after its hart's falling tile_clk edge, and records sampled at the same time
// follow ascending hart number. The writer runs 1 ns after a sample and writes
// only records sampled before that time, so tile clocks of different periods
// still merge in sampling order. One hart writes the 16 columns of
// stream_compare.FIELDS; several harts prepend a hart column, and each hart's
// order field keeps counting its own records. The includer defines
// PRISM_TRACE_REPORTS as the SoC's per-hart report array and declares n_rst
// and tile_clk; it calls retirement_trace_finish() before $finish.
// Run: make sim configs/duo.toml BENCH=system_tb CASE=coherent_parallel
            string retirement_trace_path;
            int retirement_trace = 0; // file descriptor; 0 without +TRACE
            bit [NUM_HARTS-1:0] saw_hart_halt; // terminal record queued when tracing
            // Monitors append at their sample time, so the queues stay in sampling order.
            datapath_report_pkg::retirement_t retirement_queue[$];
            int retirement_hart[$];
            realtime retirement_sampled[$];
            int retirement_queued = 0;

            initial begin
                if ($value$plusargs("TRACE=%s", retirement_trace_path)) begin
                    retirement_trace = $fopen(retirement_trace_path, "w");
                    if (retirement_trace == 0) begin
                        $fatal(1, "Cannot open retirement trace %s", retirement_trace_path);
                    end
                    if (NUM_HARTS == 1) begin
                        $fdisplay(retirement_trace, "order,pc,instruction,pc_after,rd_write,rd,rd_value,memory_completed,memory_address,read_mask,write_mask,read_value,write_value,trap,cause,halt");
                    end
                    else begin
                        $fdisplay(retirement_trace, "hart,order,pc,instruction,pc_after,rd_write,rd,rd_value,memory_completed,memory_address,read_mask,write_mask,read_value,write_value,trap,cause,halt");
                    end
                    $fflush(retirement_trace);
                end
            end

            task automatic retirement_trace_line(input datapath_report_pkg::retirement_t entry, input int hart);
                if (NUM_HARTS == 1) begin
                    $fdisplay(retirement_trace, "%x,%x,%x,%x,%x,%x,%x,%x,%x,%x,%x,%x,%x,%x,%x,%x",
                        entry.order, entry.pc, entry.instruction, entry.pc_after,
                        entry.rd_write, entry.rd, entry.rd_value, entry.memory_completed,
                        entry.memory_address, entry.read_mask, entry.write_mask,
                        entry.read_value, entry.write_value, entry.trap, entry.cause, entry.halt);
                end
                else begin
                    $fdisplay(retirement_trace, "%x,%x,%x,%x,%x,%x,%x,%x,%x,%x,%x,%x,%x,%x,%x,%x,%x",
                        hart, entry.order, entry.pc, entry.instruction, entry.pc_after,
                        entry.rd_write, entry.rd, entry.rd_value, entry.memory_completed,
                        entry.memory_address, entry.read_mask, entry.write_mask,
                        entry.read_value, entry.write_value, entry.trap, entry.cause, entry.halt);
                end
            endtask

            // Write queued records in sampling order; records sampled at one time
            // follow ascending hart number, each hart's in lane order. Without
            // all_records, records sampled at the current time wait for the next
            // call so that every hart's sample at that time joins them.
            task automatic retirement_trace_write(input bit all_records);
                int ready;
                int first;
                int last;
                ready = 0;
                while (ready < retirement_sampled.size() && (all_records || retirement_sampled[ready] < $realtime)) begin
                    ready++;
                end
                first = 0;
                while (first < ready) begin
                    last = first;
                    while (last < ready && retirement_sampled[last] == retirement_sampled[first]) begin
                        last++;
                    end
                    for (int hart = 0; hart < NUM_HARTS; hart++) begin
                        for (int index = first; index < last; index++) begin
                            if (retirement_hart[index] == hart) begin
                                retirement_trace_line(retirement_queue[index], hart);
                            end
                        end
                    end
                    first = last;
                end
                for (int index = 0; index < ready; index++) begin
                    void'(retirement_queue.pop_front());
                    void'(retirement_hart.pop_front());
                    void'(retirement_sampled.pop_front());
                end
                retirement_queued -= ready;
                // stream_compare reads the trace through a FIFO while the bench runs.
                $fflush(retirement_trace);
            endtask

            // Write every queued record and close the trace; the reader sees its end.
            task automatic retirement_trace_finish();
                if (retirement_trace != 0) begin
                    retirement_trace_write(1);
                    $fclose(retirement_trace);
                    retirement_trace = 0;
                end
            endtask

            for (genvar hart = 0; hart < NUM_HARTS; hart++) begin : retirement_trace_monitor
                always @(negedge tile_clk[hart]) begin
                    #1; // After reports that publish on the falling edge settle.
                    if (n_rst) begin
                        for (int lane = 0; lane < $size(`PRISM_TRACE_REPORTS[hart].retired); lane++) begin
                            if (`PRISM_TRACE_REPORTS[hart].retired[lane].valid) begin
                                if (!`PRISM_TRACE_REPORTS[hart].retired[lane].trap &&
                                    `PRISM_TRACE_REPORTS[hart].retired[lane].halt) begin
                                    saw_hart_halt[hart] = 1'b1;
                                end
                                if (retirement_trace != 0) begin
                                    retirement_queue.push_back(`PRISM_TRACE_REPORTS[hart].retired[lane]);
                                    retirement_hart.push_back(hart);
                                    retirement_sampled.push_back($realtime);
                                    retirement_queued++;
                                end
                            end
                        end
                    end
                end
            end

            always begin
                wait (retirement_queued != 0);
                #1;
                if (retirement_trace != 0) begin
                    retirement_trace_write(0);
                end
            end
