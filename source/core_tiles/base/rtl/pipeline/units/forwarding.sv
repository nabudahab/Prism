`ifndef FORWARDING
`define FORWARDING
`include "forward_if.vh"

// Combinational GPR producer matching (forward_if.vh). Grants select EX
// operand data; the datapath owns state updates.
module forwarding (
    forward_if.f fif
);
    import riscv_pkg::*;
    import core_uarch_pkg::*;

    logic wb_match_a;
    logic wb_match_b;
    logic mem_match_a;
    logic mem_match_b;

    // Match the MEM and WB producers for the next EX cycle.
    // Decode supplies the current EX/MEM destinations, then registers the
    // grants in ID/EX. The corresponding values are selected in EX.
    assign wb_match_a = fif.wb_source.available &&
        fif.wb_source.destination != '0 &&
        fif.wb_source.destination == fif.registers.rs1;
    assign wb_match_b = fif.wb_source.available &&
        fif.wb_source.destination != '0 &&
        fif.wb_source.destination == fif.registers.rs2;
    assign mem_match_a = fif.mem_source.available &&
        fif.mem_source.destination != '0 &&
        fif.mem_source.destination == fif.registers.rs1;
    assign mem_match_b = fif.mem_source.available &&
        fif.mem_source.destination != '0 &&
        fif.mem_source.destination == fif.registers.rs2;

    always_comb begin : forwardingUnit
        fif.grant_A = '{saved: 1'b1, memory: '0, writeback: '0};
        fif.grant_B = '{saved: 1'b1, memory: '0, writeback: '0};
        if (wb_match_a) begin
            fif.grant_A = '{saved: 1'b0, memory: '0, writeback: 1'b1};
        end
        if (wb_match_b) begin
            fif.grant_B = '{saved: 1'b0, memory: '0, writeback: 1'b1};
        end

        // The younger MEM producer overrides WB. Availability excludes loads
        // whose data cannot be bypassed; their consumers are interlocked.
        if (mem_match_a) begin
            fif.grant_A = '{saved: 1'b0, memory: 1'b1, writeback: '0};
        end
        if (mem_match_b) begin
            fif.grant_B = '{saved: 1'b0, memory: 1'b1, writeback: '0};
        end
    end
endmodule
`endif
