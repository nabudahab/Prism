`ifndef NONBLOCKING_DATA_IF_VH
`define NONBLOCKING_DATA_IF_VH
`include "core_memory_pkg.vh"
`include "riscv_pkg.vh"

// On rising clk, valid && ready accepts one aligned request. Hold valid and
// all fields until acceptance. Each live request owns a distinct one-bit id.
// hit with ready completes the request on its acceptance edge, with hit_fault
// in place of hit_data. Any other accepted request completes later on
// response, which names its id; responses come in acceptance order and may
// share an edge with the hit of a younger request. Consume both on their
// rising edge.
// behind shows a second unlocked request to installed, cacheable RAM, accepted
// only together with the first. The cache takes both when one hits and the other
// misses: behind_hit completes it with behind_data, and behind_queued accepts it
// as a miss under the first request's id, which the hit leaves unused.
// A posted write to installed, cacheable RAM completes on acceptance, uses
// no id and returns no response. A later loss raises writeback_failed.
// Hold lock and address through a locked sequence as in dcache_if.vh. Issue
// locked accesses only with lock_wait low and never post them. Maintenance
// excludes new requests and drains both slots. Hold clean until clean_done,
// halt until reset. Snoop, loss and low-packed data follow dcache_if.vh.
// Asynchronous low n_rst discards requests. Progress requires fabric service.
interface nonblocking_data_if;
    import riscv_pkg::*;
    import core_memory_pkg::*;

    logic valid;
    logic ready;
    logic id;
    logic write;
    logic posted;
    word_t address;
    access_size_t size;
    word_t write_data;
    logic hit;
    logic hit_fault;
    word_t hit_data;
    logic behind;
    logic behind_write;
    word_t behind_address;
    access_size_t behind_size;
    word_t behind_write_data;
    logic behind_hit;
    logic behind_queued;
    word_t behind_data;
    logic response;
    logic response_id;
    logic response_fault;
    word_t response_data;
    logic lock;
    logic lock_wait;
    logic snooped;
    word_t snooped_address;
    logic writeback_failed;
    word_t writeback_failed_line;
    logic clean;
    logic clean_done;
    logic halt;
    logic flushed;

    modport cache(input valid, id, write, posted, address, size, write_data, lock, clean, halt,
        behind, behind_write, behind_address, behind_size, behind_write_data,
        output ready, hit, hit_fault, hit_data, behind_hit, behind_queued, behind_data, response, response_id, response_fault, response_data,
        lock_wait, snooped, snooped_address,
        writeback_failed, writeback_failed_line, clean_done, flushed);
    modport hart(output valid, id, write, posted, address, size, write_data, lock, clean, halt,
        behind, behind_write, behind_address, behind_size, behind_write_data,
        input ready, hit, hit_fault, hit_data, behind_hit, behind_queued, behind_data, response, response_id, response_fault, response_data,
        lock_wait, snooped, snooped_address,
        writeback_failed, writeback_failed_line, clean_done, flushed);
endinterface
`endif
