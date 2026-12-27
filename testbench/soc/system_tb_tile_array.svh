// A coherent CPU with a fetch model and a ROM-backed synthesis top run for 15000 clocks.
// The CPU's tiles use the clocks TILE_HALF_PS selects; the synthesis top runs on clk.
// Check fetch progress on each hart, and retirement progress on each hart in
// PRISM_RETIREMENT_HARTS; a hart without retirement records shows only that it
// fetched and did not halt.
// Run: make sim configs/duo.toml BENCH=system_tb CASE=directed_array

            bit case_done = 0;
            assign done[7] = case_done;
            import memory_bus_pkg::*;
            logic clk = 0;
            logic n_rst = 0;
            logic cpu_halt;
            logic soc_halt;
            memory_port_if target();
            mmio_if masters[1]();
            assign masters[0].clk = clk;
            assign masters[0].n_rst = n_rst;
            assign masters[0].valid = 1'b0;
            assign masters[0].write = 1'b0;
            assign masters[0].address = '0;
            assign masters[0].write_data = '0;
            assign masters[0].byte_enable = '0;

            `include "system_tb_tile_clocks.svh"

            cpu #(.NUM_HARTS(NUM_HARTS), .NUM_MASTERS(0), .ASYNC_TILES(ASYNC_TILES)) cpu_dut (
                .clk(clk), .n_rst(n_rst), .fabric_n_rst(n_rst),
                .tile_clk(tile_clk), .tile_n_rst({NUM_HARTS{n_rst}}),
                .halt(cpu_halt), .ramif(target), .masters(masters),
                .soft_irq({NUM_HARTS{1'b0}}), .timer_irq({NUM_HARTS{1'b0}}), .external_irq({NUM_HARTS{1'b0}}), .watch_fetch_address('0), .watch_fetched()
            );
            synthesis_top soc_dut (
                .clk(clk), .n_rst(n_rst), .peripheral_clk(clk), .peripheral_n_rst(n_rst),
                .dbg_addr('0), .dbg_write(1'b0), .dbg_data_in('0), .dbg_data_out(), .halted(soc_halt),
                .soft_irq(1'b0), .timer_irq(1'b0), .external_irq(1'b0)
            );
            always #5 begin
                clk = !clk;
            end

            // Both halves encode jal x0, 0, so either word parks at its own address.
            assign system_tb.directed.tile_array.target.read_data = 64'h0000006f0000006f;
            assign system_tb.directed.tile_array.target.complete = n_rst && system_tb.directed.tile_array.target.valid;
            assign system_tb.directed.tile_array.target.error = 1'b0;
            int cpu_retired[NUM_HARTS];
            int soc_retired[NUM_HARTS];
            int cpu_fetches[NUM_HARTS];
            int soc_fetches[NUM_HARTS];

            for (genvar hart = 0; hart < NUM_HARTS; hart++) begin : monitor
                always @(negedge tile_clk[hart]) begin
                    #1;
                    if (n_rst && !case_done) begin
                        for (int lane = 0; lane < $size(system_tb.directed.tile_array.cpu_dut.reports[hart].retired); lane++) begin
                            if (system_tb.directed.tile_array.cpu_dut.reports[hart].retired[lane].valid &&
                                !system_tb.directed.tile_array.cpu_dut.reports[hart].retired[lane].trap) begin
                                cpu_retired[hart]++;
                            end
                        end
                    end
                end
                always @(negedge clk) begin
                    #1;
                    if (n_rst && !case_done) begin
                        for (int lane = 0; lane < $size(system_tb.directed.tile_array.soc_dut.soc.CPU.reports[hart].retired); lane++) begin
                            if (system_tb.directed.tile_array.soc_dut.soc.CPU.reports[hart].retired[lane].valid &&
                                !system_tb.directed.tile_array.soc_dut.soc.CPU.reports[hart].retired[lane].trap) begin
                                soc_retired[hart]++;
                            end
                        end
                    end
                end
                always @(posedge clk) begin
                    if (n_rst && !case_done) begin
                        if (system_tb.directed.tile_array.cpu_dut.cache_bus[hart].instruction_read && !system_tb.directed.tile_array.cpu_dut.cache_bus[hart].instruction_wait) begin
                            assert (!system_tb.directed.tile_array.cpu_dut.cache_bus[hart].instruction_error)
                            else begin
                                $fatal(1, "cpu hart %0d fetch error", hart);
                            end
                            cpu_fetches[hart]++;
                        end
                        if (system_tb.directed.tile_array.soc_dut.soc.CPU.cache_bus[hart].instruction_read && !system_tb.directed.tile_array.soc_dut.soc.CPU.cache_bus[hart].instruction_wait) begin
                            assert (!system_tb.directed.tile_array.soc_dut.soc.CPU.cache_bus[hart].instruction_error)
                            else begin
                                $fatal(1, "system hart %0d fetch error", hart);
                            end
                            soc_fetches[hart]++;
                        end
                    end
                end
            end

            initial begin
                assert (`PRISM_NUM_HARTS == NUM_HARTS)
                else begin
                    $fatal(1, "tile_array hart count must match the generated cluster");
                end
                for (int hart = 0; hart < NUM_HARTS; hart++) begin
                    cpu_retired[hart] = 0;
                    soc_retired[hart] = 0;
                    cpu_fetches[hart] = 0;
                    soc_fetches[hart] = 0;
                end
                repeat (4) begin
                    @(negedge clk);
                end
                n_rst = 1;
                repeat (15000) begin // A bit-serial tile on a slow clock retires about once in 120 clocks.
                    @(negedge clk);
                end
                #2;
                for (int hart = 0; hart < NUM_HARTS; hart++) begin
                    automatic bit reports = ((`PRISM_RETIREMENT_HARTS >> hart) & 1) != 0;
                    $display("COVER tile_array hart=%0d cpu_retired=%0d system_retired=%0d cpu_fetches=%0d system_fetches=%0d%s",
                        hart, cpu_retired[hart], soc_retired[hart], cpu_fetches[hart], soc_fetches[hart],
                        reports ? "" : " (no retirement records)");
                    assert ((!reports || (cpu_retired[hart] > 100 && soc_retired[hart] > 100)) &&
                        cpu_fetches[hart] > 0 && soc_fetches[hart] > 0)
                    else begin
                        $fatal(1, "hart %0d progress: cpu=%0d system=%0d fetches=%0d/%0d",
                            hart, cpu_retired[hart], soc_retired[hart], cpu_fetches[hart], soc_fetches[hart]);
                    end
                end
                assert (!cpu_halt && !soc_halt && (!system_tb.directed.tile_array.target.valid ||
                    system_tb.directed.tile_array.target.operation != MEMORY_WRITE))
                else begin
                    $fatal(1, "parking loops stopped or wrote memory");
                end
                $display("CASE tile_array: %0d cpu/system harts fetch and retire for 15000 clocks", NUM_HARTS);
                case_done = 1;
            end
