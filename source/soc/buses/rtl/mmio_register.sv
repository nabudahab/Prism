`include "mmio_if.vh"

// Registers one outstanding mmio_if.vh access between a host and a device on
// one clock, so no combinational path joins them. host.clk clocks both sides;
// n_rst resets the transport and drives device.n_rst. host.ready comes from a
// register. With a device that is ready at once, an access needs its capture
// edge, the device's completion edge, then the edge that completes it at the
// host, which holds the request until then (mmio_if.vh). Reset discards the
// response to an access the device already executed.
module mmio_register (
    mmio_if.device host,
    input logic n_rst,
    mmio_if.host device
);
    // IDLE captures one request; ACCESS presents it until the device completes;
    // REPLY exposes the captured response for one completion edge.
    typedef enum logic [1:0] {IDLE, ACCESS, REPLY} state_t;
    state_t state;

    assign device.clk = host.clk;
    assign device.n_rst = n_rst;
    assign device.valid = state == ACCESS;
    assign host.ready = state == REPLY;

    always_ff @(posedge host.clk or negedge n_rst) begin
        if (!n_rst) begin
            state <= IDLE;
            device.write <= 1'b0;
            device.address <= '0;
            device.write_data <= '0;
            device.byte_enable <= '0;
            host.error <= 1'b0;
            host.read_data <= '0;
        end
        else begin
            case (state)
                IDLE: begin
                    if (host.valid) begin
                        device.write <= host.write;
                        device.address <= host.address;
                        device.write_data <= host.write_data;
                        device.byte_enable <= host.byte_enable;
                        state <= ACCESS;
                    end
                end

                ACCESS: begin
                    if (device.ready) begin
                        host.error <= device.error;
                        host.read_data <= device.read_data;
                        state <= REPLY;
                    end
                end

                REPLY: begin
                    state <= IDLE;
                end

                default: begin
                    state <= IDLE;
                end
            endcase
        end
    end
endmodule
