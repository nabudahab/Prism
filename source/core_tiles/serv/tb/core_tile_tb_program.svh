// Runs the +IMAGE program from RAM_BASE to its terminal WFI. Writes one row per record
// to +TRACE and the final RAM to +DUMP. +LATENCY and +MAX_CYCLES configure the model.
// Run: make sim source/core_tiles/serv/core.toml BENCH=core_tile_tb CASE=assembly_lat7/test_alu_fwd

        localparam int WORDS = `PRISM_RAM_BYTES / 4;
        localparam logic [31:0] HART_ID = 0;
        `include "core_tile_tb_environment.svh"
        string image_path;
        string trace_path;
        string dump_path;
        int trace_file;
        int dump_file;
        int max_cycles = 200000;
        int written = 0; // records already in the trace
        bit terminal = 1'b0; // The trace holds the halt record.

        initial begin
            if (!$value$plusargs("IMAGE=%s", image_path) || !$value$plusargs("TRACE=%s", trace_path)) begin
                $fatal(1, "Supply IMAGE and TRACE");
            end
            void'($value$plusargs("LATENCY=%d", latency));
            void'($value$plusargs("MAX_CYCLES=%d", max_cycles));
            $readmemh(image_path, memory);
            trace_file = $fopen(trace_path, "w");
            if (trace_file == 0) begin
                $fatal(1, "Cannot open the trace");
            end
            $fdisplay(trace_file, "order,pc,instruction,pc_after,rd_write,rd,rd_value,memory_completed,memory_address,read_mask,write_mask,read_value,write_value,trap,cause,halt");
            repeat (4) begin
                @(negedge clk);
            end
            n_rst = 1'b1;
        end

        always @(negedge clk) begin
            datapath_report_pkg::retirement_t entry;
            #3;
            while (written < records.size()) begin
                entry = records[written];
                written++;
                terminal |= entry.halt;
                $fdisplay(trace_file, "%0x,%0x,%0x,%0x,%0x,%0x,%0x,%0x,%0x,%0x,%0x,%0x,%0x,%0x,%0x,%0x",
                    entry.order, entry.pc, entry.instruction, entry.pc_after, entry.rd_write, entry.rd, entry.rd_value,
                    entry.memory_completed, entry.memory_address, entry.read_mask, entry.write_mask, entry.read_value,
                    entry.write_value, entry.trap, entry.cause, entry.halt);
            end

            if (terminal && halted && flushed) begin
                if ($value$plusargs("DUMP=%s", dump_path)) begin
                    dump_file = $fopen(dump_path, "w");
                    if (dump_file == 0) begin
                        $fatal(1, "Cannot open the RAM dump");
                    end
                    foreach (memory[i]) begin
                        $fdisplay(dump_file, "%08x", memory[i]);
                    end
                    $fclose(dump_file);
                end
                $fclose(trace_file);
                $display("PASS serv program: %0d records, %0d clocks", written, cycles);
                $finish;
            end

            if (cycles > max_cycles) begin
                $fatal(1, "SERV program timed out");
            end
        end
