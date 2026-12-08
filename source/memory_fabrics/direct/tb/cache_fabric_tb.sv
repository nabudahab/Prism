`timescale 1ns/1ps
`include "memory_bus_pkg.vh"
`include "memory_map_pkg.vh"
`include "cache_fabric_if.vh"
`include "coherent_bus_if.vh"
`include "memory_port_if.vh"
`include "mmio_if.vh"

// Two independent direct fabrics, one per case, each with a bench-driven tile
// port and coherence sideband and a bench target on the memory port.
// arbitration: NUM_MASTERS = 0 against a scripted registered target reply.
// masters: NUM_MASTERS = 2 against a waiting RAM model and a one-line snoop
// responder in place of the tile's data cache.
// Target replies and the snoop responder are bench models; RAM, router and
// cache timing have their own benches.
// Case files beside this bench use cache_fabric_tb_<case>.svh.
// Run: make sim source/memory_fabrics/direct/fabric.toml BENCH=cache_fabric_tb
module cache_fabric_tb;
    wire [1:0] done;
    cache_fabric_trial #(.CASE(0)) arbitration_trial(done[0]);
    cache_fabric_trial #(.CASE(1)) masters_trial(done[1]);

    initial begin
        wait (&done);
        $display("PASS: cache_fabric_tb arbitration and masters");
        $finish;
    end
endmodule

// One fabric and its interfaces. CASE 0 selects the arbitration case and no
// masters; CASE 1 the masters case and two masters.
// Run: make sim source/memory_fabrics/direct/fabric.toml BENCH=cache_fabric_tb
module cache_fabric_trial #(
    parameter int CASE = 0
) (
    output logic done
);
    import memory_bus_pkg::*;
    import coherence_pkg::*;
    localparam int NUM_MASTERS = CASE == 0 ? 0 : 2;
    localparam int MASTER_PORTS = NUM_MASTERS > 0 ? NUM_MASTERS : 1;

    logic clk = 0;
    logic n_rst = 0;
    cache_fabric_if bus();
    coherent_bus_if coherent();
    mmio_if masters[MASTER_PORTS]();
    memory_port_if ramif();
    cache_fabric #(.NUM_MASTERS(NUM_MASTERS)) DUT(clk, n_rst, bus, coherent, masters, ramif);
    always #5 clk = !clk;

    initial begin
        done = 1'b0;
    end

    // Master requests the cases drive; the arbitration case leaves them idle.
    // Cases replace each vector whole: Verilator 5.020 does not propagate a
    // variable-index element write in a timed task through these assigns.
    logic [MASTER_PORTS-1:0] m_valid = '0;
    logic [MASTER_PORTS-1:0] m_write = '0;
    logic [MASTER_PORTS-1:0][31:0] m_address = '0;
    logic [MASTER_PORTS-1:0][63:0] m_data = '0;
    logic [MASTER_PORTS-1:0][7:0] m_mask = '0;
    logic [MASTER_PORTS-1:0] m_ready;
    logic [MASTER_PORTS-1:0] m_error;
    beat_t m_read_data[MASTER_PORTS];

    for (genvar master = 0; master < MASTER_PORTS; master++) begin : master_drivers
        assign masters[master].clk = clk;
        assign masters[master].n_rst = n_rst;
        assign masters[master].valid = m_valid[master];
        assign masters[master].write = m_write[master];
        assign masters[master].address = m_address[master];
        assign masters[master].write_data = m_data[master];
        assign masters[master].byte_enable = m_mask[master];
        assign m_ready[master] = masters[master].ready;
        assign m_error[master] = masters[master].error;
        assign m_read_data[master] = masters[master].read_data;
    end

    if (CASE == 0) begin : arbitration
        `include "cache_fabric_tb_arbitration.svh"
    end
    else begin : master_beats
        `include "cache_fabric_tb_masters.svh"
    end
endmodule
