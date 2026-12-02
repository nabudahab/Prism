// Seven sources interrupt a controller with a register host. Check PENDING masking
// of uninstalled sources, arbitration latency, priority ties, masks, stale claims,
// nested service, ENABLE alias reads, out-of-range completions, in-service
// sources surviving a mask cycle, notification under back-to-back writes, and
// the reset priority of every source.
// Run: make sim source/soc/peripherals/interrupt_controller/component.toml BENCH=irq_controller_tb

        import memory_map_pkg::*;
        localparam logic [31:0] PRESENT = 32'h8000030f;
        logic clk = 0;
        logic [31:0] sources = 0;
        logic irq;
        mmio_if bus();

        always #5 begin
            clk = !clk;
        end
        assign irq_controller_tb.arbitration.bus.clk = clk;
        irq_controller #(.PRESENT_MASK(PRESENT)) dut(.bus(bus), .sources(sources), .external_irq(irq), .software_irq());

        // Requests complete on consecutive edges when callers make consecutive
        // accesses. Sample response data before that edge's register updates.
        task automatic access(input bit write_access, input int unsigned offset,
                              input logic [31:0] data, input logic [31:0] expected,
                              input bit expected_error = 0, input logic [3:0] mask = 4'hf);
            logic [31:0] result;
            @(negedge clk);
            irq_controller_tb.arbitration.bus.valid = 1;
            irq_controller_tb.arbitration.bus.write = write_access;
            irq_controller_tb.arbitration.bus.address = IRQ_BASE + (offset & 32'hfffffff8);
            irq_controller_tb.arbitration.bus.byte_enable = offset[2] ? {mask, 4'b0} : {4'b0, mask};
            irq_controller_tb.arbitration.bus.write_data = offset[2] ? {data, 32'b0} : {32'b0, data};
            @(posedge clk);
            result = offset[2] ? irq_controller_tb.arbitration.bus.read_data[63:32] : irq_controller_tb.arbitration.bus.read_data[31:0];
            assert(irq_controller_tb.arbitration.bus.ready && irq_controller_tb.arbitration.bus.error == expected_error)
                else begin
                    $fatal(1, "offset %h ready/error", offset);
                end
            if (!write_access && !expected_error) begin
                assert(result == expected)
                    else begin
                        $fatal(1, "offset %h: got %h expected %h", offset, result, expected);
                    end
            end
            #1;
        endtask

        task automatic write_word(input int unsigned offset, input logic [31:0] data,
                                  input bit expected_error = 0, input logic [3:0] mask = 4'hf);
            access(1, offset, data, 0, expected_error, mask);
        endtask

        task automatic read_word(input int unsigned offset, input logic [31:0] expected);
            access(0, offset, 0, expected);
        endtask

        task automatic idle_clock;
            @(negedge clk);
            irq_controller_tb.arbitration.bus.valid = 0;
            @(posedge clk);
            #1;
        endtask

        initial begin
            irq_controller_tb.arbitration.bus.n_rst = 0;
            irq_controller_tb.arbitration.bus.valid = 0;
            irq_controller_tb.arbitration.bus.write = 0;
            irq_controller_tb.arbitration.bus.address = IRQ_BASE;
            irq_controller_tb.arbitration.bus.byte_enable = 8'h0f;
            irq_controller_tb.arbitration.bus.write_data = 0;
            idle_clock();
            assert(!irq)
                else begin
                    $fatal(1, "reset IRQ");
                end
            @(negedge clk);
            irq_controller_tb.arbitration.bus.n_rst = 1;
            read_word('h14, PRESENT);
            read_word('h04, 0);

            // Every source line high: PENDING reports only installed sources,
            // and nothing is ACTIVE while ENABLE is clear.
            sources = 32'hffffffff;
            read_word('h00, PRESENT);
            read_word('h08, 0);
            sources = 0;
            read_word('h18, 0);
            for (int source_id = 0; source_id < 32; source_id++) begin
                read_word('h100 + 4 * source_id, 1);
            end
            write_word('h04, 32'hffffffff);
            read_word('h04, PRESENT);

            // A level becomes visible only after arbitration samples it. The
            // second claim completes one clock after the first successful claim.
            sources = 1;
            #1;
            assert(!irq)
                else begin
                    $fatal(1, "IRQ bypasses winner register");
                end
            read_word('h18, 0);
            assert(irq)
                else begin
                    $fatal(1, "registered IRQ missing");
                end
            read_word('h18, 1);
            read_word('h18, 0);
            read_word('h08, 0);
            assert(!irq)
                else begin
                    $fatal(1, "in-service source keeps IRQ asserted");
                end

            // Completion releases a held level for the next arbitration sample.
            write_word('h18, 1);
            read_word('h18, 0);
            read_word('h18, 1);
            sources = 0;
            write_word('h18, 1);
            write_word('h18, 1, 1);

            // Drop the sampled level during the latency cycle. A rejected claim
            // must leave its in-service bit clear, making completion invalid.
            sources = 1;
            idle_clock();
            sources = 0;
            read_word('h18, 0);
            write_word('h18, 1, 1);
            read_word('h00, 0);

            // The sampled low-priority winner remains claimable while a higher
            // priority arrives. Both claims may remain in service simultaneously.
            write_word('h100, 2);
            write_word('h104, 9);
            sources = 1;
            idle_clock();
            sources = 3;
            read_word('h18, 1);
            read_word('h18, 2);
            read_word('h18, 0);
            read_word('h08, 0);
            sources = 0;
            write_word('h18, 1);
            write_word('h18, 2);
            write_word('h18, 2, 1);

            // A priority write is visible to arbitration on the following edge.
            write_word('h100, 10);
            sources = 3;
            idle_clock();
            write_word('h104, 15);
            read_word('h18, 1);
            read_word('h18, 2);
            sources = 0;
            write_word('h18, 2);
            write_word('h18, 1);

            // Mask writes invalidate a sampled winner before the next claim.
            sources = 1;
            idle_clock();
            write_word('h10, 1);
            read_word('h18, 0);
            read_word('h00, 1);
            write_word('h18, 1, 1);
            write_word('h0c, 1);
            read_word('h18, 0);
            read_word('h18, 1);
            sources = 0;
            write_word('h18, 1);

            // Byte enables apply to mask aliases and priorities independently.
            // A priority changes exactly when its write enables byte 0.
            write_word('h04, 0);
            // ENABLE writes only its enabled bytes: a held source 0 stays
            // masked while byte 1 is written with ones.
            sources = 1;
            write_word('h04, 32'hffffffff, 0, 4'h2);
            read_word('h04, 'h300);
            idle_clock();
            idle_clock();
            assert(!irq)
                else begin
                    $fatal(1, "ENABLE byte 1 write enabled source 0");
                end
            read_word('h18, 0);
            write_word('h04, 32'hffffffff, 0, 4'h8);
            read_word('h04, 'h80000300);
            write_word('h04, 0, 0, 4'h2);
            read_word('h04, 'h80000000);
            sources = 0;
            write_word('h04, 0);
            write_word('h0c, 32'hffffffff, 0, 4'h2);
            read_word('h04, 'h300);
            write_word('h10, 'h100, 0, 4'h1);
            read_word('h04, 'h300);
            write_word('h10, 'h100, 0, 4'h2);
            read_word('h04, 'h200);
            write_word('h100, 0, 0, 4'h2);
            read_word('h100, 10);
            write_word('h100, 7, 0, 4'h1);
            read_word('h100, 7);
            write_word('h100, 0);
            write_word('h104, 0);
            write_word('h17c, 0);
            write_word('h04, PRESENT);

            // Priority zero remains eligible; equal priorities select lower IDs,
            // including arbitration across the root's two subtrees.
            sources = 32'h80000003;
            idle_clock();
            read_word('h18, 1);
            read_word('h18, 0);
            read_word('h18, 2);
            read_word('h18, 0);
            read_word('h18, 32);
            read_word('h18, 0);
            read_word('h08, 0);
            sources = 0;
            write_word('h18, 2);
            write_word('h18, 32);
            write_word('h18, 1);
            write_word('h18, 0, 1);
            write_word('h18, 33, 1);
            access(0, 'h18, 0, 0, 1, 4'h1);
            write_word('h18, 1, 1, 4'h1);

            // ENABLE_SET and ENABLE_CLEAR read ENABLE, not ACTIVE: installed
            // sources 0-3 are enabled but only source 1 is high.
            sources = 2;
            read_word('h08, 2);
            read_word('h0c, PRESENT);
            read_word('h10, PRESENT);
            sources = 0;

            // An out-of-range completion is an error even when its low six
            // bits name an in-service ID; claimed ID 1 stays in service.
            sources = 1;
            idle_clock();
            read_word('h18, 1);
            write_word('h18, 65, 1);
            write_word('h18, 32'h80000001, 1);
            idle_clock();
            assert(!irq)
                else begin
                    $fatal(1, "out-of-range completion released ID 1");
                end
            read_word('h08, 0);
            read_word('h18, 0);

            // Masking and re-enabling an in-service source keeps it in
            // service: ACTIVE stays clear and no claim returns it until
            // completion. Both the alias pair and ENABLE itself are used.
            write_word('h10, 1);
            write_word('h0c, 1);
            idle_clock();
            assert(!irq)
                else begin
                    $fatal(1, "re-enabled in-service source raised IRQ");
                end
            read_word('h08, 0);
            read_word('h18, 0);
            write_word('h04, PRESENT & ~32'h1);
            write_word('h04, PRESENT);
            idle_clock();
            assert(!irq)
                else begin
                    $fatal(1, "ENABLE rewrite released in-service source");
                end
            read_word('h18, 0);
            write_word('h18, 1);
            read_word('h18, 0);
            read_word('h18, 1);
            sources = 0;
            write_word('h18, 1);

            // Back-to-back writes to an uninstalled source's priority keep
            // the bus busy every clock; arbitration still samples a fresh
            // level and notifies one clock later, while the writes continue.
            write_word('h110, 3);
            sources = 2;
            write_word('h110, 4);
            for (int beat = 0; beat < 4; beat++) begin
                assert(irq)
                    else begin
                        $fatal(1, "bus writes held back notification (beat %0d)", beat);
                    end
                write_word('h110, 5 + beat);
            end
            read_word('h18, 2);
            sources = 0;
            write_word('h18, 2);
            write_word('h110, 1);

            // Warm reset returns every priority to 1, including those of sources
            // that are enabled when reset asserts. Source 1 outranks source 0 here.
            for (int source_id = 0; source_id < 32; source_id++) begin
                write_word('h100 + 4 * source_id, source_id == 0 ? 2 : 15 - source_id % 13);
            end
            read_word('h04, PRESENT);

            // Reset clears registered notification even with a held source.
            sources = 1;
            idle_clock();
            assert(irq)
                else begin
                    $fatal(1, "held source missing before reset");
                end
            irq_controller_tb.arbitration.bus.n_rst = 0;
            irq_controller_tb.arbitration.bus.valid = 0;
            #1;
            assert(!irq)
                else begin
                    $fatal(1, "asynchronous reset IRQ");
                end
            @(negedge clk);
            irq_controller_tb.arbitration.bus.n_rst = 1;
            read_word('h04, 0);
            for (int source_id = 0; source_id < 32; source_id++) begin
                read_word('h100 + 4 * source_id, 1);
            end
            // Equal reset priorities give source 0 the claim over source 1.
            sources = 3;
            write_word('h04, 3);
            idle_clock();
            read_word('h18, 1);
            sources = 0;
            write_word('h18, 1);
            $display("PASS: registered arbitration, stale claims, masks, priorities, completion and nesting");
            done[4] = 1'b1;
        end

        initial begin
            #20000;
            if (!done[4]) begin
                $fatal(1, "IRQ controller arbitration timeout");
            end
        end
