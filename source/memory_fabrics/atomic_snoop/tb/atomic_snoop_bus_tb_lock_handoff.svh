// Two tile stubs and one master share one line. Tile 0 locks it, holds the
// lock four cycles, drops it for one cycle and locks it again. Tile 1 fetches
// on every cycle, so its round-robin turns fall on fetches while tile 0 holds
// the line. A waiter then asks for the line and must be served within
// HANDOFF_BOUND cycles while tile 0 keeps relocking. Every cycle checks that
// at most one lock is held and that a waiter's data beat never completes
// under tile 0's lock. Memory completes every other cycle.
// handoff % 3 selects the waiter: 0 tile 1's lock, 1 tile 1's nonallocating
// read, 2 the master's read. The low bit of handoff / 3 selects
// REGISTERED_RESPONSE and the high bit selects REGISTERED_REQUEST.
// Run: make sim source/memory_fabrics/atomic_snoop/fabric.toml BENCH=atomic_snoop_bus_tb

        import coherence_pkg::*;
        localparam int WAITER = handoff % 3;
        localparam bit RESPONSE_STAGE = 1'(handoff / 3);
        localparam bit REQUEST_STAGE = 1'(handoff / 6);
        localparam int HANDOFF_BOUND = 64; // cycles; allows several four-cycle lock holds and staged beats
        localparam logic [31:0] LINE = memory_map_pkg::RAM_BASE + 32'h40; // separate from the fetch beat
        logic clk = 1'b0;
        logic n_rst = 1'b0;
        logic holder_lock = 1'b0;
        logic waiter_lock = 1'b0;
        logic waiter_read = 1'b0;
        logic master_read = 1'b0;
        logic memory_complete = 1'b0;
        bit done = 1'b0;
        cache_fabric_if cache_bus[2]();
        coherent_bus_if coherent[2]();
        mmio_if masters[1]();
        memory_port_if ramif();
        assign lock_handoff_done[handoff] = done;
        always #5 begin
            clk = !clk;
        end
        atomic_snoop_bus #(.NUM_TILES(2), .NUM_MASTERS(1), .REGISTERED_REQUEST(REQUEST_STAGE),
            .REGISTERED_RESPONSE(RESPONSE_STAGE)) dut(
            clk, n_rst, cache_bus, coherent, masters, ramif);

        always_ff @(posedge clk or negedge n_rst) begin
            if (!n_rst) begin
                memory_complete <= 1'b0;
            end
            else begin
                memory_complete <= ramif.valid && !memory_complete;
            end
        end
        assign ramif.complete = memory_complete;
        assign ramif.error = 1'b0;
        assign ramif.read_data = '0;

        assign masters[0].clk = clk;
        assign masters[0].n_rst = n_rst;
        assign masters[0].valid = master_read;
        assign masters[0].write = 1'b0;
        assign masters[0].address = LINE;
        assign masters[0].write_data = '0;
        assign masters[0].byte_enable = '1;

        for (genvar tile = 0; tile < 2; tile++) begin : stubs
            assign cache_bus[tile].instruction_read = n_rst && tile == 1;
            assign cache_bus[tile].instruction_address = memory_map_pkg::RAM_BASE;
            assign cache_bus[tile].data_read = tile == 1 && waiter_read;
            assign cache_bus[tile].data_write = 1'b0;
            assign cache_bus[tile].data_address = LINE;
            assign cache_bus[tile].data_write_data = '0;
            assign cache_bus[tile].data_mask = '1;
            assign coherent[tile].request = COHERENT_NONE;
            assign coherent[tile].snoop_response = SNOOP_MISS;
            assign coherent[tile].snoop_line = '0;
            assign coherent[tile].lock = tile == 0 ? holder_lock : waiter_lock;
            assign coherent[tile].lock_address = LINE;
        end

        // Mutual exclusion holds on every edge, including through the hand-off.
        always @(posedge clk) begin
            if (n_rst) begin
                assert (!(lock_handoff[handoff].dut.lock_held[0] && lock_handoff[handoff].dut.lock_held[1]))
                else begin
                    $fatal(1, "lock_handoff waiter=%0d request_stage=%0d response_stage=%0d: two locks held on one line", WAITER, REQUEST_STAGE, RESPONSE_STAGE);
                end

                assert (!lock_handoff[handoff].dut.lock_held[0] ||
                    (cache_bus[1].data_wait && !masters[0].ready))
                else begin
                    $fatal(1, "lock_handoff waiter=%0d request_stage=%0d response_stage=%0d: data beat completes under a held lock",
                        WAITER, REQUEST_STAGE, RESPONSE_STAGE);
                end
            end
        end

        // Tile 0 relocks after one low cycle until the waiter is served.
        initial begin
            wait (n_rst);
            while (!done) begin
                @(negedge clk);
                holder_lock = 1'b1;
                do begin
                    @(negedge clk);
                end while (coherent[0].lock_wait);
                repeat (4) begin
                    @(negedge clk);
                end
                holder_lock = 1'b0;
            end
        end

        initial begin
            int waited;
            logic served;
            repeat (3) begin
                @(negedge clk);
            end
            n_rst = 1'b1;
            wait (lock_handoff[handoff].dut.lock_held[0]);
            @(negedge clk);
            waiter_lock = WAITER == 0;
            waiter_read = WAITER == 1;
            master_read = WAITER == 2;
            waited = 0;
            served = 1'b0;
            // A wait signal sampled low between edges completes on the next
            // rising edge, so the requests drop before the edge after it.
            while (!served) begin
                @(negedge clk);
                #1;
                case (WAITER)
                    0: begin
                        served = !coherent[1].lock_wait;
                    end

                    1: begin
                        served = !cache_bus[1].data_wait;
                    end

                    default: begin
                        served = masters[0].ready;
                    end
                endcase
                waited++;
                assert (waited <= HANDOFF_BOUND)
                else begin
                    $fatal(1, "lock_handoff waiter=%0d request_stage=%0d response_stage=%0d: not served within %0d cycles",
                        WAITER, REQUEST_STAGE, RESPONSE_STAGE, HANDOFF_BOUND);
                end
            end
            @(posedge clk);
            @(negedge clk);
            waiter_lock = 1'b0;
            waiter_read = 1'b0;
            master_read = 1'b0;
            $display("PASS lock_handoff waiter=%0d request_stage=%0d response_stage=%0d cycles=%0d", WAITER, REQUEST_STAGE, RESPONSE_STAGE, waited);
            done = 1'b1;
        end
