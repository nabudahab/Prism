`ifndef CACHE_FABRIC_IF_VH
`define CACHE_FABRIC_IF_VH
`include "memory_bus_pkg.vh"
`include "riscv_pkg.vh"

// Blocking 64-bit instruction and data channels in the clk domain shared by
// the requester and the fabric. tile_fabric_cdc.sv carries both channels to
// a tile in another clock domain and is the requester on this side.
// The tile drives instruction_read/address and data_read/write/address/mask/
// write_data. The fabric drives both wait/error signals and response data.
//   Request: instruction_read, or exactly one of data_read/data_write, is high.
//     Addresses name 8-byte-aligned beats. Mask bit b selects byte at address+b
//     in data_write_data[8*b +: 8] or data_read_data[8*b +: 8], for reads as well
//     as writes; side-effecting devices act only on selected lanes. Cached
//     transfers use mask=8'hff. Consume only selected read lanes; other returned
//     bytes are unspecified. Instruction reads select all eight bytes.
//   Hold each channel's request and fields stable until its completion. A
//     rising clk edge with an active request and wait=0 completes one beat;
//     wait=0 is completion, with no separate address-acceptance phase. The
//     requester removes the request or presents the next beat after that edge;
//     identical consecutive requests are distinct beats.
//   Sample error at completion and read data only on a successful read. Error
//     completes the beat without usable read data; error alone while wait=1
//     does not complete it. The fabric provides no retry or rollback of earlier
//     beats. A multi-beat line operation must handle partial completion itself.
//   Each channel has one current beat and no IDs. Channels have no shared
//     issue-order guarantee. The direct fabric gives data fixed priority when
//     idle and holds its selected channel through completion. The requester
//     owns instruction/data synchronization.
//   A successful write response acknowledges the selected target's operation;
//     target side effects may precede that response. A hart store completed
//     inside a write-back cache becomes visible here only on later writeback.
//     This interface supplies neither coherence nor inter-hart reservations.
//   Reset: components share an asynchronous active-low n_rst outside this
//     interface. Requesters clear active requests; the direct fabric routes
//     the quiescent channels combinationally. Reset may discard a
//     response after its target operation has happened.
//   Progress requires the selected target eventually to complete. The direct
//     fabric has no timeout or fairness: fetch also requires gaps in data work.
interface cache_fabric_if;
    import riscv_pkg::*;
    import memory_bus_pkg::*;
    logic instruction_read;
    logic instruction_wait;
    logic instruction_error; // Sample only when instruction_read && !instruction_wait.
    word_t instruction_address;
    beat_t instruction_data;
    logic data_read;
    logic data_write;
    logic data_wait;
    logic data_error; // Sample only on an active data completion.
    word_t data_address;
    beat_t data_write_data;
    beat_t data_read_data;
    byte_mask_t data_mask; // Selected byte lanes for the current data operation.
    modport icache(output instruction_read, instruction_address,
                   input instruction_wait, instruction_data, instruction_error);
    modport dcache(output data_read, data_write, data_address, data_write_data, data_mask,
                   input data_wait, data_error, data_read_data);
    modport fabric(input instruction_read, instruction_address, data_read,
                       data_write, data_address, data_write_data, data_mask,
                       output instruction_wait, instruction_data, instruction_error, data_wait, data_error, data_read_data);
endinterface
`endif
