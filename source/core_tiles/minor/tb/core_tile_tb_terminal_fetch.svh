// A terminal WFI (mie == 0 from reset) at each of the eight word positions of
// a 32-byte run of ADDI x0 instructions, with the instruction latency from 1 to
// 16 cycles, so that the front end has line requests queued or in flight when
// the WFI commits. directed_env checks that once flushed rises, halted and
// flushed stay high and no fabric request starts; the case checks that the WFI
// is the last record.
// Included by directed_env.sv with CASE="terminal_fetch".
// Run: make sim configs/minor.toml BENCH=core_tile_tb CASE=directed


    initial begin
        device_initial = '{default: 32'h0};
        max_cycles = 2000;
        for (int position = 0; position < 8; position++) begin
            image = '{default: 32'h00000013}; // addi x0,x0,0
            image[position] = 32'h10500073; // wfi
            for (int latency = 1; latency <= 16; latency++) begin
                instruction_latency = latency;
                run();
                if (records.size() != position + 1 || !records[position].halt ||
                        records[position].pc != 32'h80000000 + 4 * position) begin
                    $fatal(1, "terminal_fetch position %0d latency %0d: %0d records", position, latency,
                        records.size());
                end
            end
        end

        $display("CASE terminal_fetch: halted and flushed held with queued line requests");
        finish();
    end
