`include "mmio_if.vh"

// Carries one outstanding mmio_if.vh access from the CPU clock domain (cpu,
// clocked by cpu.clk) to the peripheral domain (peripheral, clocked by
// peripheral_clk). A request is captured once, crosses as a toggle plus a
// bundled payload, and its response returns the same way. cpu.ready comes from
// a register. With a device that is ready at once, an access needs its capture
// edge on cpu.clk, four peripheral_clk edges, then four cpu.clk edges, the last
// of which completes it; the host holds the request until then (mmio_if.vh).
// Assert both asynchronous active-low resets together and release each on its
// own clock. Reset discards transport state, including the response to an
// access the device already executed.
module mmio_cdc (
    mmio_if.device cpu,
    input logic peripheral_clk,
    input logic peripheral_n_rst,
    mmio_if.host peripheral
);

    // IDLE captures one request; WAIT_ACK waits for the returned toggle; REPLY
    // exposes the captured response for one CPU completion edge.
    typedef enum logic [1:0] {IDLE, WAIT_ACK, REPLY} cpu_state_t;
    cpu_state_t cpu_state;
    logic request_toggle;
    logic acknowledge_toggle; // unequal toggles identify pending work
    (* ASYNC_REG = "TRUE" *) logic request_meta, request_sync;
    (* ASYNC_REG = "TRUE" *) logic acknowledge_meta, acknowledge_sync;

    // Only the request/acknowledge toggles use two-flop synchronization. The
    // payload bundles settle while their toggles cross, then are captured as
    // a unit. scripts/vivado/mmio_cdc.tcl false-paths each toggle into its
    // first stage and limits each payload path to the shorter of the two
    // clock periods, datapath only.
    logic [104:0] request_payload; // CPU launch bundle; held until the next IDLE capture
    logic [64:0] response_payload; // peripheral completion bundle; held until the next completion
    logic [104:0] destination_request;
    logic [64:0] source_response;
    logic peripheral_active;
    assign cpu.ready = cpu_state == REPLY;

    // Holds the last response between completions; current only in REPLY.
    assign {cpu.error, cpu.read_data} = source_response;
    assign peripheral.clk = peripheral_clk;
    assign peripheral.n_rst = peripheral_n_rst;
    assign peripheral.valid = peripheral_active;
    assign {peripheral.write, peripheral.address, peripheral.write_data,
        peripheral.byte_enable} = destination_request;

    always_ff @(posedge cpu.clk or negedge cpu.n_rst) begin
        if (!cpu.n_rst) begin
            acknowledge_meta <= 0;
            acknowledge_sync <= 0;
            request_toggle <= 0;
            request_payload <= 0;
            source_response <= 0;
            cpu_state <= IDLE;
        end
        else begin
            acknowledge_meta <= acknowledge_toggle;
            acknowledge_sync <= acknowledge_meta;
            case (cpu_state)
                // Capture once and publish a new toggle; the host holds valid
                // and its request through the later REPLY edge.
                IDLE: begin
                    if (cpu.valid) begin
                        request_payload <= {cpu.write, cpu.address, cpu.write_data, cpu.byte_enable};
                        request_toggle <= !request_toggle;
                        cpu_state <= WAIT_ACK;
                    end
                end

                // A matching synchronized acknowledge makes the response
                // bundle safe to sample.
                WAIT_ACK: begin
                    if (acknowledge_sync == request_toggle) begin
                        source_response <= response_payload;
                        cpu_state <= REPLY;
                    end
                end

                REPLY: begin
                    cpu_state <= IDLE;
                end

                default: begin
                    cpu_state <= IDLE;
                end
            endcase
        end
    end

    always_ff @(posedge peripheral_clk or negedge peripheral_n_rst) begin
        if (!peripheral_n_rst) begin
            request_meta <= 0;
            request_sync <= 0;
            acknowledge_toggle <= 0;
            destination_request <= 0;
            response_payload <= 0;
            peripheral_active <= 0;
        end
        else begin
            request_meta <= request_toggle;
            request_sync <= request_meta;

            // A new toggle captures the stable request, then holds device
            // valid and payload through valid && ready on peripheral_clk.
            if (!peripheral_active && request_sync != acknowledge_toggle) begin
                destination_request <= request_payload;
                peripheral_active <= 1;
            end
            else if (peripheral_active && peripheral.ready) begin
                // Capture the response on exactly the device's acceptance edge.
                response_payload <= {peripheral.error, peripheral.read_data};
                acknowledge_toggle <= request_sync;
                peripheral_active <= 0;
            end
        end
    end
endmodule
