`ifndef NONBLOCKING_DATA_IF_VH
`define NONBLOCKING_DATA_IF_VH
`include "core_memory_pkg.vh"
`include "riscv_pkg.vh"

// On rising clk, valid && ready accepts one aligned request. Hold valid and
// all fields until acceptance. Each live request owns a distinct one-bit id.
// Consume every response on its rising edge, including hits on the acceptance
// edge. Responses may pass an older miss. A fault replaces the data result.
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
    logic response;
    logic response_id;
    logic fault;
    word_t read_data;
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
        output ready, response, response_id, fault, read_data, lock_wait, snooped, snooped_address,
        writeback_failed, writeback_failed_line, clean_done, flushed);
    modport hart(output valid, id, write, posted, address, size, write_data, lock, clean, halt,
        input ready, response, response_id, fault, read_data, lock_wait, snooped, snooped_address,
        writeback_failed, writeback_failed_line, clean_done, flushed);
endinterface
`endif
