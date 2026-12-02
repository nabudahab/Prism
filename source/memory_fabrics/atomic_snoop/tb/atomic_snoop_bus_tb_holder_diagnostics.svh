// Three tile ports and one master drive conflicting snoop responses. Check the
// illegal-holder diagnostic before the sampling edge and its reset value.
// Run: make sim source/memory_fabrics/atomic_snoop/fabric.toml BENCH=atomic_snoop_bus_tb

        import coherence_pkg::*;
        import atomic_snoop_uarch_pkg::*;
        localparam bit MASTER = 1'(diagnostic % 2);
        localparam bit MIXED = 1'((diagnostic / 2) % 2);
        localparam clean_line_source_t SOURCE = clean_line_source_t'(diagnostic / 4);
        logic clk = 1'b0;
        logic n_rst = 1'b0;
        logic inject_fault = 1'b0;
        bit done = 1'b0;
        cache_fabric_if cache_bus[3]();
        coherent_bus_if coherent[3]();
        mmio_if masters[1]();
        memory_port_if ramif();
        assign diagnostic_done[diagnostic] = done;
        always #5 begin
            clk = !clk;
        end
        atomic_snoop_bus #(.NUM_TILES(3), .NUM_MASTERS(1), .CLEAN_LINE_SOURCE(SOURCE)) dut(
            clk, n_rst, cache_bus, coherent, masters, ramif);
        assign ramif.complete = 1'b0;
        assign ramif.error = 1'b0;
        assign ramif.read_data = '0;
        assign masters[0].clk = clk;
        assign masters[0].n_rst = n_rst;
        assign masters[0].valid = n_rst && MASTER;
        assign masters[0].write = 1'b0;
        assign masters[0].address = memory_map_pkg::RAM_BASE;
        assign masters[0].write_data = '0;
        assign masters[0].byte_enable = '1;
        for (genvar tile = 0; tile < 3; tile++) begin : peers
            assign cache_bus[tile].instruction_read = '0;
            assign cache_bus[tile].instruction_address = '0;
            assign cache_bus[tile].data_read = n_rst && !MASTER && tile == 0;
            assign cache_bus[tile].data_write = '0;
            assign cache_bus[tile].data_address = memory_map_pkg::RAM_BASE;
            assign cache_bus[tile].data_write_data = '0;
            assign cache_bus[tile].data_mask = '1;
            assign coherent[tile].request = !MASTER && tile == 0 ? COHERENT_READ : COHERENT_NONE;
            assign coherent[tile].snoop_line = '0;
            assign coherent[tile].lock = 1'b0;
            assign coherent[tile].lock_address = '0;
            always_ff @(posedge clk or negedge n_rst) begin
                if (!n_rst) begin
                    coherent[tile].snoop_response <= SNOOP_PENDING;
                end
                else if (coherent[tile].snoop_command == SNOOP_NONE || !inject_fault) begin
                    coherent[tile].snoop_response <= SNOOP_PENDING;
                end
                else if (tile == 0) begin
                    coherent[tile].snoop_response <= SNOOP_MISS;
                end
                else begin
                    coherent[tile].snoop_response <= MIXED && tile == 2 ? SNOOP_CLEAN : SNOOP_DIRTY;
                end
            end
        end
        initial begin
            repeat (3) begin
                @(negedge clk);
            end
            assert (!holder_diagnostics[diagnostic].dut.illegal_holders)
            else begin
                $fatal(1, "Holder diagnostic during reset");
            end
            n_rst = 1'b1;
            repeat (3) begin
                @(negedge clk);
                assert (!holder_diagnostics[diagnostic].dut.illegal_holders)
                else begin
                    $fatal(1, "Pending responses trigger holder diagnostic");
                end
            end
            inject_fault = 1'b1;
            // Registered peer replies settle after this rising edge. The
            // predicate is observable before its next assertion sampling edge.
            @(negedge clk);
            assert (holder_diagnostics[diagnostic].dut.illegal_holders)
            else begin
                $fatal(1, "Missing holder diagnostic master=%0d mixed=%0d source=%0d", MASTER, MIXED, SOURCE);
            end
            n_rst = 1'b0;
            #1;
            assert (!holder_diagnostics[diagnostic].dut.illegal_holders)
            else begin
                $fatal(1, "Reset must clear holder diagnostic");
            end
            $display("PASS holder diagnostic master=%0d mixed=%0d source=%0d", MASTER, MIXED, SOURCE);
            done = 1'b1;
        end
