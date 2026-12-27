// Two scripted tiles on a bus whose RAM completes each beat on its second
// edge. Tile 0 writes back a line and, after the low beat completes, holds both
// data enables low with request COHERENT_WRITEBACK for PAUSE_EDGES edges while
// presenting a decoy high-beat payload; tile 1 requests a read of another line
// during that pause. Checks that the bus runs no memory beat and sends tile 0
// no snoop during the pause, that tile 1's read waits until the high beat
// completes, that memory receives the high beat presented with data_write and
// never the decoy, and that tile 1 then reads its line from memory.
// Trial key: bit 0 REGISTERED_REQUEST, bit 1 REGISTERED_RESPONSE.
// Run: make sim source/memory_fabrics/atomic_snoop/fabric.toml BENCH=atomic_snoop_bus_tb

        import coherence_pkg::*;
        import memory_bus_pkg::*;
        import atomic_snoop_uarch_pkg::*;
        localparam clean_line_source_t SOURCE = FROM_MEMORY;
        localparam bit REQUEST_STAGE = 1'(variant % 2);
        localparam bit RESPONSE_STAGE = 1'(variant / 2);
        localparam logic [31:0] LOCKED_LINE = memory_map_pkg::RAM_BASE + 32'h340;
        localparam logic [31:0] OTHER_LINE = memory_map_pkg::RAM_BASE + 32'h780;
        localparam int PENDING_CYCLES = 3; // lookup edges before a peer answers
        localparam int PAUSE_EDGES = 6; // edges the owner holds both enables low between beats
        localparam int BEAT_TIMEOUT = 40; // includes pending snoops and both optional bus stages
        logic clk = 1'b0;
        logic n_rst = 1'b0;
        bit done = 1'b0;
        assign paced_done[variant] = done;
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
        assign paced_beats[variant].masters[0].clk = clk;
        assign paced_beats[variant].masters[0].n_rst = n_rst;
        assign paced_beats[variant].masters[0].valid = 1'b0;
        assign paced_beats[variant].masters[0].write = 1'b0;
        assign paced_beats[variant].masters[0].address = '0;
        assign paced_beats[variant].masters[0].write_data = '0;
        assign paced_beats[variant].masters[0].byte_enable = '0;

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
            assign paced_beats[variant].cache_bus[tile].instruction_read = 1'b0;
            assign paced_beats[variant].cache_bus[tile].instruction_address = '0;
            assign paced_beats[variant].cache_bus[tile].data_mask = '1;
            // Drive the ports from a timed process, as the environments case
            // does: under Verilator a continuous assignment from these
            // task-written variables does not reach the bus's interface ports.
            always @(negedge clk) begin
                #1;
                paced_beats[variant].cache_bus[tile].data_read = data_read[tile];
                paced_beats[variant].cache_bus[tile].data_write = data_write[tile];
                paced_beats[variant].cache_bus[tile].data_write_data = data_write_data[tile];
                paced_beats[variant].cache_bus[tile].data_address = data_address[tile];
                paced_beats[variant].coherent[tile].request = request[tile];
                paced_beats[variant].coherent[tile].lock = lock[tile];
                paced_beats[variant].coherent[tile].lock_address = lock_address[tile];
                paced_beats[variant].coherent[tile].snoop_line = holder_line[tile];
                paced_beats[variant].coherent[tile].snoop_response = snoop_response[tile];
            end
            assign data_wait[tile] = paced_beats[variant].cache_bus[tile].data_wait;
            assign data_read_data[tile] = paced_beats[variant].cache_bus[tile].data_read_data;
            assign lock_wait[tile] = paced_beats[variant].coherent[tile].lock_wait;
            assign snoop_command[tile] = paced_beats[variant].coherent[tile].snoop_command;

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

        assign paced_beats[variant].ramif.complete = paced_beats[variant].ramif.valid && memory_waited;
        assign paced_beats[variant].ramif.error = 1'b0;
        always_comb begin
            paced_beats[variant].ramif.read_data = memory_at(paced_beats[variant].ramif.address);
        end

        always @(posedge clk) begin
            if (n_rst) begin
                for (int tile = 0; tile < 2; tile++) begin
                    if (paced_beats[variant].ramif.valid && snoop_command[tile] inside {SNOOP_READ, SNOOP_INVALIDATE} &&
                            snoop_response[tile] == SNOOP_PENDING) begin
                        $fatal(1, "paced variant=%0d: memory %s at %08x while tile %0d's lookup is pending",
                            variant, paced_beats[variant].ramif.operation.name(), paced_beats[variant].ramif.address, tile);
                    end
                end
                if (held_valid) begin
                    assert (paced_beats[variant].ramif.valid && paced_beats[variant].ramif.operation == held_operation && paced_beats[variant].ramif.address == held_address &&
                            (held_operation != MEMORY_WRITE || paced_beats[variant].ramif.write_data == held_write_data))
                    else begin
                        $fatal(1, "paced variant=%0d: memory beat changed before completion", variant);
                    end
                end
                if (paced_beats[variant].ramif.valid && paced_beats[variant].ramif.complete) begin
                    if (paced_beats[variant].ramif.operation == MEMORY_WRITE) begin
                        memory[paced_beats[variant].ramif.address[31:3]] = paced_beats[variant].ramif.write_data;
                        memory_writes++;
                    end
                    else begin
                        memory_reads++;
                    end
                end
            end
            memory_waited <= n_rst && paced_beats[variant].ramif.valid && !paced_beats[variant].ramif.complete;
            held_valid <= n_rst && paced_beats[variant].ramif.valid && !paced_beats[variant].ramif.complete;
            held_operation <= paced_beats[variant].ramif.operation;
            held_address <= paced_beats[variant].ramif.address;
            held_write_data <= paced_beats[variant].ramif.write_data;
        end

        task automatic check(input bit condition, input string message);
            if (!condition) begin
                $fatal(1, "paced variant=%0d request_stage=%0d response_stage=%0d: %s",
                    variant, REQUEST_STAGE, RESPONSE_STAGE, message);
            end
        endtask

        // Wait from a falling edge until the tile's presented beat completes.
        task automatic await_beat(input int tile, input string label);
            int edges;
            edges = 0;
            #3;
            while (data_wait[tile]) begin
                @(negedge clk);
                #3;
                edges++;
                check(edges <= BEAT_TIMEOUT, $sformatf("tile %0d %s stalled", tile, label));
            end
        endtask

        initial begin
            beat_t [LINE_BEATS-1:0] line_data;
            beat_t [LINE_BEATS-1:0] returned;
            beat_t decoy;
            int writes_before;
            int reads_before;
            bit read_done;
            line_data[0] = 64'hbeef_0000_0000_0340;
            line_data[1] = 64'hbeef_0000_0000_0348;
            decoy = 64'hdead_dead_dead_dead;
            read_done = 1'b0;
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

            writes_before = memory_writes;
            reads_before = memory_reads;
            @(negedge clk);
            request[0] = COHERENT_WRITEBACK;
            data_write[0] = 1'b1;
            data_address[0] = LOCKED_LINE;
            data_write_data[0] = line_data[0];
            await_beat(0, "write-back low beat");
            @(negedge clk);
            data_write[0] = 1'b0;
            data_address[0] = LOCKED_LINE | 32'h8;
            data_write_data[0] = decoy;
            fork
                begin
                    request[1] = COHERENT_READ;
                    data_read[1] = 1'b1;
                    data_address[1] = OTHER_LINE;
                    await_beat(1, "read low beat");
                    returned[0] = data_read_data[1];
                    check(memory_writes == writes_before + 2, "read started before the paced high beat");
                    @(negedge clk);
                    data_address[1] = OTHER_LINE | 32'h8;
                    await_beat(1, "read high beat");
                    returned[1] = data_read_data[1];
                    @(negedge clk);
                    request[1] = COHERENT_NONE;
                    data_read[1] = 1'b0;
                    data_address[1] = '0;
                    read_done = 1'b1;
                end
                begin
                    repeat (PAUSE_EDGES) begin
                        @(negedge clk);
                        #3;
                        check(!paced_beats[variant].ramif.valid, "memory beat ran while the owner paused");
                        check(snoop_command[0] == SNOOP_NONE, "owner snooped between its own beats");
                        check(data_wait[1], "another tile's read completed during the pause");
                    end
                    check(memory_writes == writes_before + 1, "pause ran other than one memory write");
                    data_write[0] = 1'b1;
                    data_write_data[0] = line_data[1];
                    await_beat(0, "write-back high beat");
                    @(negedge clk);
                    request[0] = COHERENT_NONE;
                    data_write[0] = 1'b0;
                    data_address[0] = '0;
                    data_write_data[0] = '0;
                end
            join
            check(read_done, "read after the paced write-back did not finish");
            check(memory_at(LOCKED_LINE) == line_data[0] && memory_at(LOCKED_LINE | 32'h8) == line_data[1],
                "memory lacks the paced write-back line");
            check(returned[0] == memory_at(OTHER_LINE) && returned[1] == memory_at(OTHER_LINE | 32'h8),
                "read after the paced write-back returned other than memory data");
            check(memory_writes == writes_before + 2 && memory_reads == reads_before + 2,
                "paced write-back and read ran other than two writes and two reads");
            $display("PASS paced variant=%0d request_stage=%0d response_stage=%0d",
                variant, REQUEST_STAGE, RESPONSE_STAGE);
            done = 1'b1;
        end

        initial begin
            #200000;
            if (!done) begin
                $fatal(1, "paced variant=%0d timeout", variant);
            end
        end
