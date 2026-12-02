`ifndef PIPELINE_REGISTER_SV
`define PIPELINE_REGISTER_SV
`include "datapath_packets_pkg.vh"

// Rising-edge packet boundary with independent payload capture and occupancy.
// Asynchronous active-low n_rst clears occupancy; payload is valid only when occupied.
module pipeline_register (
    input logic clk,
    input logic n_rst,
    input logic load_enable,
    input core_uarch_pkg::stage_action_t action,
    input datapath_packets_pkg::pipeline_packet_t packet_in,
    output datapath_packets_pkg::pipeline_packet_t packet_out
);
    import core_uarch_pkg::*;

    datapath_packets_pkg::pipeline_packet_t payload;
    logic occupied; // Owns packet_out.valid independently of packet_in.valid.
    always_comb begin
        packet_out = payload;
        packet_out.valid = occupied;
    end
    // A late squash changes occupancy without gating the wide payload load.
    // HOLD may still capture a payload; LOAD without capture requires an
    // already captured packet. The caller coordinates these independent inputs.
    always_ff @(posedge clk) begin
        if (load_enable) begin
            payload <= packet_in;
        end
    end
    always_ff @(posedge clk or negedge n_rst) begin
        if (!n_rst) begin
            occupied <= 1'b0;
        end
        else begin
            case (action)
                STAGE_LOAD: begin
                    occupied <= 1'b1;
                end

                STAGE_INVALIDATE: begin
                    occupied <= 1'b0;
                end

                default: begin
                end
            endcase
        end
    end
endmodule
`endif
