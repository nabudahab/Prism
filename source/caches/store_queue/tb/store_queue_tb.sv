`timescale 1ns/1ps
`include "riscv_pkg.vh"
`include "core_memory_pkg.vh"

// SIZE selects the queue capacity and the independent reference FIFO.
module store_queue_case #(
    parameter int SIZE = 1
) (
    output logic done = 0
);
    import riscv_pkg::*;
    import core_memory_pkg::*;
    logic clk = 0;
    logic n_rst = 0;
    always #5 clk = !clk;
    logic push = 0;
    logic pop = 0;
    word_t push_address = 0;
    access_size_t push_size = ACCESS_WORD;
    word_t push_data = 0;
    logic empty;
    logic full;
    word_t head_address;
    access_size_t head_size;
    word_t head_data;
    logic lookup_capture = 0;
    word_t lookup_address = 0;
    access_size_t lookup_size = ACCESS_WORD;
    word_t resident_address = 0; // Access captured at the last lookup_capture edge.
    access_size_t resident_size = ACCESS_WORD;
    logic overlap;
    logic covered;
    word_t forward_word;
    store_queue #(.SIZE(SIZE)) DUT(.*);
    typedef struct packed {
        word_t address;
        access_size_t size;
        word_t data;
    } item_t;
    item_t model[$];
    int unsigned rng = 32'h193a57bf ^ SIZE;
    int replacements = 0;
    int partials = 0;
    int forwards = 0;

    function automatic int unsigned random_word();
        rng ^= rng << 13;
        rng ^= rng >> 17;
        rng ^= rng << 5;
        return rng;
    endfunction

    // These page bases distinguish low, middle and upper address bits at
    // the same byte offset within the page.
    function automatic word_t random_page();
        word_t pages[4] = '{32'h0000_0000, 32'h0000_1000, 32'h0010_0000, 32'h8000_0000};
        int unsigned page = random_word() % 4;
        return pages[page];
    endfunction

    function automatic int width_bytes(input access_size_t size);
        return size == ACCESS_BYTE ? 1 : size == ACCESS_HALF ? 2 : 4;
    endfunction

    // Byte ranges use 33-bit ends so the last word of the address space does
    // not wrap to address 0.
    task automatic check_probe;
        bit expected_overlap;
        bit expected_covered;
        word_t expected_word;
        logic [32:0] access_start;
        logic [32:0] access_end;
        logic [32:0] store_start;
        logic [32:0] store_end;
        expected_overlap = 0;
        expected_covered = 0;
        expected_word = 0;
        access_start = {1'b0, resident_address};
        access_end = access_start + 33'(width_bytes(resident_size));
        foreach (model[i]) begin
            store_start = {1'b0, model[i].address};
            store_end = store_start + 33'(width_bytes(model[i].size));
            if (access_start < store_end && store_start < access_end) begin
                expected_overlap = 1;
                expected_covered = access_start >= store_start && access_end <= store_end;
                expected_word = model[i].data << (8 * (model[i].address % 4));
            end
        end
        assert (overlap == expected_overlap && covered == expected_covered &&
            (!expected_covered || forward_word == expected_word))
        else begin
            $fatal(1, "SIZE=%0d MEM lookup got %b/%b/%h expected %b/%b/%h",
                SIZE, overlap, covered, forward_word, expected_overlap, expected_covered, expected_word);
        end
        partials += int'(overlap && !covered);
        forwards += int'(covered);
    endtask

    // capture makes the current lookup inputs the resident access on this edge.
    task automatic step(
        input bit add,
        input bit remove,
        input word_t address,
        input access_size_t size,
        input word_t data,
        input bit capture = 0
    );
        item_t appended;
        @(negedge clk);
        push = add;
        pop = remove;
        push_address = address;
        push_size = size;
        push_data = data;
        lookup_capture = capture;
        replacements += int'(full && add && remove);
        @(posedge clk);
        if (remove) begin
            model.delete(0);
        end
        if (add) begin
            appended = '{address: address, size: size, data: data};
            model.push_back(appended);
        end
        if (capture) begin
            resident_address = lookup_address;
            resident_size = lookup_size;
        end
        #1;
        assert (empty == (model.size() == 0) && full == (model.size() == SIZE))
        else begin
            $fatal(1, "SIZE=%0d occupancy mismatch count=%0d", SIZE, model.size());
        end
        if (model.size() != 0) begin
            assert ({head_address, head_size, head_data} == {model[0].address, model[0].size, model[0].data})
            else begin
                $fatal(1, "SIZE=%0d FIFO head mismatch", SIZE);
            end
        end
        check_probe();
    endtask

    // Push one store, popping the head on the same edge when the queue is full.
    task automatic push_store(
        input word_t address,
        input access_size_t size,
        input word_t data,
        input bit capture = 0
    );
        step(1, model.size() == SIZE, address, size, data, capture);
    endtask

    task automatic drain;
        while (model.size() != 0) begin
            step(0, 1, 0, ACCESS_WORD, 0);
        end
    endtask

    initial begin
        bit remove;
        bit add;
        access_size_t size;
        word_t address;
        repeat (2) begin
            @(negedge clk);
        end
        n_rst = 1;
        for (int i = 0; i < SIZE; i++) begin
            step(1, 0, 0, ACCESS_WORD, 32'h12345678 + 32'(i));
        end
        step(1, 1, 1, ACCESS_BYTE, 32'habcdefa5);
        lookup_address = 0;
        lookup_size = ACCESS_WORD;
        step(0, 0, 0, ACCESS_WORD, 0, 1);
        lookup_address = 1;
        lookup_size = ACCESS_BYTE;
        step(0, 0, 0, ACCESS_WORD, 0, 1);
        // Lookup inputs take effect only at a capture edge.
        lookup_address = 28;
        lookup_size = ACCESS_WORD;
        #1;
        check_probe();
        step(0, 0, 0, ACCESS_WORD, 0);
        step(0, 0, 0, ACCESS_WORD, 0, 1);
        while (model.size() != 0) begin
            step(0, 1, 0, ACCESS_WORD, 0);
        end
        // A pushed store becomes visible to the retained lookup, and to a
        // lookup captured on the push edge.
        step(1, 0, 28, ACCESS_WORD, 32'hcafef00d);
        step(0, 1, 0, ACCESS_WORD, 0);
        lookup_address = 30;
        lookup_size = ACCESS_HALF;
        step(1, 0, 28, ACCESS_WORD, 32'h0badcafe, 1);
        step(0, 1, 0, ACCESS_WORD, 0);
        // A store on another page at the same offset never overlaps the lookup,
        // whether pushed before or on the capture edge.
        lookup_address = 32'h0000_2014;
        lookup_size = ACCESS_WORD;
        step(1, 0, 32'h0000_1014, ACCESS_WORD, 32'h5eed1014, 1);
        step(0, 0, 0, ACCESS_WORD, 0, 1);
        step(0, 1, 32'h8000_2014, ACCESS_WORD, 32'h5eed2014, 0);
        step(1, 0, 32'h8000_2014, ACCESS_WORD, 32'h5eed2014, 1);
        step(0, 1, 0, ACCESS_WORD, 0);

        // A pending store of zero forwards zero, alone and over an older
        // nonzero store to the same bytes.
        lookup_address = 32'h0000_0044;
        lookup_size = ACCESS_WORD;
        push_store(32'h0000_0044, ACCESS_WORD, 32'h0, 1);
        push_store(32'h0000_0044, ACCESS_WORD, 32'h5a5a_a5a5);
        push_store(32'h0000_0044, ACCESS_WORD, 32'h0);
        lookup_address = 32'h0000_0045;
        lookup_size = ACCESS_BYTE;
        push_store(32'h0000_0045, ACCESS_BYTE, 32'h0, 1);
        lookup_address = 32'h0000_0046;
        lookup_size = ACCESS_HALF;
        push_store(32'h0000_0046, ACCESS_HALF, 32'h0, 1);
        drain();
        // Stores and lookups in the last aligned word of the address space
        // match each other and never match address 0.
        lookup_address = 32'hffff_fffc;
        lookup_size = ACCESS_WORD;
        push_store(32'hffff_fffc, ACCESS_WORD, 32'h1357_9bdf, 1);
        push_store(32'h0000_0000, ACCESS_WORD, 32'h2468_ace0);
        lookup_address = 32'hffff_ffff;
        lookup_size = ACCESS_BYTE;
        push_store(32'hffff_ffff, ACCESS_BYTE, 32'h0000_00e7, 1);
        lookup_address = 32'hffff_fffe;
        lookup_size = ACCESS_HALF;
        step(0, 0, 0, ACCESS_WORD, 0, 1);
        lookup_address = 32'hffff_fffc;
        lookup_size = ACCESS_WORD;
        step(0, 0, 0, ACCESS_WORD, 0, 1);
        lookup_address = 32'h0000_0000;
        lookup_size = ACCESS_WORD;
        step(0, 0, 0, ACCESS_WORD, 0, 1);
        drain();
        lookup_address = 32'hffff_fffc;
        lookup_size = ACCESS_WORD;
        push_store(32'hffff_fffe, ACCESS_HALF, 32'h0000_c3c3, 1);
        drain();
        // Reset asserted and released between rising edges empties a nonempty
        // queue at once and leaves no store to drain or forward.
        lookup_address = 32'h0000_0010;
        lookup_size = ACCESS_WORD;
        for (int i = 0; i < SIZE; i++) begin
            push_store(32'h0000_0010, ACCESS_WORD, 32'h7e57_0000 + 32'(i), 1);
        end
        @(negedge clk);
        push = 0;
        pop = 0;
        lookup_capture = 0;
        #2;
        n_rst = 0;
        #1;
        assert (empty && !full && !overlap)
        else begin
            $fatal(1, "SIZE=%0d asynchronous reset left a store", SIZE);
        end
        n_rst = 1;
        model.delete();
        resident_address = 0;
        resident_size = ACCESS_WORD;
        #1;
        check_probe();
        step(0, 0, 0, ACCESS_WORD, 0);
        step(0, 0, 0, ACCESS_WORD, 0, 1);
        push_store(32'h0000_0010, ACCESS_WORD, 32'h0fe5_4321, 1);
        drain();
        for (int cycle = 0; cycle < 19000; cycle++) begin
            remove = model.size() != 0 && (random_word() % 2 != 0);
            add = (model.size() < SIZE || remove) && (random_word() % 4 != 0);
            size = access_size_t'(random_word() % 3);
            address = (random_word() % 32) & ~(32'(width_bytes(size)) - 1);
            lookup_size = access_size_t'(random_word() % 3);
            lookup_address = (random_word() % 32) & ~(32'(width_bytes(lookup_size)) - 1);
            if (cycle >= 10000) begin
                address |= random_page();
                lookup_address |= random_page();
            end
            step(add, remove, address, size, random_word(), random_word() % 2 != 0);
        end
        while (model.size() != 0) begin
            step(0, 1, 0, ACCESS_WORD, 0);
        end
        step(0, 0, 0, ACCESS_WORD, 0);
        assert (replacements > 0 && partials > 0 && forwards > 0)
        else begin
            $fatal(1, "SIZE=%0d missing corner coverage", SIZE);
        end
        $display("PASS store_queue SIZE=%0d random=19000 full_replace=%0d partial=%0d forward=%0d",
            SIZE, replacements, partials, forwards);
        done = 1;
    end
endmodule

// Five independent queues receive directed and seeded aligned stores, pops and
// lookup captures, across pages that share page offsets. An independent FIFO
// checks occupancy, order, youngest overlap with the captured access through
// later pushes and pops, partial cover, forwarded data including zero stores,
// capture-only lookup updates, no overlap between same-offset addresses on
// different pages, overlap within the last word of the address space without
// wrapping to address 0, a reset pulse between rising edges emptying a
// nonempty queue and simultaneous full replacement. Each size runs 10000 cycles
// within one page and 9000 across four page bases.
// Run: make sim source/caches/store_queue/component.toml BENCH=store_queue_tb
module store_queue_tb;
    // Depth trials, one store_queue_case each.
    localparam int SIZES [5] = '{
        1, // single-slot replacement
        2, // youngest-store selection
        3, // non-power-of-two compaction
        4, // multiple overlapping stores
        8 // deeper FIFO ordering
    };
    wire [4:0] done;

    for (genvar size_index = 0; size_index < 5; size_index++) begin : depths
        store_queue_case #(.SIZE(SIZES[size_index])) trial(done[size_index]);
    end

    initial begin
        wait (&done);
        $finish;
    end
    initial begin
        #200000;
        $fatal(1, "Queue bench timeout");
    end
endmodule
