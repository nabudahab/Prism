`include "riscv_pkg.vh"
`include "memory_bus_pkg.vh"
`include "memory_map_pkg.vh"
`include "memory_port_if.vh"
`include "mmio_if.vh"

// Routes fabric and test requests to RAM, ROM or MMIO. Test requests have
// priority when idle. An idle router follows the presented request; the first
// request edge that does not complete it captures the requester and target
// and holds them through completion. RAM and ROM completions reach the
// requester on the target's completion edge, including the first request
// edge. An MMIO reply is captured for the next clk edge, and a rejected
// command completes with error on the edge after capture. Asynchronous
// active-low n_rst clears the selection. The first clk edge after its release
// starts request acceptance.
module system_bus #(parameter bit ENABLE_MMIO = 0) (
    input logic clk,
    input logic n_rst,
    memory_port_if.target fabric,
    memory_port_if.requester physical_ramif,
    memory_port_if.requester romif,
    memory_port_if.target test_port,
    mmio_if.host mmio
);
    import riscv_pkg::*;
    import memory_bus_pkg::*;
    import memory_map_pkg::*;

    typedef enum logic [2:0] {IDLE, RAM, ROM, DEVICE, REJECTED} response_target_t;
    response_target_t response_target; // grant held from capture through completion
    response_target_t beat_target; // source of this edge's response
    logic test_owner;
    logic select_test;
    logic accepting; // n_rst sampled by clk, so reset release reaches no request logic
    logic request_valid;
    memory_operation_t operation;
    word_t address;
    byte_mask_t byte_enable;
    beat_t write_data;
    logic legal;
    logic ram_selected;
    logic rom_selected;
    logic mmio_selected;
    logic complete;
    logic response_error;
    beat_t read_data;
    logic mmio_response_valid;
    logic mmio_response_error;
    beat_t mmio_response_data;

    assign select_test = response_target == IDLE ? test_port.valid : test_owner;
    assign request_valid = accepting && (select_test ? test_port.valid : fabric.valid);
    assign operation = select_test ? test_port.operation : fabric.operation;
    assign address = select_test ? test_port.address : fabric.address;
    assign byte_enable = select_test ? test_port.byte_enable : fabric.byte_enable;
    assign write_data = select_test ? test_port.write_data : fabric.write_data;
    assign legal = address[2:0] == 0 && operation != MEMORY_INVALID;

    address_decode decode (
        .address(address), .target(), .cacheable(), .mmio(mmio_selected),
        .ram_selected(ram_selected), .rom_selected(rom_selected)
    );

    // Capacity-qualified selection precedes subtraction of the physical base.
    assign physical_ramif.valid = request_valid && legal && ram_selected;
    assign physical_ramif.operation = operation;
    assign physical_ramif.address = address - RAM_BASE;
    assign physical_ramif.byte_enable = byte_enable;
    assign physical_ramif.write_data = write_data;

    assign romif.valid = request_valid && legal && rom_selected && operation != MEMORY_WRITE;
    assign romif.operation = operation;
    assign romif.address = address - BOOT_ROM_BASE;
    assign romif.byte_enable = byte_enable;
    assign romif.write_data = write_data;

    assign mmio.clk = clk;
    assign mmio.n_rst = n_rst;
    assign mmio.valid = request_valid && legal && ENABLE_MMIO && mmio_selected &&
        operation != MEMORY_FETCH && !mmio_response_valid;
    assign mmio.write = operation == MEMORY_WRITE;
    assign mmio.address = address;
    assign mmio.write_data = write_data;
    assign mmio.byte_enable = byte_enable;

    always_ff @(posedge clk or negedge n_rst) begin
        if (!n_rst) begin
            accepting <= 1'b0;
        end
        else begin
            accepting <= 1'b1;
        end
    end

    // Save a device reply for the upstream completion edge. Suppress device
    // valid while that reply is pending so consuming operations happen once.
    always_ff @(posedge clk or negedge n_rst) begin
        if (!n_rst) begin
            mmio_response_valid <= 1'b0;
            mmio_response_error <= 1'b0;
            mmio_response_data <= '0;
        end
        else if (mmio_response_valid) begin
            mmio_response_valid <= 1'b0;
        end
        else if (mmio.valid && mmio.ready) begin
            mmio_response_valid <= 1'b1;
            mmio_response_error <= mmio.error;
            mmio_response_data <= mmio.read_data;
        end
    end

    // Capture the grant alongside the target command unless that edge also
    // completes the beat. Clearing it at completion lets the next request use
    // the following edge.
    always_ff @(posedge clk or negedge n_rst) begin
        if (!n_rst) begin
            response_target <= IDLE;
            test_owner <= 1'b0;
        end
        else if (request_valid && complete) begin
            response_target <= IDLE;
        end
        else if (response_target == IDLE && request_valid) begin
            test_owner <= select_test;
            if (physical_ramif.valid) begin
                response_target <= RAM;
            end
            else if (romif.valid) begin
                response_target <= ROM;
            end
            else if (mmio.valid) begin
                response_target <= DEVICE;
            end
            else begin
                response_target <= REJECTED;
            end
        end
    end

    // While idle, the decoded RAM or ROM command selects the response, so a
    // target that completes on its first request edge completes upstream on
    // that edge and performs the access once. MMIO and rejected commands
    // respond from the held grant.
    always_comb begin
        beat_target = response_target;
        if (response_target == IDLE && physical_ramif.valid) begin
            beat_target = RAM;
        end
        else if (response_target == IDLE && romif.valid) begin
            beat_target = ROM;
        end
    end

    always_comb begin
        complete = 1'b0;
        response_error = 1'b0;
        read_data = '0;
        case (beat_target)
            RAM: begin
                complete = physical_ramif.complete;
                response_error = physical_ramif.error;
                read_data = physical_ramif.read_data;
            end

            ROM: begin
                complete = romif.complete;
                response_error = romif.error;
                read_data = romif.read_data;
            end

            DEVICE: begin
                complete = mmio_response_valid;
                response_error = mmio_response_error;
                read_data = mmio_response_data;
            end

            REJECTED: begin
                complete = 1'b1;
                response_error = 1'b1;
            end

            default: begin
            end
        endcase
    end

    assign fabric.complete = !select_test && complete;
    assign fabric.error = fabric.complete && response_error;
    assign fabric.read_data = read_data;
    assign test_port.complete = select_test && complete;
    assign test_port.error = test_port.complete && response_error;
    assign test_port.read_data = read_data;
endmodule
