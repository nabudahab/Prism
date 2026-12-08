// The I2C host and wire-level target check COMMAND.LOAD with its byte lanes, a
// rejected command that leaves TX_DATA unchanged, and the tx_request and
// rx_request levels through a write, a repeated-START read and its consuming
// RX_DATA read. The trial-wide request check compares both levels with BUSY
// and RX_VALID on every edge.
// Run: make sim source/soc/peripherals/i2c/component.toml BENCH=i2c_tb

    localparam logic [31:0] LOAD = 32'h100;

    // Request levels in a settled state, compared with STATUS read beside them.
    task automatic expect_requests(input bit transmit, input bit receive);
        logic [31:0] value;
        read_register(STATUS, value);
        check(tx_request == transmit && rx_request == receive,
              $sformatf("request levels tx=%0d rx=%0d expected tx=%0d rx=%0d status=%08x",
                        tx_request, rx_request, transmit, receive, value));
    endtask

    task automatic dma_tests;
        logic [31:0] value;
        int bytes_before;
        configure_fast();
        registers[8'h30] = 8'h5a;
        expect_requests(1, 0);

        // LOAD supplies the byte that WRITE sends and stays in TX_DATA.
        clear_events();
        write_register(COMMAND, (32'ha4 << 16) | LOAD | START | WRITE);
        check(!tx_request && !rx_request, "a running command lowers both requests");
        finish_command(DONE_EVENT, 1);
        expect_register(TX_DATA, 32'ha4);
        expect_requests(1, 0);

        // Without byte 2 enabled, LOAD has no effect and WRITE sends TX_DATA.
        write_register(TX_DATA, 32'h30);
        clear_events();
        write_register(COMMAND, (32'h55 << 16) | LOAD | WRITE, 4'b0011);
        finish_command(DONE_EVENT, 1);
        expect_register(TX_DATA, 32'h30);
        check(observed_count == 2 && observed_bytes[0] == 8'ha4 && observed_bytes[1] == 8'h30,
              "LOAD bytes on the wires");

        // A rejected command loads nothing.
        bytes_before = observed_count;
        write_register(COMMAND, (32'h77 << 16) | LOAD | WRITE | READ, 4'hf, 1);
        expect_register(TX_DATA, 32'h30);
        check(observed_count == bytes_before, "rejected LOAD command reaches the wires");

        // A received byte lowers tx_request until its consuming read.
        clear_events();
        write_register(COMMAND, (32'ha5 << 16) | LOAD | START | WRITE);
        finish_command(DONE_EVENT, 1);
        clear_events();
        write_register(COMMAND, READ);
        finish_command(DONE_EVENT, 1);
        expect_requests(0, 1);
        read_register(RX_DATA, value, 4'b0010);
        expect_requests(0, 1);
        read_register(RX_DATA, value);
        check(value == 32'h5a, "received register byte");
        expect_requests(1, 0);
        clear_events();
        write_register(COMMAND, READ | NACK | STOP);
        finish_command(DONE_EVENT);
        expect_requests(0, 1);
        read_register(RX_DATA, value);
        expect_requests(1, 0);
    endtask
