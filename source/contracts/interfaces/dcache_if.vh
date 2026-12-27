`ifndef DCACHE_IF_VH
`define DCACHE_IF_VH
`include "core_memory_pkg.vh"
`include "riscv_pkg.vh"

// The hart drives probe_accept/probe_address/probe_size, read_enable/write_enable,
// lock, size, address, write_data, halt and clean. The cache drives hit,
// access_fault, read_data, flushed, clean_done, lock_wait, snooped/snooped_address
// and the write-back error report, in the shared rising-edge clk domain.
// probe_accept prepares an access one edge before it is enabled; that access must
// use the probed address and size. probe_address and probe_size are meaningful
// only with probe_accept; a cache without a store queue may ignore probe_size.
// While an access is enabled, a probe takes effect only on the edge where that
// access completes with hit or leaves with deferred; the cache ignores it on
// every other edge, so the hart may raise it before it knows whether the access
// completes. Without an enabled access, a probe takes effect on its edge. Raise
// probe_accept only with maintenance inactive. A waiting access holds the
// prepared read snapshot, including while a cache drains its store queue.
// One access is on the port. Hold access enables and fields through the edge
// with hit, access_fault or deferred. hit completes a load or store, including an
// uncached transaction; read_data is meaningful only with hit. access_fault
// completes an access with a failed refill or uncached response, and the hart
// traps instead of retiring it. Completion with hit is a store's commit point.
// A cache with a store queue can complete a cacheable store into the queue:
// later loads of this hart observe it, and it enters the cache afterwards.
// A store that would enter the queue but whose
// line is outside installed RAM completes with access_fault instead, without
// a fabric request.
// A hart that can take completions out of order holds defer_ready high and gives
// each access a one-bit access_id that no unfinished access uses. A cache may then
// answer an access with deferred: it leaves the port, the hart may enable another
// access on the next cycle, and the deferred one finishes in a later cycle with
// completion, completion_id and completion_data, or completion_fault in place of
// data. Up to two accesses are deferred; a completion can share its edge with the
// answer on the port and is consumed on that edge. Deferred accesses complete in
// any order, except that an access to the line of an unfinished one completes
// after it. A deferred store reaches the line at its completion, so the hart
// forwards its bytes to younger loads or keeps them waiting. Locked accesses are
// never deferred. Enable maintenance only with no access deferred.
// A deferring hart may show the access that waits behind the port on next_*,
// held stable like the port's fields, and never with a locked access. The cache
// can then answer both in one cycle when one of them hits and the other misses:
// next_deferred beside the port's hit, the waiting access taking the port's
// access_id, or next_hit beside the port's deferred, with next_read_data. An
// answered access leaves; otherwise it moves to the port when the port frees. The
// access enabled after an answer on next_* may come without its probe, so a cache
// that gives one does not depend on probes.
// A cache that answers one access per cycle ties next_hit and next_deferred low.
// A cache that never defers ties deferred and completion low, and a hart that
// cannot take them ties defer_ready low.
// LR, SC and AMO accesses are ordinary reads and writes; an AMO reads a word
// and then writes it as a separate access. The hart holds the LR reservation
// and issues an SC write only while it is valid.
// lock keeps other harts' and bus masters' accesses out of the line that
// contains address, from before an atomic's first access until its write is
// visible to them. Raise lock with that address and enable a locked access
// only while lock_wait is low. Once low, lock_wait stays low while lock is
// held until the locked write completes, so the hart samples it only for its
// first locked access. After the locked write completes, hold lock until
// lock_wait rises: the write has then reached the line, including
// through any store queue. Drop lock at once when no write follows, as for a
// failed SC. One lock covers one write: a lock raised on the cycle after
// another ends is a new lock and waits for lock_wait to fall again. Hold
// address while lock is high. A cache without other harts still answers
// through lock_wait. A hart whose atomics need no line lock, because no other
// hart or bus master writes the RAM they use, ties lock low and ignores
// lock_wait; the cache then serves every access unlocked.
// snooped is high while another requester's transaction looks up the line
// containing snooped_address, at least one cycle per transaction. A hart
// clears an LR reservation in that line. Writes by other requesters reach a
// cacheable line only through such a lookup; uncached addresses are not
// snooped.
// Use exactly one enable for each access. Addresses are byte addresses;
// byte/halfword payloads occupy low bits, returned zero-extended. The hart owns
// signed extension and natural alignment (halfword bit 0=0; word bits 1:0=0).
// A cached store may complete before writeback. clean/halt first moves every
// queued store into the cache and then drains dirty lines, so clean_done and
// flushed cover every completed store. Uncached accesses wait for an empty queue
// and bypass the maintenance scan.
// A write-back that completes with an error drops its line instead of
// retrying; a queued store whose refill fails is dropped the same way. At that
// completion's rising edge, the cache registers a one-cycle
// writeback_failed pulse and the line-aligned byte address in
// writeback_failed_line; the address holds until another loss or reset.
// Consume the report once while high, through the following rising edge.
// The miss or maintenance scan carries on independently of the report.
// Maintenance excludes hart accesses and probes. Hold clean until clean_done,
// then release for a cycle before another clean. It preserves valid lines and
// resumes service. Hold halt for terminal cleanup; it has priority over clean.
// Asynchronous active-low n_rst clears requests, line validity and completion
// flags and both error-report outputs, discarding dirty data. Misses and
// cleanup need fabric forward progress.
// Direct connection: a transport whose entry point defines PRISM_DCACHE_DIRECT has a
// parameter DIRECT. DIRECT = 1 joins the hart to the fabric without storage or byte
// shifters, for a hart that holds each access and its fields until it completes, enables
// none in reset or before the first rising clk after it, raises clean and halt only with
// no access enabled, never raises lock and ignores snooped. No access needs a probe.
// write_data and read_data then hold a byte or halfword in its byte lanes of the word at
// address & ~3, and clean_done and flushed follow clean and halt in the same cycle.
interface dcache_if;
    import riscv_pkg::*;
    import core_memory_pkg::*;
    logic read_enable;
    logic write_enable;
    logic lock; // Hart to cache: keep other requesters out of address's line.
    logic lock_wait; // Cache to hart: the lock is not in effect yet.
    logic snooped; // Cache to hart: another requester looks up snooped_address's line.
    word_t snooped_address; // Any byte of that line; meaningful only with snooped.
    logic hit; // Completes the held hart access at the next rising edge.
    logic access_fault; // Completes the held hart access with a fault instead.
    logic writeback_failed; // Cache to hart: one-cycle pulse per lost line.
    word_t writeback_failed_line; // Cache to hart: lost line's byte address.
    logic halt; // Terminal dirty-line scan request; retain until reset or end of run.
    logic flushed; // Terminal scan completed; sticky until reset, independent of clean_done.
    logic clean;
    logic clean_done;
    logic defer_ready; // Hart to cache: constant high if the hart takes deferred completions.
    logic access_id; // Hart to cache: names the access on the port.
    logic deferred; // Cache to hart: the access leaves the port and completes later.
    logic completion; // Cache to hart: a deferred access finishes.
    logic completion_id;
    logic completion_fault; // It failed; completion_data is meaningless.
    word_t completion_data; // Low-packed like read_data.
    logic next_enable; // Hart to cache: next_* shows the access behind the port.
    logic next_write;
    word_t next_address;
    access_size_t next_size;
    word_t next_write_data;
    logic next_hit; // Cache to hart: it completes at this edge, ahead of the port's miss.
    logic next_deferred; // Cache to hart: it misses behind the port's hit and completes later.
    word_t next_read_data;
    logic probe_accept;
    word_t probe_address;
    access_size_t probe_size; // Size of the probed access.
    access_size_t size;
    word_t address;
    word_t write_data;
    word_t read_data;
    modport hart(output probe_accept, probe_address, probe_size, read_enable, write_enable, lock, size,
                 address, write_data, halt, clean, defer_ready, access_id, next_enable, next_write, next_address,
                 next_size, next_write_data,
                 input hit, access_fault, read_data, deferred, completion, completion_id, completion_fault,
                 completion_data, next_hit, next_deferred, next_read_data, clean_done, flushed, writeback_failed,
                 writeback_failed_line, lock_wait, snooped, snooped_address);
    modport cache(input probe_accept, probe_address, probe_size, read_enable, write_enable, lock, size,
                  address, write_data, halt, clean, defer_ready, access_id, next_enable, next_write, next_address,
                  next_size, next_write_data,
                  output hit, access_fault, read_data, deferred, completion, completion_id, completion_fault,
                  completion_data, next_hit, next_deferred, next_read_data, flushed, clean_done, writeback_failed,
                  writeback_failed_line, lock_wait, snooped, snooped_address);
endinterface
`endif
