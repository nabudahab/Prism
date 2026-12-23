// One nonblocking_data adapter whose hart holds defer_ready high, over a
// memory that answers with address-derived data and waits while paused is
// high. Checks that a missing load, a missing store and a device access leave
// the port with deferred and finish once with completion under their
// access_id; that a hit completes on the port while both the fabric and a
// deferred access wait; that a failed refill gives completion_fault; that a
// locked access holds the port through its hit; and, with three or more sets,
// both answers to the access shown on next_* and that one beyond installed RAM
// waits for the port.
// Run: make sim source/caches/nonblocking_data/component.toml BENCH=nonblocking_data_tb

        typedef struct packed {
            logic id;
            logic fault;
            word_t data;
        } completion_t;

        typedef enum {HIT, FAULT, DEFERRED} answer_t;

        localparam word_t A = memory_map_pkg::RAM_BASE;
        localparam word_t B = A + word_t'(DLINE_BYTES);
        localparam word_t C = A + word_t'(2 * DLINE_BYTES);
        localparam word_t IO = memory_map_pkg::MMIO_BASE;
        localparam word_t STORED = 32'h89ab_cdef;

        logic done = 0;
        logic clk = 0;
        logic n_rst = 0;
        logic paused = 1; // memory waits
        logic failing = 0; // the last beat of a line returns an error
        completion_t completions [$];
        dcache_if port();
        cache_fabric_if bus();
        coherent_bus_if peer();
        nonblocking_data dut(clk, n_rst, port, bus, peer);

        // Copies of the port's signals. A task inside a generate block cannot
        // reach an interface in Verilator 5.020, so the tasks use these.
        logic probe_accept = 0;
        word_t probe_address = '0;
        logic read_enable = 0;
        logic write_enable = 0;
        logic lock = 0;
        logic access_id = 0;
        word_t address = '0;
        word_t write_data = '0;
        logic next_enable = 0;
        word_t next_address = '0;
        logic hit;
        logic access_fault;
        logic deferred;
        word_t read_data;
        logic next_hit;
        logic next_deferred;
        word_t next_read_data;
        assign port.defer_ready = 1'b1;
        assign port.halt = 1'b0;
        assign port.clean = 1'b0;
        assign port.size = ACCESS_WORD;
        assign port.probe_size = ACCESS_WORD;
        assign port.next_write = 1'b0;
        assign port.next_size = ACCESS_WORD;
        assign port.next_write_data = '0;
        assign port.probe_accept = probe_accept;
        assign port.probe_address = probe_address;
        assign port.read_enable = read_enable;
        assign port.write_enable = write_enable;
        assign port.lock = lock;
        assign port.access_id = access_id;
        assign port.address = address;
        assign port.write_data = write_data;
        assign port.next_enable = next_enable;
        assign port.next_address = next_address;
        assign hit = port.hit;
        assign access_fault = port.access_fault;
        assign deferred = port.deferred;
        assign read_data = port.read_data;
        assign next_hit = port.next_hit;
        assign next_deferred = port.next_deferred;
        assign next_read_data = port.next_read_data;

        always #5 begin
            clk = !clk;
        end

        function automatic word_t memory_word(input word_t address);
            return address ^ 32'h7654_3210;
        endfunction

        assign bus.data_wait = paused;
        assign bus.data_error = failing &&
            (bus.data_address & word_t'(DLINE_BYTES - 1)) == word_t'(DLINE_BYTES - 8);
        assign bus.data_read_data = {memory_word(bus.data_address + 4), memory_word(bus.data_address)};
        assign peer.snoop_command = coherence_pkg::SNOOP_NONE;
        assign peer.snoop_address = '0;
        assign peer.shared = 1'b0;
        assign peer.upgrade_wait = 1'b0;
        assign peer.lock_wait = 1'b0;

        logic answered_next = 0; // the last port answer came with one on next_*
        always @(posedge clk) begin
            if (hit || deferred) begin
                answered_next <= next_hit || next_deferred;
            end
            if (n_rst && port.completion) begin
                completions.push_back({port.completion_id, port.completion_fault, port.completion_data});
            end
        end

        // Tasks start and end on falling edges.
        task automatic access(input word_t target, input logic id, input logic write, input answer_t expected,
            input word_t data);
            answer_t answer;
            probe_accept = 1;
            probe_address = target;
            @(negedge clk);
            probe_accept = 0;
            address = target;
            access_id = id;
            write_data = data;
            read_enable = !write;
            write_enable = write;
            do begin
                @(posedge clk);
            end while (!(hit || access_fault || deferred));
            answer = deferred ? DEFERRED : hit ? HIT : FAULT;
            assert ($onehot({hit, access_fault, deferred}) && answer == expected &&
                (answer != HIT || write || read_data == data))
            else begin
                $fatal(1, "Access %h write %b: expected %s data %h, got hit %b fault %b deferred %b data %h", target,
                    write, expected.name(), data, hit, access_fault, deferred, read_data);
            end
            @(negedge clk);
            read_enable = 0;
            write_enable = 0;
        endtask

        // Two loads: target on the port, behind_address on next_*. Exactly one
        // of them hits, with data; the other is deferred under id.
        task automatic pair(input word_t target, input word_t behind_address, input logic id,
            input logic port_hits, input word_t data);
            probe_accept = 1;
            probe_address = target;
            @(negedge clk);
            probe_accept = 0;
            address = target;
            access_id = id;
            read_enable = 1;
            next_enable = 1;
            next_address = behind_address;
            @(posedge clk);
            assert (hit == port_hits && next_deferred == port_hits && deferred == !port_hits &&
                next_hit == !port_hits && (port_hits ? read_data : next_read_data) == data)
            else begin
                $fatal(1, "Pair %h, %h: hit %b deferred %b, behind hit %b deferred %b", target, behind_address,
                    hit, deferred, next_hit, next_deferred);
            end
            @(negedge clk);
            read_enable = 0;
            next_enable = 0;
        endtask

        task automatic finish(input logic id, input logic fault, input logic write, input word_t data);
            completion_t completion;
            while (completions.size() == 0) begin
                @(negedge clk);
            end
            completion = completions.pop_front();
            assert (completion.id == id && completion.fault == fault && (write || fault || completion.data == data))
            else begin
                $fatal(1, "Completion: expected id %b fault %b data %h, got id %b fault %b data %h", id, fault, data,
                    completion.id, completion.fault, completion.data);
            end
        endtask

        initial begin
            repeat (2) begin
                @(negedge clk);
            end
            n_rst = 1;

            access(A, 1'b0, 1'b0, DEFERRED, '0);
            paused = 0;
            finish(1'b0, 1'b0, 1'b0, memory_word(A));
            paused = 1;
            access(B, 1'b1, 1'b1, DEFERRED, STORED);
            access(A + 4, 1'b0, 1'b0, HIT, memory_word(A + 4));
            assert (completions.size() == 0)
            else begin
                $fatal(1, "The deferred store completed while its refill waited");
            end
            paused = 0;
            finish(1'b1, 1'b0, 1'b1, '0);
            access(B, 1'b0, 1'b0, HIT, STORED);

            failing = 1;
            access(C, 1'b1, 1'b0, DEFERRED, '0);
            finish(1'b1, 1'b1, 1'b0, '0);
            failing = 0;
            access(IO, 1'b0, 1'b1, DEFERRED, STORED);
            finish(1'b0, 1'b0, 1'b1, '0);

            lock = 1;
            address = C;
            do begin
                @(negedge clk);
            end while (port.lock_wait);
            access(C, 1'b0, 1'b0, HIT, memory_word(C));
            access(C, 1'b0, 1'b1, HIT, STORED);
            lock = 0;
            @(negedge clk);

            n_rst = 0;
            repeat (2) begin
                @(negedge clk);
            end
            n_rst = 1;
            if (NUM_SETS >= 3) begin
                access(A, 1'b0, 1'b0, DEFERRED, '0);
                finish(1'b0, 1'b0, 1'b0, memory_word(A));
                pair(B, A + 4, 1'b1, 1'b0, memory_word(A + 4));
                finish(1'b1, 1'b0, 1'b0, memory_word(B));
                pair(A, C, 1'b0, 1'b1, memory_word(A));
                finish(1'b0, 1'b0, 1'b0, memory_word(C));
                if (memory_map_pkg::is_cacheable(A + `PRISM_RAM_BYTES)) begin
                    next_enable = 1;
                    next_address = A + `PRISM_RAM_BYTES;
                    access(A, 1'b0, 1'b0, HIT, memory_word(A));
                    next_enable = 0;
                    assert (!answered_next && !bus.data_read)
                    else begin
                        $fatal(1, "The access behind the port left it for %h, beyond installed RAM", next_address);
                    end
                end
            end
            else begin
                $display("SKIP nonblocking_data_tb pair: needs three sets, has %0d", NUM_SETS);
            end
            repeat (8) begin
                @(negedge clk);
            end
            assert (completions.size() == 0)
            else begin
                $fatal(1, "%0d completions without a deferred access", completions.size());
            end
            done = 1;
        end

        initial begin
            #20000;
            assert (done)
            else begin
                $fatal(1, "Timeout: address %h, fabric read %b write %b", address, bus.data_read, bus.data_write);
            end
        end
