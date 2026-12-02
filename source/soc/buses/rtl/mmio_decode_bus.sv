`include "mmio_if.vh"

// Decode one outstanding mmio_if.vh beat to a device or external fallback.
// BASES/SIZES give disjoint byte extents; zero size disables a slot and
// ENABLE_INTERNAL=0 disables all slots. The selected 32-bit half chooses the
// window; devices receive the original fields and validate lane masks.
// Device completion captures ready/error/data on bus.clk; the host consumes
// that registered response on the following edge. Suppressing device valid
// during the reply makes each register operation occur once. All ports share
// bus.clk and asynchronous active-low bus.n_rst. With ENABLE_EXTERNAL=0,
// unmapped requests capture an error response on their first edge.
module mmio_decode_bus #(
    parameter int NUM_DEVICES = 0,
    localparam int PORTS = NUM_DEVICES > 0 ? NUM_DEVICES : 1,
    parameter logic [PORTS-1:0][31:0] BASES = '0,
    parameter logic [PORTS-1:0][31:0] SIZES = '0,
    parameter bit ENABLE_INTERNAL = 1,
    parameter bit ENABLE_EXTERNAL = 0
) (
    mmio_if.device bus,
    mmio_if.host downstream[PORTS],
    mmio_if.host external_bus
);
    logic response_valid;
    logic response_error;
    logic [63:0] response_data;
    logic selected_ready;
    logic selected_error;
    logic [63:0] selected_data;
    logic [32:0] decode_address;
    logic [PORTS-1:0] selected;
    logic [PORTS-1:0] device_ready;
    logic [PORTS-1:0] device_error;
    logic [63:0] device_read_data[PORTS];

    // An enabled upper half selects offset +4 even for a malformed mixed-half
    // mask. The selected device receives the original fields and checks them.
    assign decode_address = {1'b0, bus.address[31:3], 3'b0} +
        ((|bus.byte_enable[7:4]) ? 33'd4 : 33'd0);
    for (genvar device = 0; device < PORTS; device++) begin : devices
        assign selected[device] = ENABLE_INTERNAL && device < NUM_DEVICES &&
            SIZES[device] != 0 && decode_address >= {1'b0, BASES[device]} &&
            decode_address < ({1'b0, BASES[device]} + {1'b0, SIZES[device]});
        assign downstream[device].clk = bus.clk;
        assign downstream[device].n_rst = bus.n_rst;
        assign downstream[device].valid = bus.valid && !response_valid && selected[device];
        assign downstream[device].write = bus.write;
        assign downstream[device].address = bus.address;
        assign downstream[device].write_data = bus.write_data;
        assign downstream[device].byte_enable = bus.byte_enable;
        assign device_ready[device] = downstream[device].ready;
        assign device_error[device] = downstream[device].error;
        assign device_read_data[device] = downstream[device].read_data;
    end

    // Internal windows win over the optional external fallback.
    assign external_bus.clk = bus.clk;
    assign external_bus.n_rst = bus.n_rst;
    assign external_bus.valid = bus.valid && !response_valid && ENABLE_EXTERNAL && !(|selected);
    assign external_bus.write = bus.write;
    assign external_bus.address = bus.address;
    assign external_bus.write_data = bus.write_data;
    assign external_bus.byte_enable = bus.byte_enable;

    // Only the capture side sees live decode and device response fields.
    always_comb begin
        selected_ready = 1'b1;
        selected_error = 1'b1;
        selected_data = '0;
        if (|selected) begin
            for (int device = 0; device < PORTS; device++) begin
                if (selected[device]) begin
                    selected_ready = device_ready[device];
                    selected_error = device_error[device];
                    selected_data = device_read_data[device];
                end
            end
        end
        else if (ENABLE_EXTERNAL) begin
            selected_ready = external_bus.ready;
            selected_error = external_bus.error;
            selected_data = external_bus.read_data;
        end
    end

    assign bus.ready = response_valid;
    assign bus.error = response_error;
    assign bus.read_data = response_data;

    always_ff @(posedge bus.clk or negedge bus.n_rst) begin
        if (!bus.n_rst) begin
            response_valid <= 1'b0;
            response_error <= 1'b0;
            response_data <= '0;
        end
        else if (response_valid) begin
            response_valid <= 1'b0;
        end
        else if (bus.valid && selected_ready) begin
            response_valid <= 1'b1;
            response_error <= selected_error;
            response_data <= selected_data;
        end
    end
endmodule
