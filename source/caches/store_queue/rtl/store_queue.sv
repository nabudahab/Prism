`ifndef STORE_QUEUE
`define STORE_QUEUE

`include "riscv_pkg.vh"
`include "core_memory_pkg.vh"

// SIZE >= 1 entries hold completed stores, oldest first. Push/pop execute on
// rising clk; asynchronous active-low n_rst discards the queue. A pop shifts
// entries toward the head, and a simultaneous push occupies the freed slot.
// The caller supplies aligned, low-packed stores, pushes only with space after
// the pop, and pops only a nonempty queue. The head is meaningful while
// nonempty and stays stable until pop.
// A rising edge with lookup_capture makes lookup_address/lookup_size the
// resident access, compared against the queue as it stands after that edge.
// Registered per-slot results then follow each pop and push, so overlap,
// covered and forward_word need no address comparison after the edge. They
// select the youngest store that overlaps the resident access; covered means
// that store supplies every requested byte, and forward_word places its
// bytes in word lanes. Before the first capture the resident access is
// address 0, word size.
module store_queue #(
    parameter int SIZE = 2
) (
    input logic clk,
    input logic n_rst,
    input logic push,
    input riscv_pkg::word_t push_address,
    input core_memory_pkg::access_size_t push_size,
    input riscv_pkg::word_t push_data,
    input logic pop,
    output logic empty,
    output logic full,
    output riscv_pkg::word_t head_address,
    output core_memory_pkg::access_size_t head_size,
    output riscv_pkg::word_t head_data,
    input logic lookup_capture,
    input riscv_pkg::word_t lookup_address,
    input core_memory_pkg::access_size_t lookup_size,
    output logic overlap,
    output logic covered,
    output riscv_pkg::word_t forward_word
);
    import riscv_pkg::*;
    import core_memory_pkg::*;

    typedef struct packed {
        word_t address;
        access_size_t size;
        word_t data; // Low-packed store payload.
    } entry_t;

    entry_t [SIZE-1:0] entries;
    logic [SIZE-1:0] valid;

    // Byte lanes written by an access within its aligned word.
    function automatic logic [3:0] lane_mask(input access_size_t size, input logic [1:0] byte_offset);
        case (size)
            ACCESS_BYTE: begin
                return 4'b0001 << byte_offset;
            end

            ACCESS_HALF: begin
                return 4'b0011 << byte_offset;
            end

            default: begin
                return 4'b1111;
            end
        endcase
    endfunction

    assign empty = !valid[0];
    assign full = valid[SIZE-1];
    assign head_address = entries[0].address;
    assign head_size = entries[0].size;
    assign head_data = entries[0].data;

    // Pop shifts every entry one place toward the head. A push lands in the
    // first free slot after that shift, so a same-edge push and pop on a full
    // queue reuses the slot the pop frees. That free slot loads the push
    // payload on every edge; push sets only its valid bit, so the caller's
    // late push decision stays off the wide entry enables. The push slot for
    // each pop outcome comes from the registered occupancy, so the late pop
    // only selects between two prepared values per slot.
    entry_t [SIZE:0] padded; // Entries with an empty slot above the youngest, for the shift.
    logic [SIZE:0] padded_valid;
    logic [SIZE:0] below_without_pop; // Slot below is occupied; slot 0 always qualifies.
    logic [SIZE:0] below_with_pop; // Slot below is occupied after a pop.
    logic [SIZE-1:0] push_slot_without_pop;
    logic [SIZE-1:0] push_slot_with_pop;
    entry_t push_entry;
    assign padded = {entry_t'('0), entries};
    assign padded_valid = {1'b0, valid};
    assign below_without_pop = {padded_valid[SIZE-1:0], 1'b1};
    assign below_with_pop = {padded_valid[SIZE:1], 1'b1};
    assign push_slot_without_pop = ~valid & below_without_pop[SIZE-1:0];
    assign push_slot_with_pop = ~padded_valid[SIZE:1] & below_with_pop[SIZE-1:0];
    assign push_entry = '{address: push_address, size: push_size, data: push_data};

    always_ff @(posedge clk or negedge n_rst) begin : queue_registers
        if (!n_rst) begin
            entries <= '0;
            valid <= '0;
        end
        else begin
            for (int slot = 0; slot < SIZE; slot++) begin
                if (pop) begin
                    entries[slot] <= push_slot_with_pop[slot] ? push_entry : padded[slot + 1];
                    valid[slot] <= push_slot_with_pop[slot] ? push : padded_valid[slot + 1];
                end
                else if (push_slot_without_pop[slot]) begin
                    entries[slot] <= push_entry;
                    valid[slot] <= push;
                end
            end
        end
    end

    // Store/access relation for one entry: any shared byte, and every
    // accessed byte written by the store.
    typedef struct packed {
        logic overlap;
        logic covered;
    } relation_t;

    function automatic relation_t relate(
        input word_t store_address,
        input access_size_t store_size,
        input word_t access_address,
        input access_size_t access_size
    );
        logic [3:0] store_mask;
        logic [3:0] access_mask;
        store_mask = lane_mask(store_size, store_address[1:0]);
        access_mask = lane_mask(access_size, access_address[1:0]);
        return '{overlap: store_address[31:2] == access_address[31:2] && |(store_mask & access_mask),
                 covered: (access_mask & ~store_mask) == '0};
    endfunction

    word_t resident_address; // Access captured at the last lookup_capture edge.
    access_size_t resident_size;
    relation_t [SIZE-1:0] relation; // Each slot's entry against the resident access.
    relation_t [SIZE:0] capture_relation; // Each current entry against lookup_address; padded like entries.
    relation_t push_capture_relation; // The pushed store against lookup_address.
    relation_t push_resident_relation; // The pushed store against the retained resident access.
    relation_t [SIZE:0] padded_relation;
    assign capture_relation[SIZE] = '0;
    assign padded_relation = {relation_t'('0), relation};
    assign push_capture_relation = relate(push_address, push_size, lookup_address, lookup_size);
    assign push_resident_relation = relate(push_address, push_size, resident_address, resident_size);
    for (genvar slot = 0; slot < SIZE; slot++) begin : capture_compare
        assign capture_relation[slot] = relate(entries[slot].address, entries[slot].size,
            lookup_address, lookup_size);
    end

    // Each slot's relation moves with its entry: pop shifts it toward the
    // head, and the slot that loads the push payload relates that store.
    // A capture replaces every relation with comparisons against the new
    // access; otherwise the retained access is compared with the push only.
    // Both late inputs, lookup_capture and pop, select among four prepared
    // values per slot; keep holds that selection at the last gate.
    // Conditional operators keep a 4-state result defined when the selected
    // cases agree.
    (* keep = "true" *) relation_t [SIZE-1:0][3:0] relation_cases; // Indexed by {lookup_capture, pop}.
    for (genvar slot = 0; slot < SIZE; slot++) begin : relation_case_values
        assign relation_cases[slot][0] = push_slot_without_pop[slot] ? push_resident_relation : relation[slot];
        assign relation_cases[slot][1] = push_slot_with_pop[slot] ? push_resident_relation :
            padded_relation[slot + 1];
        assign relation_cases[slot][2] = push_slot_without_pop[slot] ? push_capture_relation :
            capture_relation[slot];
        assign relation_cases[slot][3] = push_slot_with_pop[slot] ? push_capture_relation :
            capture_relation[slot + 1];
    end

    always_ff @(posedge clk or negedge n_rst) begin : lookup_registers
        if (!n_rst) begin
            resident_address <= '0;
            resident_size <= ACCESS_WORD;
            relation <= '0;
        end
        else begin
            if (lookup_capture) begin
                resident_address <= lookup_address;
                resident_size <= lookup_size;
            end
            for (int slot = 0; slot < SIZE; slot++) begin
                relation[slot] <= lookup_capture
                    ? (pop ? relation_cases[slot][3] : relation_cases[slot][2])
                    : (pop ? relation_cases[slot][1] : relation_cases[slot][0]);
            end
        end
    end

    // The highest overlapping slot is the youngest store and owns forwarding
    // eligibility.
    always_comb begin : lookup_stores
        overlap = 1'b0;
        covered = 1'b0;
        forward_word = '0;
        for (int slot = 0; slot < SIZE; slot++) begin
            if (valid[slot] && relation[slot].overlap) begin
                overlap = 1'b1;
                covered = relation[slot].covered;
                forward_word = entries[slot].data << (8 * entries[slot].address[1:0]);
            end
        end
    end
endmodule
`endif
