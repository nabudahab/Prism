// Idle AHB channels check each fence's order: fence_rdy falls in the cycle the
// request rises, then the clean, then FENCE.I's invalidation, then one
// fence_rdy cycle. Back-to-back FENCE and FENCE.I, in every order of the two,
// each start their own maintenance. Without a fence, during and after reset and
// after the last fence, fence_rdy is high and the adapter requests no clean or
// invalidation. A final FENCE.I raises halted once its invalidation starts:
// invalidate holds until invalidate_done and the fence still completes.
// Halt arrives after clean_done because halt's priority over clean
// (dcache_if.vh) leaves a fence that is still cleaning in CLEAN.
// Run: make sim source/core_tiles/hazard3/core.toml BENCH=cache_adapter_tb

        // Bit n is 1 when fence n is FENCE.I. The sequence holds all four
        // orders of two consecutive fences: FENCE, FENCE, FENCE.I, FENCE.I, FENCE.
        localparam int FENCES = 5;
        localparam bit [FENCES-1:0] INSTRUCTION_FENCES = 5'b01100;

        logic done = 1'b0;
        logic clk = 1'b0;
        logic n_rst = 1'b0;
        logic fence_i_vld = 1'b0;
        logic fence_d_vld = 1'b0;
        logic fence_rdy;
        logic halted = 1'b0;
        ahb5_pkg::ahb_request_t request;
        cache_fabric_if memory();
        coherent_bus_if coherent();
        assign coherent.shared = 1'b0;
        assign coherent.upgrade_wait = 1'b0;
        assign coherent.lock_wait = 1'b0;
        assign coherent.snoop_command = coherence_pkg::SNOOP_NONE;
        assign coherent.snoop_address = '0;

        always #5 clk = !clk;
        assign request = '0;
        assign maintenance.memory.instruction_wait = 1'b0;
        assign maintenance.memory.instruction_error = 1'b0;
        assign maintenance.memory.instruction_data = 64'b0;
        assign maintenance.memory.data_wait = 1'b0;
        assign maintenance.memory.data_error = 1'b0;
        assign maintenance.memory.data_read_data = 64'b0;

        cache_adapter dut (
            .clk(clk), .n_rst(n_rst), .instruction(request), .data(request),
            .instruction_response(), .data_response(), .fence_i_vld(fence_i_vld),
            .fence_d_vld(fence_d_vld), .fence_rdy(fence_rdy),
            .halted(halted), .flushed(), .cache_bus(memory), .coherent(coherent)
        );

        task automatic tick;
            @(negedge clk);
            #1;
        endtask

        // Without a fence request, the adapter requests no maintenance and
        // leaves fence_rdy high.
        task automatic check_idle(input string phase);
            repeat (8) begin
                assert (!maintenance.dut.access.clean && !maintenance.dut.fetch.invalidate)
                else begin
                    $fatal(1, "Maintenance without a fence %s", phase);
                end
                assert (fence_rdy)
                else begin
                    $fatal(1, "fence_rdy is low without a request %s", phase);
                end
                tick();
            end
        endtask

        // Hold one request through the edge that completes it, as the CPU does,
        // and return in the next cycle with it still high. A call that follows
        // at once replaces the request, back to back with this fence.
        // raise_halt raises halted when the invalidation starts.
        task automatic run_fence(input bit instruction_fence, input bit raise_halt = 1'b0);
            bit cleaned;
            bit invalidating;
            bit invalidated;
            cleaned = 1'b0;
            invalidating = 1'b0;
            invalidated = 1'b0;
            fence_i_vld = instruction_fence;
            fence_d_vld = !instruction_fence;
            // The next rising edge is four time units away.
            #1;
            assert (!fence_rdy)
            else begin
                $fatal(1, "fence_rdy is high in a request's first cycle");
            end
            for (int edges = 0; !fence_rdy; edges++) begin
                assert (edges < 16)
                else begin
                    $fatal(1, "Fence stalled before fence_rdy");
                end
                if (maintenance.dut.access.clean && maintenance.dut.access.clean_done) begin
                    cleaned = 1'b1;
                end
                if (maintenance.dut.fetch.invalidate) begin
                    assert (instruction_fence)
                    else begin
                        $fatal(1, "FENCE must preserve instructions");
                    end
                    assert (cleaned && !maintenance.dut.access.clean)
                    else begin
                        $fatal(1, "FENCE.I invalidated instructions before its clean finished");
                    end
                    invalidating = 1'b1;
                    if (raise_halt) begin
                        halted = 1'b1;
                    end
                end
                if (maintenance.dut.fetch.invalidate && maintenance.dut.fetch.invalidate_done) begin
                    invalidated = 1'b1;
                end
                assert (!invalidating || invalidated || maintenance.dut.fetch.invalidate)
                else begin
                    $fatal(1, "Invalidate dropped before invalidate_done");
                end
                tick();
            end
            assert (cleaned)
            else begin
                $fatal(1, "Fence completed before its clean finished");
            end
            assert (!instruction_fence || invalidated)
            else begin
                $fatal(1, "FENCE.I completed before its invalidation finished");
            end
            assert (!maintenance.dut.access.clean && !maintenance.dut.fetch.invalidate)
            else begin
                $fatal(1, "Maintenance requests must release before completion");
            end
            tick();
            assert (!fence_rdy)
            else begin
                $fatal(1, "fence_rdy outlasted its completion edge");
            end
        endtask

        // Withdraw a completed request; fence_rdy rises in the same cycle.
        task automatic drop_request;
            fence_i_vld = 1'b0;
            fence_d_vld = 1'b0;
            #1;
            assert (fence_rdy)
            else begin
                $fatal(1, "fence_rdy stayed low after the request fell");
            end
        endtask

        initial begin
            tick(); // Outputs settle and reset meets a clock edge.
            check_idle("during reset");
            n_rst = 1'b1;
            check_idle("after reset");
            for (int fence = 0; fence < FENCES; fence++) begin
                run_fence(INSTRUCTION_FENCES[fence]);
            end
            drop_request();
            check_idle("after the last fence");

            // icache_if.vh requires invalidate to hold until invalidate_done;
            // halt is the data cache's terminal request and does not end that
            // handshake.
            run_fence(1'b1, 1'b1);
            drop_request();

            done = 1'b1;
        end

        initial begin
            repeat (1000) begin
                tick();
            end
            if (!done) begin
                $fatal(1, "Maintenance timeout");
            end
        end
