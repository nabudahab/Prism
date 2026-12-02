`include "mmio_if.vh"

// Isolates a device's retained state from its resettable requester. host.n_rst
// resets transport; device_n_rst resets device state. Requests pass directly
// after the first rising host.clk after release; both ports complete together.
// The host holds each request through completion (mmio_if.vh). Reset cancels
// an uncompleted access; completed consuming reads and byte writes persist
// in an exempt device.
module mmio_exempt_adapter (
    mmio_if.device host,
    input logic device_n_rst,
    mmio_if.host device
);
    logic running; // permits forwarding after the reset-release edge

    assign device.clk = host.clk;
    assign device.n_rst = device_n_rst;
    assign device.valid = running && host.valid;
    assign device.write = host.write;
    assign device.address = host.address;
    assign device.write_data = host.write_data;
    assign device.byte_enable = host.byte_enable;
    assign host.ready = running && device.ready;
    assign host.error = device.error;
    assign host.read_data = device.read_data;

    always_ff @(posedge host.clk or negedge host.n_rst) begin
        if (!host.n_rst) begin
            running <= 1'b0;
        end
        else begin
            running <= 1'b1;
        end
    end
endmodule
