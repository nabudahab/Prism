// CASE="watchdog_exempt": two debug-owned SoCs check reset isolation,
// exempt UART/GPIO/timer state, interrupted MMIO and stopped-CPU acknowledgment.
// Trials 0/1 use WD_CPU_HALF/5-ns CPU half periods; peripherals use 5 ns.
// Run: make sim verification/configs/base_peripherals.toml BENCH=system_tb CASE=watchdog_exempt
    int cpu_half = WD_CPU_HALF;
    logic clk = 0;
    logic peripheral_clk = 0;
    logic board_n_rst = 0;
    bit pause_cpu = 0;
    wire [7:0] gpio_out;
    wire [7:0] gpio_b_out;
    wire [7:0] peer_gpio;
    wire uart_tx;
    memory_port_if debug_bus();
    logic debug_bus_read_enable;
    logic debug_bus_write_enable;
    logic [31:0] debug_bus_addr;
    logic [31:0] debug_bus_store;
    wire [31:0] debug_bus_load;
    assign debug_bus.valid = debug_bus_read_enable || debug_bus_write_enable;
    assign debug_bus.operation = debug_bus_write_enable ? memory_bus_pkg::MEMORY_WRITE : memory_bus_pkg::MEMORY_READ;
    assign debug_bus.address = debug_bus_addr & 32'hffff_fff8;
    assign debug_bus.write_data = {debug_bus_store, debug_bus_store};
    assign debug_bus.byte_enable = test_word_lanes(debug_bus_addr);
    assign debug_bus_load = test_read_word(debug_bus_addr, debug_bus.read_data);
    wire debug_complete = debug_bus.complete;
    wire debug_error = debug_bus.error;

    memory_port_if peer_debug();
    logic peer_debug_read_enable;
    logic peer_debug_write_enable;
    logic [31:0] peer_debug_addr;
    logic [31:0] peer_debug_store;
    wire [31:0] peer_debug_load;
    assign peer_debug.valid = peer_debug_read_enable || peer_debug_write_enable;
    assign peer_debug.operation = peer_debug_write_enable ? memory_bus_pkg::MEMORY_WRITE : memory_bus_pkg::MEMORY_READ;
    assign peer_debug.address = peer_debug_addr & 32'hffff_fff8;
    assign peer_debug.write_data = {peer_debug_store, peer_debug_store};
    assign peer_debug.byte_enable = test_word_lanes(peer_debug_addr);
    assign peer_debug_load = test_read_word(peer_debug_addr, peer_debug.read_data);
    wire peer_complete = peer_debug.complete;
    wire peer_error = peer_debug.error;

    mmio_if external_bus();
    mmio_if peer_external();
    logic [31:0] value;
    logic [63:0] timer_before;
    logic [63:0] timer_after;
    int sequences = 0;
    bit check_gpio = 0;
    bit running = 0;
    int assertion_edges = 0;

    always begin
        #(cpu_half);
        if (!pause_cpu) begin
            clk = !clk;
        end
    end
    always #5 begin
        peripheral_clk = !peripheral_clk;
    end
    assign external_bus.ready = 1;
    assign external_bus.error = 1;
    assign external_bus.read_data = 0;
    assign peer_external.ready = 1;
    assign peer_external.error = 1;
    assign peer_external.read_data = 0;

    system #(.MEM_INIT_FILE(""), .ASYNC_PERIPHERALS(1), .SEPARATE_BOARD_RESET(1)) dut (
        .clk(clk), .n_rst(board_n_rst), .peripheral_clk(peripheral_clk),
        .peripheral_n_rst(board_n_rst), .board_n_rst(board_n_rst),
        .test_port(debug_bus), .halted(), .mmio(external_bus), .dbg_addr('0), .dbg_write(1'b0), .dbg_data_in('0), .dbg_data_out(),
`define PRISM_CONNECT_gpio_out gpio_out
`define PRISM_CONNECT_gpio_b_out gpio_b_out
`define PRISM_CONNECT_uart_tx uart_tx
`include "soc_bench_connections.vh"
`undef PRISM_CONNECT_gpio_out
`undef PRISM_CONNECT_gpio_b_out
`undef PRISM_CONNECT_uart_tx
        .RESTART_APPLICATION(1'b0), .soft_irq(1'b0), .timer_irq(1'b0), .external_irq(1'b0)
    );
    system #(.MEM_INIT_FILE(""), .ASYNC_PERIPHERALS(1), .SEPARATE_BOARD_RESET(1)) peer (
        .clk(clk), .n_rst(board_n_rst), .peripheral_clk(peripheral_clk),
        .peripheral_n_rst(board_n_rst), .board_n_rst(board_n_rst),
        .test_port(peer_debug), .halted(), .mmio(peer_external), .dbg_addr('0), .dbg_write(1'b0), .dbg_data_in('0), .dbg_data_out(),
`define PRISM_CONNECT_gpio_out peer_gpio
`include "soc_bench_connections.vh"
`undef PRISM_CONNECT_gpio_out
        .RESTART_APPLICATION(1'b0), .soft_irq(1'b0), .timer_irq(1'b0), .external_irq(1'b0)
    );

    task automatic access(input bit write_access, input logic [31:0] address,
        input logic [31:0] data, output logic [31:0] result);
        wait (system_tb.watchdog_exempt.dut.cpu_n_rst);
        @(negedge clk);
        debug_bus_addr = address;
        debug_bus_store = data;
        debug_bus_write_enable = write_access;
        debug_bus_read_enable = !write_access;
        do begin
            @(negedge clk);
        end while (!debug_complete);
        assert (debug_complete && !debug_error) else begin
            $fatal(1, "MMIO error address=%h", address);
        end
        result = debug_bus_load;
        @(negedge clk);
        debug_bus_write_enable = 0;
        debug_bus_read_enable = 0;
    endtask

    task automatic write32(input logic [31:0] address, input logic [31:0] data);
        logic [31:0] ignored;
        access(1, address, data, ignored);
    endtask

    task automatic expect32(input logic [31:0] address, input logic [31:0] expected);
        logic [31:0] result;
        access(0, address, 0, result);
        assert (result == expected) else begin
            $fatal(1, "Read address=%h expected=%h got=%h", address, expected, result);
        end
    endtask

    task automatic wait_expired;
        logic [31:0] status;
        do begin
            access(0, `BENCH_WATCHDOG_BASE + 20, 0, status);
        end while (!status[1]);
    endtask

    // The one-millisecond trial bound keeps MTIME_HIGH stable during this pair.
    task automatic read_timer(output logic [63:0] ticks);
        logic [31:0] low_word;
        logic [31:0] high_word;
        access(0, `BENCH_TIMER_BASE, 0, low_word);
        access(0, `BENCH_TIMER_BASE + 4, 0, high_word);
        ticks = {high_word, low_word};
    endtask

    task automatic exempt_block(input int bit_index);
        logic [31:0] result;
        logic [31:0] address;
        address = `BENCH_WATCHDOG_BASE + 36 + 4 * 32'(bit_index / 32);
        access(0, address, 0, result);
        write32(address, result | (32'd1 << (bit_index % 32)));
    endtask

    task automatic cold_reset;
        running = 0;
        check_gpio = 0;
        debug_bus_write_enable = 0;
        debug_bus_read_enable = 0;
        board_n_rst = 0;
        repeat (5) begin
            @(negedge clk);
        end
        board_n_rst = 1;
        wait (system_tb.watchdog_exempt.dut.cpu_n_rst && system_tb.watchdog_exempt.peer.cpu_n_rst);
        @(negedge clk);
        peer_debug_addr = `BENCH_GPIO_A_BASE + 4;
        peer_debug_store = 8'ha6;
        peer_debug_write_enable = 1;
        wait (peer_complete);
        assert (!peer_error) else begin
            $fatal(1, "Peer GPIO setup failed");
        end
        @(posedge clk);
        @(negedge clk);
        peer_debug_write_enable = 0;
        running = 1;
    endtask

    task automatic receive_frame(input logic [7:0] expected);
        logic [7:0] received;
        @(negedge uart_tx);
        #960; // 1.5 bits at DIVIDER=64 and 100 MHz
        for (int bit_index = 0; bit_index < 8; bit_index++) begin
            received[bit_index] = uart_tx;
            #640; // one bit at DIVIDER=64
        end
        assert (received == expected && uart_tx) else begin
            $fatal(1, "Retained UART frame expected=%h got=%h stop=%b", expected, received, uart_tx);
        end
    endtask

    always @(posedge system_tb.watchdog_exempt.dut.reset_active) begin
        sequences++;
        assertion_edges = 0;
        #1;
        assert (!system_tb.watchdog_exempt.dut.cpu_n_rst && !system_tb.watchdog_exempt.dut.device_n_rst && !system_tb.watchdog_exempt.dut.bus_n_rst) else begin
            $fatal(1, "Reset assertion failed");
        end
    end
    always @(posedge peripheral_clk) begin
        if (system_tb.watchdog_exempt.dut.reset_active) begin
            assertion_edges++;
        end
    end
    always @(negedge system_tb.watchdog_exempt.dut.reset_active) begin
        if (running) begin
            assert (assertion_edges >= 4) else begin
                $fatal(1, "Sequencer released before its minimum assertion hold");
            end
        end
    end
    always @(posedge system_tb.watchdog_exempt.dut.cpu_n_rst) begin
        #1;
        assert (&system_tb.watchdog_exempt.dut.reset_released && system_tb.watchdog_exempt.dut.device_n_rst && system_tb.watchdog_exempt.dut.bus_n_rst && system_tb.watchdog_exempt.dut.fabric_n_rst) else begin
            $fatal(1, "CPU released before a target");
        end
    end
    always @(negedge peripheral_clk) begin
        if (running) begin
            assert (system_tb.watchdog_exempt.peer.cpu_n_rst && system_tb.watchdog_exempt.peer.device_n_rst && peer_gpio == 8'ha6) else begin
                $fatal(1, "Reset escaped its SoC");
            end
        end
        if (check_gpio) begin
            assert (gpio_out == 8'h5a) else begin
                $fatal(1, "Exempt GPIO output changed during reset");
            end
        end
    end

    task automatic run_trial;
        sequences = 0;
        debug_bus_addr = 0;
        debug_bus_store = 0;
        debug_bus_read_enable = 0;
        debug_bus_write_enable = 0;
        peer_debug_addr = 0;
        peer_debug_store = 0;
        peer_debug_read_enable = 0;
        peer_debug_write_enable = 0;
        cold_reset();
        write32(`BENCH_WATCHDOG_BASE + 24, 2);
        write32(`BENCH_WATCHDOG_BASE + 4, 40);
        write32(`BENCH_WATCHDOG_BASE, 1);
        wait_expired();
        expect32(`BENCH_WATCHDOG_BASE + 28, 2);
        expect32(`BENCH_IRQ_BASE, `BENCH_IRQ_WATCHDOG_MASK);
        assert (system_tb.watchdog_exempt.dut.cpu_n_rst && !system_tb.watchdog_exempt.dut.soc_reset_request && sequences == 0) else begin
            $fatal(1, "Interrupt-only expiry reset the SoC or lost its event");
        end
        // Leave time for status reads and W1C across the MMIO clock crossing.
        write32(`BENCH_WATCHDOG_BASE + 4, 1000);
        write32(`BENCH_WATCHDOG_BASE + 16, 32'h51f15eed); // FEED.KEY
        expect32(`BENCH_WATCHDOG_BASE + 20, 1);
        expect32(`BENCH_WATCHDOG_BASE + 28, 2);
        write32(`BENCH_WATCHDOG_BASE + 28, 2);
        wait_expired();
        expect32(`BENCH_WATCHDOG_BASE + 28, 2);
        write32(`BENCH_WATCHDOG_BASE + 28, 2);
        write32(`BENCH_WATCHDOG_BASE, 1);
        expect32(`BENCH_WATCHDOG_BASE + 20, 1);
        wait_expired();
        expect32(`BENCH_WATCHDOG_BASE + 28, 2);
        assert (system_tb.watchdog_exempt.dut.cpu_n_rst && !system_tb.watchdog_exempt.dut.soc_reset_request && sequences == 0) else begin
            $fatal(1, "Interrupt-only rearm reset the SoC");
        end
        $display("PASS: interrupt-only expiry, FEED/ENABLE rearm, W1C and repeated expiry");

        cold_reset();
        for (int word_index = 0; word_index < `PRISM_WATCHDOG_EXEMPT_WORDS; word_index++) begin
            expect32(`BENCH_WATCHDOG_BASE + 36 + 4 * 32'(word_index), 0);
        end
        exempt_block(int'(`BENCH_EXEMPT_GPIO_A));
        exempt_block(int'(`BENCH_EXEMPT_UART));
        exempt_block(int'(`BENCH_EXEMPT_TIMER));
        write32(`BENCH_GPIO_A_BASE + 4, 8'h5a);
        if (`BENCH_HAS_GPIO_B) begin
            write32(`BENCH_GPIO_B_BASE + 4, 8'hcc);
        end
        write32(`BENCH_UART_BASE + 12, 64);
        write32(`BENCH_UART_BASE + 16, 2);
        write32(`BENCH_WATCHDOG_BASE + 4, 200);
        read_timer(timer_before);
        check_gpio = 1;
        fork
            receive_frame(8'ha5);
            begin
                write32(`BENCH_UART_BASE, 8'ha5);
                write32(`BENCH_WATCHDOG_BASE, 3);
                // The second TX waits behind the active frame. Reset cancels it.
                @(negedge clk);
                debug_bus_addr = `BENCH_UART_BASE;
                debug_bus_store = 8'hff;
                debug_bus_write_enable = 1;
                wait (system_tb.watchdog_exempt.dut.peripherals.valid && !system_tb.watchdog_exempt.dut.peripherals.ready);
                wait (system_tb.watchdog_exempt.dut.soc_reset_request);
                pause_cpu = 1;
                wait (system_tb.watchdog_exempt.dut.reset_active);
                debug_bus_write_enable = 0;
                #300;
                assert (system_tb.watchdog_exempt.dut.soc_reset_request && system_tb.watchdog_exempt.dut.reset_active && !system_tb.watchdog_exempt.dut.reset_acknowledge) else begin
                    $fatal(1, "Request cleared before stopped CPU domain acknowledged");
                end
                pause_cpu = 0;
                wait (system_tb.watchdog_exempt.dut.cpu_n_rst);
                expect32(`BENCH_WATCHDOG_BASE + 32, 1);
                expect32(`BENCH_UART_BASE + 12, 64);
                if (`BENCH_HAS_GPIO_B) begin
                    expect32(`BENCH_GPIO_B_BASE + 4, 0);
                end
                read_timer(timer_after);
                assert (timer_after > timer_before + 200) else begin
                    $fatal(1, "Exempt timer stopped or reset");
                end
                for (int word_index = 0; word_index < `PRISM_WATCHDOG_EXEMPT_WORDS; word_index++) begin
                    assert (system_tb.watchdog_exempt.dut.watchdog_exempt[word_index] == system_tb.watchdog_exempt.dut.exempt_snapshot[word_index]) else begin
                        $fatal(1, "EXEMPT lost during watchdog reset");
                    end
                end
            end
        join
        do begin
            access(0, `BENCH_UART_BASE + 8, 0, value);
        end while (!value[0]); // STATUS.TX_READY follows the complete stop bit.
        expect32(`BENCH_IRQ_BASE, `BENCH_IRQ_UART_MASK);
        expect32(`BENCH_IRQ_BASE + 4, 0);
        fork
            receive_frame(8'h55);
            write32(`BENCH_UART_BASE, 8'h55);
        join
        $display("PASS: exempt UART configuration/frames, GPIO pins, timer continuity, aborted TX and next access");
        $display("PASS: request holds for both domains; CPU releases last; EXEMPT survives; peer stays running");

        check_gpio = 0;
        // Clear all exemptions and interrupt a busy UART access again.
        for (int word_index = 0; word_index < `PRISM_WATCHDOG_EXEMPT_WORDS; word_index++) begin
            write32(`BENCH_WATCHDOG_BASE + 36 + 4 * 32'(word_index), 0);
        end
        write32(`BENCH_WATCHDOG_BASE + 4, 200);
        write32(`BENCH_UART_BASE, 8'h11);
        write32(`BENCH_WATCHDOG_BASE, 3);
        @(negedge clk);
        debug_bus_addr = `BENCH_UART_BASE;
        debug_bus_store = 8'hff;
        debug_bus_write_enable = 1;
        wait (system_tb.watchdog_exempt.dut.peripherals.valid && !system_tb.watchdog_exempt.dut.peripherals.ready);
        wait (system_tb.watchdog_exempt.dut.reset_active);
        debug_bus_write_enable = 0;
        wait (system_tb.watchdog_exempt.dut.cpu_n_rst);
        expect32(`BENCH_UART_BASE + 12, 868);
        expect32(`BENCH_GPIO_A_BASE + 4, 0);
        $display("PASS: nonexempt in-flight access aborts and next access completes with reset state");
        cold_reset();
        for (int word_index = 0; word_index < `PRISM_WATCHDOG_EXEMPT_WORDS; word_index++) begin
            expect32(`BENCH_WATCHDOG_BASE + 36 + 4 * 32'(word_index), 0);
        end
        expect32(`BENCH_WATCHDOG_BASE + 32, 0);
        $display("PASS: board reset clears EXEMPT and RESET_CAUSE; words=%0d CPU_HALF=%0d",
            `PRISM_WATCHDOG_EXEMPT_WORDS, cpu_half);
    endtask

    initial begin
        for (int trial = 0; trial < 2; trial++) begin
            cpu_half = trial == 0 ? WD_CPU_HALF : 5;
            run_trial();
        end
        $display("PASS system_tb CASE=watchdog_exempt");
        $finish;
    end
    initial begin
        #1000000; // 1 ms bounds all register and UART trials
        $fatal(1, "Watchdog exemption bench timeout sequences=%0d", sequences);
    end
