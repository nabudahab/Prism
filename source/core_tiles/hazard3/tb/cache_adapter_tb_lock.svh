// The data port locks the line of each exclusive through the uncached
// transport's bus lock, with HOLD_CYCLES = 8. Exclusives reach the fabric only
// while the bus grants the lock, and the bus lock holds the exclusive's line.
// An SC within the hold after its LR runs under the LR's bus lock, which
// stays high from the LR through the SC's write. Without an SC the hold
// expires; FENCE and an ordinary load to another line each end it, and that
// load reaches the fabric after the hart's lock has dropped. The bus holding
// lock_wait high keeps a granted LR off the fabric until it falls.
// The fabric completes every data beat at once.
// Run: make sim source/core_tiles/hazard3/core.toml BENCH=cache_adapter_tb

        localparam int HOLD_CYCLES = 8;
        logic done = 1'b0;
        logic clk = 1'b0;
        logic n_rst = 1'b0;
        ahb_request_t data = '0;
        ahb_response_t data_response;
        logic fence_d_vld = 1'b0;
        logic fence_rdy;
        logic bus_lock_wait = 1'b0; // the bus keeps the line lock waiting
        logic bus_locked_before = 1'b0; // coherent.lock on the previous edge
        int bus_locks = 0; // coherent.lock rising edges
        cache_fabric_if memory();
        coherent_bus_if coherent();
        assign coherent.shared = 1'b0;
        assign coherent.upgrade_wait = 1'b0;
        assign coherent.lock_wait = bus_lock_wait;
        assign coherent.snoop_command = coherence_pkg::SNOOP_NONE;
        assign coherent.snoop_address = '0;
        assign memory.instruction_wait = 1'b1;
        assign memory.instruction_error = 1'b0;
        assign memory.instruction_data = '0;
        assign memory.data_wait = 1'b0;
        assign memory.data_error = 1'b0;
        assign memory.data_read_data = 64'h8877665544332211;
        always #5 clk = !clk;

        cache_adapter #(.HOLD_CYCLES(HOLD_CYCLES)) dut (
            .clk(clk), .n_rst(n_rst), .instruction('0), .data(data),
            .instruction_response(), .data_response(data_response),
            .fence_i_vld(1'b0), .fence_d_vld(fence_d_vld), .fence_rdy(fence_rdy),
            .halted(1'b0), .flushed(), .cache_bus(memory), .coherent(coherent)
        );

        always @(posedge clk) begin
            if (n_rst) begin
                if ((lock.memory.data_read || lock.memory.data_write) && lock.dut.data_port.command.hexcl) begin
                    assert (lock.coherent.lock && !bus_lock_wait &&
                            lock.coherent.lock_address[31:coherence_pkg::LINE_OFFSET_W] ==
                            lock.memory.data_address[31:coherence_pkg::LINE_OFFSET_W])
                    else begin
                        $fatal(1, "Exclusive %x reached the fabric outside its granted bus lock", lock.memory.data_address);
                    end
                end
                if (lock.memory.data_read && !lock.dut.data_port.command.hexcl) begin
                    assert (!lock.dut.access.lock)
                    else begin
                        $fatal(1, "Ordinary load %x reached the fabric under the hart's lock", lock.memory.data_address);
                    end
                end
                if (lock.coherent.lock && !bus_locked_before) begin
                    bus_locks++;
                end
                bus_locked_before <= lock.coherent.lock;
            end
        end

        // One transfer; returns with its HEXOKAY checked.
        task automatic transfer(input logic [31:0] address, input bit write, input bit exclusive_access,
                                input bit expected);
            @(negedge clk);
            data = '0;
            data.haddr = address;
            data.hsize = 2;
            data.htrans = 2'b10;
            data.hwrite = write;
            data.hexcl = exclusive_access;
            data.hprot[1] = 1'b1;
            @(posedge clk);
            assert (data_response.hready)
            else begin
                $fatal(1, "Address %x offered while a transfer waits", address);
            end
            @(negedge clk);
            data.htrans = 2'b00;
            data.hwdata = 32'h5a5a5a5a;
            do begin
                @(posedge clk);
            end while (!data_response.hready);
            assert (!data_response.hresp && data_response.hexokay == expected)
            else begin
                $fatal(1, "Transfer %x HEXOKAY=%0d", address, data_response.hexokay);
            end
            @(negedge clk);
            data = '0;
        endtask

        // Wait for the bus lock to fall, within limit cycles.
        task automatic expect_unlocked(input int limit, input string reason);
            for (int cycles = 0; lock.coherent.lock; cycles++) begin
                assert (cycles < limit)
                else begin
                    $fatal(1, "Bus lock held after %s", reason);
                end
                @(negedge clk);
            end
        endtask

        initial begin
            int locks_before;
            repeat (2) begin
                @(negedge clk);
            end

            n_rst = 1'b1;
            // LR then SC within the hold: one bus lock through the SC's write.
            locks_before = bus_locks;
            transfer(memory_map_pkg::RAM_BASE + 32'h100, 0, 1, 1);
            repeat (2) begin
                @(negedge clk);
            end

            assert (lock.coherent.lock)
            else begin
                $fatal(1, "LR bus lock not held for its SC");
            end
            transfer(memory_map_pkg::RAM_BASE + 32'h100, 1, 1, 1);
            expect_unlocked(4, "the SC");
            assert (bus_locks == locks_before + 1)
            else begin
                $fatal(1, "LR and SC within the hold took %0d bus locks", bus_locks - locks_before);
            end

            // The hold expires without an SC.
            transfer(memory_map_pkg::RAM_BASE + 32'h110, 0, 1, 1);
            expect_unlocked(HOLD_CYCLES + 4, "the hold");

            // FENCE ends the hold at once.
            transfer(memory_map_pkg::RAM_BASE + 32'h120, 0, 1, 1);
            fence_d_vld = 1'b1;
            @(negedge clk);
            expect_unlocked(3, "FENCE");
            while (!fence_rdy) begin
                @(negedge clk);
            end
            @(posedge clk);
            @(negedge clk);
            fence_d_vld = 1'b0;

            // An ordinary load to another line ends the hold and runs unlocked.
            transfer(memory_map_pkg::RAM_BASE + 32'h130, 0, 1, 1);
            transfer(memory_map_pkg::RAM_BASE + 32'h200, 0, 0, 0);
            expect_unlocked(2, "an ordinary load");

            // The bus keeps the LR's lock waiting; the LR waits off the fabric.
            bus_lock_wait = 1'b1;
            fork
                transfer(memory_map_pkg::RAM_BASE + 32'h140, 0, 1, 1);
                begin
                    // The LR's address phase is accepted on this posedge.
                    @(negedge clk);
                    @(posedge clk);
                    repeat (12) begin
                        @(negedge clk);
                        assert (!lock.memory.data_read && !data_response.hready)
                        else begin
                            $fatal(1, "LR ran before the bus granted its lock");
                        end
                    end
                    bus_lock_wait = 1'b0;
                end

            join
            expect_unlocked(HOLD_CYCLES + 4, "the waiting LR's hold");
            done = 1'b1;
        end

        initial begin
            repeat (1000) begin
                @(posedge clk);
            end
            if (!done) begin
                $fatal(1, "Lock timeout");
            end
        end
