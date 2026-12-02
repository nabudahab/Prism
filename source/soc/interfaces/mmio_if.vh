`ifndef MMIO_IF_VH
`define MMIO_IF_VH
`include "memory_bus_pkg.vh"
`include "riscv_pkg.vh"

// Peripheral port, one 64-bit beat at a time, in the clk domain. The host
// drives clk, n_rst (asynchronous, active low) and the request; the device
// drives ready, error and read_data.
//   Request: valid, write, address (8-byte aligned), byte_enable, write_data.
//     Hold all fields from the first valid cycle until completion. A 32-bit
//     access to offset +4 arrives as the aligned address with byte_enable[7:4].
//   Completion: the rising clk edge with valid && ready. ready may be
//     combinational. error and read_data are sampled only at completion; error
//     without ready does not complete the beat.
//   Each completion with !error applies the addressed register operation
//     once; byte_enable qualifies that operation as the device's register
//     contract defines, including side-effecting reads. An error completion
//     applies no bus-initiated operation.
//   One request is outstanding per port, in order; a host may replace it with
//     the next request after completion. Progress requires the selected device
//     eventually to assert ready; the interface provides no timeout.
//   Reset: the host holds valid low; each device defines its own reset state.
//     Reset can discard the response to an access the device already executed.
//     In the SoC bank, a per-block adapter resets transport independently of an
//     exempt device. Before the device's successful completion edge, reset
//     cancels the operation. After it, selected write bytes and consuming-read
//     effects persist in an exempt device even when the host loses the response.
//     The host inspects device state before retrying; reset waits for no access.
//     Device pins, autonomous activity and IRQ levels continue while exempt.
// system_bus rejects misaligned beats before they reach MMIO; the decoder and
// mmio_cdc forward the address unchanged.
// A bus master in the peripheral bank, such as dma.sv, is the host of a second
// port whose device is the memory fabric. The same rules apply, the address
// may name RAM, ROM or a device, and the fabric keeps each beat coherent with
// the data caches (atomic_snoop_bus.sv).
interface mmio_if;
    import riscv_pkg::*;
    import memory_bus_pkg::*;
    logic clk;
    logic n_rst;
    logic valid;
    logic write;
    logic ready;
    logic error;
    word_t address;
    beat_t write_data;
    beat_t read_data;
    byte_mask_t byte_enable;
    modport host(output clk, n_rst, valid, write, address, write_data, byte_enable,
        input ready, error, read_data);
    modport device(input clk, n_rst, valid, write, address, write_data, byte_enable,
        output ready, error, read_data);
endinterface
`endif
