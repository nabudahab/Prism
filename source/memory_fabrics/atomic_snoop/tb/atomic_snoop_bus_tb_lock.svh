// Two scripted tiles take line locks and run line reads on a bus whose RAM
// completes each beat on its second edge. The first two reads each follow a
// lock grant directly. Every peer answers SNOOP_PENDING for three lookup edges.
// Checks that a lock grant runs no memory beat; that the memory port stays idle
// while any peer lookup is pending and holds each beat stable until completion;
// that a read after a grant returns RAM data for a missing line and the dirty
// peer's line, written to memory and never read from it, for a MODIFIED line;
// and that another tile's read of the locked line starts only after the lock
// falls. A dirty peer may still write back both beats of the locked line.
// Trial key: bit 0 CLEAN_LINE_SOURCE, bit 1 REGISTERED_REQUEST,
// bit 2 REGISTERED_RESPONSE.
// Run: make sim source/memory_fabrics/atomic_snoop/fabric.toml BENCH=atomic_snoop_bus_tb

        import coherence_pkg::*;
        import memory_bus_pkg::*;
        import atomic_snoop_uarch_pkg::*;
        localparam clean_line_source_t SOURCE = clean_line_source_t'(variant % 2);
        localparam bit REQUEST_STAGE = 1'((variant / 2) % 2);
        localparam bit RESPONSE_STAGE = 1'(variant / 4);
        localparam logic [31:0] LOCKED_LINE = memory_map_pkg::RAM_BASE + 32'h340;
        localparam logic [31:0] OTHER_LINE = memory_map_pkg::RAM_BASE + 32'h780;
        localparam int PENDING_CYCLES = 3; // lookup edges before a peer answers
        localparam int BEAT_TIMEOUT = 40; // includes pending snoops and both optional bus stages
        logic clk = 1'b0;
        logic n_rst = 1'b0;
        bit done = 1'b0;
        assign lock_done[variant] = done;
        always #5 begin
            clk = !clk;
        end

        cache_fabric_if cache_bus[2]();
        coherent_bus_if coherent[2]();
        mmio_if masters[1]();
        memory_port_if ramif();
        atomic_snoop_bus #(.NUM_TILES(2), .NUM_MASTERS(0), .CLEAN_LINE_SOURCE(SOURCE),
            .REGISTERED_REQUEST(REQUEST_STAGE), .REGISTERED_RESPONSE(RESPONSE_STAGE))
            dut(clk, n_rst, cache_bus, coherent, masters, ramif);
        assign lock_trials[variant].masters[0].clk = clk;
        assign lock_trials[variant].masters[0].n_rst = n_rst;
        assign lock_trials[variant].masters[0].valid = 1'b0;
        assign lock_trials[variant].masters[0].write = 1'b0;
        assign lock_trials[variant].masters[0].address = '0;
        assign lock_trials[variant].masters[0].write_data = '0;
        assign lock_trials[variant].masters[0].byte_enable = '0;

        // Scripted tile requests and peer state. Tasks change them on falling
        // edges; the tile ports copy them 1 ns later.
        coherent_request_t [1:0] request;
        logic [1:0] data_read;
        logic [1:0] data_write;
        beat_t [1:0] data_write_data;
        logic [1:0][31:0] data_address;
        logic [1:0] lock;
        logic [1:0][31:0] lock_address;
        snoop_response_t [1:0] holder; // answer after PENDING_CYCLES lookup edges
        beat_t [1:0][LINE_BEATS-1:0] holder_line;
        logic [1:0] data_wait;
        beat_t [1:0] data_read_data;
        logic [1:0] lock_wait;
        snoop_command_t [1:0] snoop_command;
        snoop_response_t [1:0] snoop_response;

        for (genvar tile = 0; tile < 2; tile++) begin : tiles
            int lookup_edges; // edges the bus has held the current lookup
            assign lock_trials[variant].cache_bus[tile].instruction_read = 1'b0;
            assign lock_trials[variant].cache_bus[tile].instruction_address = '0;
            assign lock_trials[variant].cache_bus[tile].data_mask = '1;
            // Drive the ports from a timed process, as the environments case
            // does: under Verilator a continuous assignment from these
            // task-written variables does not reach the bus's interface ports.
            always @(negedge clk) begin
                #1;
                lock_trials[variant].cache_bus[tile].data_read = data_read[tile];
                lock_trials[variant].cache_bus[tile].data_write = data_write[tile];
                lock_trials[variant].cache_bus[tile].data_write_data = data_write_data[tile];
                lock_trials[variant].cache_bus[tile].data_address = data_address[tile];
                lock_trials[variant].coherent[tile].request = request[tile];
                lock_trials[variant].coherent[tile].lock = lock[tile];
                lock_trials[variant].coherent[tile].lock_address = lock_address[tile];
                lock_trials[variant].coherent[tile].snoop_line = holder_line[tile];
                lock_trials[variant].coherent[tile].snoop_response = snoop_response[tile];
            end
            assign data_wait[tile] = lock_trials[variant].cache_bus[tile].data_wait;
            assign data_read_data[tile] = lock_trials[variant].cache_bus[tile].data_read_data;
            assign lock_wait[tile] = lock_trials[variant].coherent[tile].lock_wait;
            assign snoop_command[tile] = lock_trials[variant].coherent[tile].snoop_command;

            // Peers answer from registers, as coherent_bus_if.vh requires, and
            // reach the bus with the next falling-edge copy.
            always_ff @(posedge clk or negedge n_rst) begin
                if (!n_rst) begin
                    lookup_edges <= 0;
                    snoop_response[tile] <= SNOOP_PENDING;
                end
                else if (!(snoop_command[tile] inside {SNOOP_READ, SNOOP_INVALIDATE})) begin
                    lookup_edges <= 0;
                    snoop_response[tile] <= SNOOP_PENDING;
                end
                else begin
                    lookup_edges <= lookup_edges + 1;
                    snoop_response[tile] <= lookup_edges + 1 >= PENDING_CYCLES ? holder[tile] : SNOOP_PENDING;
                end
            end
        end

        beat_t memory[logic [31:3]];
        int memory_reads = 0;
        int memory_writes = 0;
        logic memory_waited = 1'b0; // the presented beat waited one edge
        logic held_valid = 1'b0; // a beat was presented without completing on the last edge
        memory_operation_t held_operation;
        logic [31:0] held_address;
        beat_t held_write_data;

        function automatic beat_t memory_at(input logic [31:0] address);
            if (memory.exists(address[31:3])) begin
                return memory[address[31:3]];
            end
            return {address ^ 32'h0123_4567, address ^ 32'h89ab_cdef};
        endfunction

        assign lock_trials[variant].ramif.complete = lock_trials[variant].ramif.valid && memory_waited;
        assign lock_trials[variant].ramif.error = 1'b0;
        always_comb begin
            lock_trials[variant].ramif.read_data = memory_at(lock_trials[variant].ramif.address);
        end

        always @(posedge clk) begin
            if (n_rst) begin
                for (int tile = 0; tile < 2; tile++) begin
                    if (lock_trials[variant].ramif.valid && snoop_command[tile] inside {SNOOP_READ, SNOOP_INVALIDATE} &&
                            snoop_response[tile] == SNOOP_PENDING) begin
                        $fatal(1, "lock variant=%0d: memory %s at %08x while tile %0d's lookup is pending",
                            variant, lock_trials[variant].ramif.operation.name(), lock_trials[variant].ramif.address, tile);
                    end
                end
                if (held_valid) begin
                    assert (lock_trials[variant].ramif.valid && lock_trials[variant].ramif.operation == held_operation && lock_trials[variant].ramif.address == held_address &&
                            (held_operation != MEMORY_WRITE || lock_trials[variant].ramif.write_data == held_write_data))
                    else begin
                        $fatal(1, "lock variant=%0d: memory beat changed before completion", variant);
                    end
                end
                if (lock_trials[variant].ramif.valid && lock_trials[variant].ramif.complete) begin
                    if (lock_trials[variant].ramif.operation == MEMORY_WRITE) begin
                        memory[lock_trials[variant].ramif.address[31:3]] = lock_trials[variant].ramif.write_data;
                        memory_writes++;
                    end
                    else begin
                        memory_reads++;
                    end
                end
            end
            memory_waited <= n_rst && lock_trials[variant].ramif.valid && !lock_trials[variant].ramif.complete;
            held_valid <= n_rst && lock_trials[variant].ramif.valid && !lock_trials[variant].ramif.complete;
            held_operation <= lock_trials[variant].ramif.operation;
            held_address <= lock_trials[variant].ramif.address;
            held_write_data <= lock_trials[variant].ramif.write_data;
        end

        task automatic check(input bit condition, input string message);
            if (!condition) begin
                $fatal(1, "lock variant=%0d source=%0d request_stage=%0d response_stage=%0d: %s",
                    variant, SOURCE, REQUEST_STAGE, RESPONSE_STAGE, message);
            end
        endtask

        task automatic take_lock(input int tile, input logic [31:0] line);
            int edges;
            int reads_before;
            int writes_before;
            reads_before = memory_reads;
            writes_before = memory_writes;
            @(negedge clk);
            lock[tile] = 1'b1;
            lock_address[tile] = line + 32'h4;
            edges = 0;
            #3;
            while (lock_wait[tile]) begin
                @(negedge clk);
                #3;
                edges++;
                check(edges <= 8, $sformatf("tile %0d lock not granted", tile));
            end
            check(memory_reads == reads_before && memory_writes == writes_before,
                $sformatf("tile %0d lock grant ran a memory beat", tile));
        endtask

        task automatic drop_lock(input int tile);
            @(negedge clk);
            lock[tile] = 1'b0;
        endtask

        // Present one line read, low beat then high, and return both beats.
        task automatic read_line(input int tile, input coherent_request_t operation,
            input logic [31:0] line, output beat_t [LINE_BEATS-1:0] line_data);
            int edges;
            @(negedge clk);
            request[tile] = operation;
            data_read[tile] = 1'b1;
            data_address[tile] = line;
            for (int beat = 0; beat < LINE_BEATS; beat++) begin
                edges = 0;
                #3;
                while (data_wait[tile]) begin
                    @(negedge clk);
                    #3;
                    edges++;
                    check(edges <= BEAT_TIMEOUT, $sformatf("tile %0d read of %08x beat %0d stalled", tile, line, beat));
                end
                line_data[beat] = data_read_data[tile];
                @(negedge clk);
                data_address[tile] = line | 32'h8;
            end
            request[tile] = COHERENT_NONE;
            data_read[tile] = 1'b0;
            data_address[tile] = '0;
        endtask

        // Present one line write-back, low beat then high.
        task automatic write_back_line(input int tile, input logic [31:0] line,
            input beat_t [LINE_BEATS-1:0] line_data);
            int edges;
            @(negedge clk);
            request[tile] = COHERENT_WRITEBACK;
            data_write[tile] = 1'b1;
            data_address[tile] = line;
            data_write_data[tile] = line_data[0];
            for (int beat = 0; beat < LINE_BEATS; beat++) begin
                edges = 0;
                #3;
                while (data_wait[tile]) begin
                    @(negedge clk);
                    #3;
                    edges++;
                    check(edges <= BEAT_TIMEOUT,
                        $sformatf("tile %0d write-back of %08x beat %0d stalled", tile, line, beat));
                end
                @(negedge clk);
                data_address[tile] = line | 32'h8;
                data_write_data[tile] = line_data[1];
            end
            request[tile] = COHERENT_NONE;
            data_write[tile] = 1'b0;
            data_address[tile] = '0;
            data_write_data[tile] = '0;
        endtask

        initial begin
            beat_t [LINE_BEATS-1:0] dirty_line;
            beat_t [LINE_BEATS-1:0] returned;
            int reads_before;
            int writes_before;
            int edges;
            dirty_line[0] = 64'hd1d1_0000_0000_0340;
            dirty_line[1] = 64'hd1d1_0000_0000_0348;
            for (int tile = 0; tile < 2; tile++) begin
                request[tile] = COHERENT_NONE;
                data_read[tile] = 1'b0;
                data_write[tile] = 1'b0;
                data_write_data[tile] = '0;
                data_address[tile] = '0;
                lock[tile] = 1'b0;
                lock_address[tile] = '0;
                holder[tile] = SNOOP_MISS;
                holder_line[tile] = '0;
            end
            repeat (3) begin
                @(negedge clk);
            end
            n_rst = 1'b1;

            // Tile 1 reads another line first after tile 0's grant; tile 0
            // misses after its pending cycles, so memory supplies the line.
            take_lock(0, LOCKED_LINE);
            reads_before = memory_reads;
            writes_before = memory_writes;
            read_line(1, COHERENT_READ, OTHER_LINE, returned);
            check(returned[0] == memory_at(OTHER_LINE) && returned[1] == memory_at(OTHER_LINE | 32'h8),
                "read after a lock grant returned other than memory data");
            check(memory_reads == reads_before + 2 && memory_writes == writes_before,
                "read after a lock grant ran other than two memory reads");
            drop_lock(0);

            // The holder's own exclusive read of its locked line is the first
            // transaction after a second grant; tile 1 holds the line MODIFIED.
            take_lock(0, LOCKED_LINE);
            holder[1] = SNOOP_DIRTY;
            holder_line[1] = dirty_line;
            reads_before = memory_reads;
            writes_before = memory_writes;
            read_line(0, COHERENT_READ_EXCLUSIVE, LOCKED_LINE, returned);
            check(returned == dirty_line, "locked read returned other than the MODIFIED peer's line");
            check(memory_reads == reads_before && memory_writes == writes_before + 2,
                "locked read of a MODIFIED line read memory or skipped its write");
            check(memory_at(LOCKED_LINE) == dirty_line[0] && memory_at(LOCKED_LINE | 32'h8) == dirty_line[1],
                "memory lacks the MODIFIED line after the locked read");
            holder[1] = SNOOP_MISS;
            holder_line[1] = '0;

            // Another tile's read of the locked line waits for the lock to
            // fall, then runs; tile 1 holds its request throughout.
            holder[0] = SNOOP_CLEAN;
            holder_line[0] = dirty_line;
            reads_before = memory_reads;
            writes_before = memory_writes;
            fork
                read_line(1, COHERENT_READ, LOCKED_LINE, returned);
                begin
                    @(negedge clk);
                    for (edges = 0; edges < 8; edges++) begin
                        @(negedge clk);
                        #3;
                        check(data_wait[1] && snoop_command[0] == SNOOP_NONE && !lock_trials[variant].ramif.valid,
                            "read of a locked line started while the lock held");
                    end
                    drop_lock(0);
                end
            join
            check(returned == dirty_line, "read after the lock fell returned stale data");
            check(memory_writes == writes_before &&
                memory_reads == reads_before + (SOURCE == FROM_PEER ? 0 : 2),
                "read after the lock fell used the wrong source");

            holder[0] = SNOOP_MISS;
            dirty_line = ~dirty_line;
            holder[1] = SNOOP_DIRTY;
            holder_line[1] = dirty_line;
            // The lock leaves its peer free to write back this modified line.
            take_lock(0, LOCKED_LINE);
            writes_before = memory_writes;
            write_back_line(1, LOCKED_LINE, dirty_line);
            holder[1] = SNOOP_MISS;
            holder_line[1] = '0;
            check(!lock_wait[0], "write-back of the locked line released the lock");
            check(memory_writes == writes_before + 2 && memory_at(LOCKED_LINE) == dirty_line[0] &&
                memory_at(LOCKED_LINE | 32'h8) == dirty_line[1],
                "write-back of the locked line did not reach memory");

            drop_lock(0);
            $display("PASS lock variant=%0d source=%0d request_stage=%0d response_stage=%0d",
                variant, SOURCE, REQUEST_STAGE, RESPONSE_STAGE);
            done = 1'b1;
        end

        initial begin
            #200000;
            if (!done) begin
                $fatal(1, "lock variant=%0d timeout", variant);
            end
        end
