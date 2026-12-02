`timescale 1ns/1ps
`include "mmio_if.vh"

// Decoder cases use a scripted device, a device whose extent covers one half of
// each of two beats, a 12-byte device followed by a four-byte hole, a 2 GiB
// device and external fallback on a 100 MHz clock.
// Trial 0 rejects holes; trial 1 forwards them to a delayed external target.
// Both check delayed acceptance, registered data/errors held after the
// device's live data changes, adjacent commands, beat-half window selection
// and exactly-once writes. Every forwarded request must match the host's on
// every edge, including seeded beats that stall for up to 20 edges. A reset
// between clock edges must clear a held response and capture no request.
// Case files beside this bench use mmio_decode_bus_tb_<case>.svh.
// Cases: routing across parameter trials.
// Run: make sim source/soc/buses/mmio.toml BENCH=mmio_decode_bus_tb
module mmio_decode_bus_tb;
    wire [1:0] done;
    for (genvar trial = 0; trial < 2; trial++) begin : cases
        `include "mmio_decode_bus_tb_routing.svh"
    end
    initial begin
        wait (&done);
        $display("PASS: mmio_decode_bus reply latency, stalls, holes, errors and exactly-once writes");
        $finish;
    end
    initial begin
        #50000; // 50 us
        $fatal(1, "Decoder timeout");
    end
endmodule
