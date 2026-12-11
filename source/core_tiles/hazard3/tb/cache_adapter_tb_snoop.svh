// The uncached transport reports the bus's snoops to the data port, which
// clears the LR reservation of the snooped coherence line. Each trial runs an
// LR, one bus snoop and then the SC: SNOOP_INVALIDATE and SNOOP_READ of the
// reserved line fail the SC without a fabric write, and a snoop of the next
// line leaves the SC to succeed. A snoop while the SC waits for the bus lock
// fails it without a fabric write and drops the lock.
// The fabric completes every data beat at once.
// Run: make sim source/core_tiles/hazard3/core.toml BENCH=cache_adapter_tb

        logic done = 1'b0;
        logic clk = 1'b0;
        logic n_rst = 1'b0;
        ahb_request_t data = '0;
        ahb_response_t data_response;
        int writes = 0;
        logic bus_lock_wait = 1'b0; // the bus keeps the line lock waiting
        coherence_pkg::snoop_command_t snoop_command = coherence_pkg::SNOOP_NONE;
        logic [31:0] snoop_address = '0;
        cache_fabric_if memory();
        coherent_bus_if coherent();
        assign coherent.shared = 1'b0;
        assign coherent.upgrade_wait = 1'b0;
        assign coherent.lock_wait = bus_lock_wait;
        assign coherent.snoop_command = snoop_command;
        assign coherent.snoop_address = snoop_address;
        assign memory.instruction_wait = 1'b1;
        assign memory.instruction_error = 1'b0;
        assign memory.instruction_data = '0;
        assign memory.data_wait = 1'b0;
        assign memory.data_error = 1'b0;
        assign memory.data_read_data = 64'h8877665544332211;
        always #5 clk = !clk;

        cache_adapter dut (
            .clk(clk), .n_rst(n_rst), .instruction('0), .data(data),
            .instruction_response(), .data_response(data_response),
            .fence_i_vld(1'b0), .fence_d_vld(1'b0), .fence_rdy(),
            .halted(1'b0), .flushed(), .cache_bus(memory), .coherent(coherent)
        );

        always @(posedge clk) begin
            if (n_rst && snoop.memory.data_write) begin
                writes++;
            end
        end

        // One exclusive transfer; returns with its HEXOKAY checked.
        task automatic exclusive(input logic [31:0] address, input bit write, input bit expected);
            @(negedge clk);
            data = '0;
            data.haddr = address;
            data.hsize = 2;
            data.htrans = 2'b10;
            data.hwrite = write;
            data.hexcl = 1'b1;
            data.hprot[1] = 1'b1;
            @(posedge clk);
            assert (data_response.hready)
            else begin
                $fatal(1, "Exclusive address %x offered while a transfer waits", address);
            end
            @(negedge clk);
            data.htrans = 2'b00;
            data.hwdata = 32'h5a5a5a5a;
            do begin
                @(posedge clk);
            end while (!data_response.hready);
            assert (!data_response.hresp && data_response.hexokay == expected)
            else begin
                $fatal(1, "Exclusive %x write=%0d HEXOKAY=%0d", address, write, data_response.hexokay);
            end
            @(negedge clk);
            data = '0;
        endtask

        // One bus lookup of address's line, as a peer requester's beat makes.
        task automatic lookup(input coherence_pkg::snoop_command_t command, input logic [31:0] address);
            @(negedge clk);
            snoop_command = command;
            snoop_address = address;
            @(negedge clk);
            snoop_command = coherence_pkg::SNOOP_NONE;
            repeat (2) begin
                @(negedge clk);
            end

        endtask

        initial begin
            int writes_before;
            repeat (2) begin
                @(negedge clk);
            end

            n_rst = 1'b1;
            // Trial 0 invalidates the reserved line, trial 1 reads it, and
            // trial 2 invalidates the next line.
            for (int trial = 0; trial < 3; trial++) begin
                logic [31:0] reserved;
                bit kept;
                reserved = memory_map_pkg::RAM_BASE + 32'h40;
                kept = trial == 2;
                exclusive(reserved, 0, 1);
                writes_before = writes;
                lookup(trial == 1 ? coherence_pkg::SNOOP_READ : coherence_pkg::SNOOP_INVALIDATE,
                    kept ? reserved + 32'h10 : reserved + 32'h8);
                exclusive(reserved, 1, kept);
                assert (writes == writes_before + int'(kept))
                else begin
                    $fatal(1, "SC after a snoop trial=%0d wrote %0d beats", trial, writes - writes_before);
                end
            end

            // The bus holds the SC's lock waiting while it snoops the line.
            exclusive(memory_map_pkg::RAM_BASE + 32'h80, 0, 1);
            writes_before = writes;
            bus_lock_wait = 1'b1;
            fork
                exclusive(memory_map_pkg::RAM_BASE + 32'h80, 1, 0);
                begin
                    wait (snoop.coherent.lock);
                    lookup(coherence_pkg::SNOOP_INVALIDATE, memory_map_pkg::RAM_BASE + 32'h84);
                end

            join
            @(negedge clk);
            assert (writes == writes_before && !snoop.dut.access.lock && !snoop.coherent.lock)
            else begin
                $fatal(1, "SC snooped while its lock waited wrote data or kept the lock");
            end
            bus_lock_wait = 1'b0;
            done = 1'b1;
        end

        initial begin
            repeat (1000) begin
                @(posedge clk);
            end
            if (!done) begin
                $fatal(1, "Snoop timeout");
            end
        end
