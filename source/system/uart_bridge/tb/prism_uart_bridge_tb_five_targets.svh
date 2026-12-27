// Five pin-level targets contend for return bandwidth during a LOAD reset.
// The host checks packet order across wrap, byte integrity and source tags,
// skips the resetting target, and checks its return to service after LOAD.
// Run: make sim source/system/uart_bridge/component.toml BENCH=prism_uart_bridge_tb
if (1) begin : five_targets
    localparam int TARGETS = 5;
    localparam int RESET_TARGET = 2;
    localparam logic [TARGETS-1:0] RESET_MASK = 1 << RESET_TARGET;
    localparam int CHUNK_BYTES = 9; // minimum payload capacity fits the INFO reply
    localparam int BURST_BYTES = CHUNK_BYTES + 2; // leaves target 0 pending after two packets
    // Allow eight fully escaped packets (two flags and up to 2*(10+9) bytes
    // each), plus the target burst and interbyte overhead, during reset.
    localparam int RESET_CLOCKS = 400 * 10 * UART_DIVIDER;
    localparam int RETURN_ORDER[8] = '{0, 1, 3, 4, 0, 1, 3, 0};
    localparam int EXPECTED_BYTES[TARGETS] = '{BURST_BYTES, BURST_BYTES, 0, BURST_BYTES, 1};
    logic n_rst = 0;
    logic host_rx = 1;
    wire host_tx;
    logic [TARGETS-1:0] target_tx = '1;
    wire [TARGETS-1:0] target_reset;
    logic done = 0;

    prism_uart_bridge #(
        .TARGETS(TARGETS), .DIVIDER(UART_DIVIDER), .MAX_PAYLOAD(CHUNK_BYTES),
        .FIFO_DEPTH(16), .RESET_CYCLES(RESET_CLOCKS), .BOOT_DELAY(1)
    ) dut (
        .clk(clk), .n_rst(n_rst), .cold_n_rst(n_rst),
        .host_rx(host_rx), .host_tx(host_tx), .target_tx(target_tx),
        .target_rx(), .target_reset(target_reset), .application_valid()
    );

    `include "uart_bridge_driver.svh"

    function automatic byte unsigned return_byte(input int target, input int index);
        // Distinct target and byte indices occupy the high and low nibbles.
        return {4'(target), 4'(index)};
    endfunction

    task automatic send_return_bytes(input logic [TARGETS-1:0] senders, input int index);
        target_tx = ~senders;
        repeat (UART_DIVIDER) @(negedge clk);
        for (int uart_bit = 0; uart_bit < 8; uart_bit++) begin
            for (int target = 0; target < TARGETS; target++) begin
                byte unsigned value;
                value = return_byte(target, index);
                target_tx[target] = !senders[target] || value[uart_bit];
            end
            repeat (UART_DIVIDER) @(negedge clk);
        end
        target_tx = '1;
        repeat (UART_DIVIDER) @(negedge clk);
    endtask

    initial begin
        byte unsigned opcode;
        byte unsigned sequence_id;
        logic [31:0] mask;
        byte unsigned payload[$];
        byte unsigned empty[$];
        int received[TARGETS] = '{default: 0};

        repeat (4) @(negedge clk);
        n_rst = 1;
        bridge_send_frame(8'h03, 1, 32'(RESET_MASK), empty); // LOAD
        wait (target_reset[RESET_TARGET]);
        @(negedge clk);

        // Target 4 sends one byte. The other live targets build a backlog
        // during the first frame. The final scan has to pass the empty target 4
        // to find target 0. Target 2 drives its pin during reset too.
        send_return_bytes('1, 0);
        for (int index = 1; index < BURST_BYTES; index++) begin
            send_return_bytes(5'b01111, index);
        end

        foreach (RETURN_ORDER[packet]) begin
            int target;
            target = RETURN_ORDER[packet];
            bridge_read_frame(opcode, sequence_id, mask, payload);
            if (opcode !== 8'h82 || sequence_id !== 0 || mask !== (32'b1 << target) ||
                payload.size() == 0 || target_reset !== RESET_MASK) begin
                $fatal(1, "Five-target packet %0d expected target %0d during LOAD, got opcode %h mask %h reset %b",
                    packet, target, opcode, mask, target_reset);
            end
            foreach (payload[index]) begin
                if (payload[index] !== return_byte(target, received[target])) begin
                    $fatal(1, "Five-target target %0d byte %0d got %h", target, received[target], payload[index]);
                end
                received[target]++;
            end
        end
        foreach (received[target]) begin
            if (received[target] != EXPECTED_BYTES[target]) begin
                $fatal(1, "Five-target target %0d received %0d bytes, expected %0d",
                    target, received[target], EXPECTED_BYTES[target]);
            end
        end

        bridge_read_frame(opcode, sequence_id, mask, payload);
        if (opcode !== 8'h80 || sequence_id !== 1 || mask !== 32'(RESET_MASK) ||
            payload.size() != 1 || payload[0] !== 0 || target_reset !== '0) begin
            $fatal(1, "Five-target LOAD reply mismatch: opcode %h sequence %h mask %h", opcode, sequence_id, mask);
        end

        send_return_bytes(RESET_MASK, BURST_BYTES);
        bridge_read_frame(opcode, sequence_id, mask, payload);
        if (opcode !== 8'h82 || sequence_id !== 0 || mask !== 32'(RESET_MASK) ||
            payload.size() != 1 || payload[0] !== return_byte(RESET_TARGET, BURST_BYTES)) begin
            $fatal(1, "Five-target target %0d failed to return its byte after reset", RESET_TARGET);
        end
        $display("PASS five-target return arbitration, wrap and reset");
        done = 1;
    end
end
