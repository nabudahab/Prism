// Gate-level comparison stimulus for scripts/gate_level.py. gate_level_harness
// drives clk, n_rst and both response delays and traces the wrapper outputs;
// +IMAGE supplies the program at RAM_BASE and inactive request payloads trace
// as zero. +DUMP receives the backing RAM at the end of the window.
// Run: make gls verification/configs/singlecycle.toml BOUNDARY=core NETLIST=routed

            localparam int OBSERVED_W = 2 + 32 + 4 + 32 + SIZE_W + 32 + 32 + SIZE_W + 4 + RETIRED_W;
            logic peripheral_clk;
            logic window_done;
            string dump_path;

            gate_level_harness #(.WIDTH(OBSERVED_W), .RETIRED_W(RETIRED_W)) harness (
                .clk(clk),
                .peripheral_clk(peripheral_clk),
                .n_rst(n_rst),
                .input_delay_ns(input_delay_ns),
                .response_delay_ns(response_delay_ns),
                // icache_if/dcache_if request fields are meaningful under their enables.
                // Keep controls visible and zero inactive payloads in the trace only.
                .observed({data_lock, instruction_read, (instruction_read ? instruction_address : 32'b0),
                           data_read, data_write, data_halt,
                           data_probe_accept, (data_probe_accept ? data_probe_address : 32'b0),
                           (data_probe_accept ? data_probe_size : {SIZE_W{1'b0}}),
                           (data_request ? data_address : 32'b0),
                           (data_write ? data_write_data : 32'b0),
                           (data_request ? data_size : {SIZE_W{1'b0}}),
                           halted, invalidate_instruction, instruction_invalidate, data_clean, retired}),
                // run_complete ends a +RUN_TO_HALT window.
                .halted(run_complete),
                .load_done(1'b1),
                .load_ready(),
                .window_done(window_done)
            );

            // The memory image at the end of the window goes to +DUMP.
            always @(posedge window_done) begin
                if ($value$plusargs("DUMP=%s", dump_path)) begin
                    memory.dump(dump_path);
                end
                $finish;
            end
