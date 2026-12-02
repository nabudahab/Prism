// Default queue and payload sizes, with shortened UART bit periods. One member
// sends an uninterrupted escaped burst with no host commands or competing
// sources. The host checks the complete stream through the framed transport.
// Run: make sim source/system/uart_bridge/component.toml BENCH=prism_uart_bridge_tb
if (1) begin : default_burst
    localparam int BURST_BYTES = 1500;
    logic n_rst = 0;
    logic host_rx = 1;
    wire host_tx;
    logic target_tx = 1;
    wire target_rx;
    wire target_reset;
    wire application_valid;
    logic done = 0;

    prism_uart_bridge #(.TARGETS(1), .DIVIDER(UART_DIVIDER)) dut(
        .clk(clk), .n_rst(n_rst), .cold_n_rst(n_rst),
        .host_rx(host_rx), .host_tx(host_tx),
        .target_tx(target_tx), .target_rx(target_rx),
        .target_reset(target_reset), .application_valid(application_valid)
    );

    `include "uart_bridge_driver.svh"

    initial begin
        repeat (4) @(negedge clk);
        n_rst = 1;
        for (int i = 0; i < BURST_BYTES; i++) begin
            byte unsigned value;
            value = i%2 == 0 ? 8'h7d : 8'h7e;
            target_tx = 0;
            repeat (UART_DIVIDER) @(negedge clk);
            for (int bit_index = 0; bit_index < 8; bit_index++) begin
                target_tx = value[bit_index];
                repeat (UART_DIVIDER) @(negedge clk);
            end
            target_tx = 1;
            repeat (UART_DIVIDER) @(negedge clk);
        end
    end

    initial begin
        byte unsigned opcode;
        byte unsigned sequence_id;
        logic [31:0] mask;
        byte unsigned payload[$];
        int received = 0;
        wait (n_rst);
        while (received < BURST_BYTES) begin
            bridge_read_frame(opcode, sequence_id, mask, payload);
            assert (opcode == 8'h82 && sequence_id == 0 && mask == 1 && payload.size() != 0) else begin
                $fatal(1, "Default queue burst returned a non-BYTES event");
            end
            foreach (payload[i]) begin
                assert (received < BURST_BYTES &&
                        payload[i] == (received%2 == 0 ? 8'h7d : 8'h7e)) else begin
                    $fatal(1, "Default queue burst byte %0d", received);
                end
                received++;
            end
        end
        $display("PASS default bridge queue preserves %0d escaped burst bytes", received);
        done = 1;
    end
end
