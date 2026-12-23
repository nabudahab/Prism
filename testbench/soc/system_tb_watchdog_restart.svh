// CASE="watchdog_restart": UART uploads the SDK application to one of two
// complete SoCs at 25/100 MHz. The uploaded SoC's tiles use the clocks
// TILE_HALF_PS selects and its DMA the clock DMA_HALF_PS selects; the peer SoC's tile runs on clk. Three watchdog intervals check restart/fallback,
// data/BSS initialization, reset cause, preserved UART frames and peer isolation.
// A source reset that interrupts a fourth watchdog sequence, as a UART bridge
// LOAD does, must enter the loader without a restart or a second reset.
// BOOT_ROM_INIT_FILE and WD_PAYLOAD* supply the loader and upload bytes/CRC.
// Run: make sim verification/configs/base_peripherals.toml BENCH=system_tb CASE=watchdog_restart
    localparam string ROM_IMAGE = BOOT_ROM_INIT_FILE;
    localparam string PAYLOAD = WD_PAYLOAD;
    localparam int PAYLOAD_BYTES = WD_PAYLOAD_BYTES;
    localparam logic [31:0] PAYLOAD_CRC = WD_PAYLOAD_CRC;
    localparam time BIT_TIME = 8680ns; // 868 peripheral clocks at 100 MHz
    logic clk = 0;
    logic peripheral_clk = 0;
    logic n_rst = 0;
    logic board_n_rst = 0;
    logic rx = 1;
    wire tx;
    wire [7:0] gpio;
    wire reset_request;
    wire [7:0] peer_gpio;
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
    byte unsigned payload [0:PAYLOAD_BYTES-1];
    int reset_count = 0;
    int entries = 0;
    int divider_writes = 0;
    int restart_entries = 0;
    int interrupted_resets = 0; // reset_count when the source reset asserts
    int cpu_reset_edges = 0;
    int peripheral_reset_edges = 0;
    bit running = 0;
    bit retained_frame_complete = 0;


    always #20 begin
        clk = ~clk;
    end
    always #5 begin
        peripheral_clk = ~peripheral_clk;
    end
`include "system_tb_tile_clocks.svh"
`include "system_tb_dma_clock.svh"
    assign external_bus.ready = 1;
    assign external_bus.error = 1;
    assign external_bus.read_data = 0;
    assign peer_external.ready = 1;
    assign peer_external.error = 1;
    assign peer_external.read_data = 0;

    system #(.MEM_INIT_FILE(""), .BOOT_ROM_INIT_FILE(ROM_IMAGE), .ASYNC_PERIPHERALS(1), .SEPARATE_BOARD_RESET(1),
        .ASYNC_TILES(ASYNC_TILES), .ASYNC_DEVICES(ASYNC_DEVICES)) dut (
        .clk(clk), .n_rst(n_rst), .peripheral_clk(peripheral_clk), .peripheral_n_rst(n_rst),
        .tile_clk(tile_clk), .tile_n_rst({NUM_HARTS{n_rst}}),
        .private_clk({`PRISM_PERIPHERAL_PORTS{dma_clk}}), .private_n_rst({`PRISM_PERIPHERAL_PORTS{n_rst}}),
        .board_n_rst(board_n_rst), .test_port(debug_bus), .halted(), .mmio(external_bus),
        .dbg_addr('0), .dbg_write(1'b0), .dbg_data_in('0), .dbg_data_out(), .RESTART_APPLICATION(1'b0),
`define PRISM_CONNECT_uart_rx rx
`define PRISM_CONNECT_uart_tx tx
`define PRISM_CONNECT_gpio_out gpio
`define PRISM_CONNECT_watchdog_reset_request reset_request
`include "soc_bench_connections.vh"
`undef PRISM_CONNECT_uart_rx
`undef PRISM_CONNECT_uart_tx
`undef PRISM_CONNECT_gpio_out
`undef PRISM_CONNECT_watchdog_reset_request
        .soft_irq(1'b0), .timer_irq(1'b0), .external_irq(1'b0)
    );

    system #(.MEM_INIT_FILE(""), .BOOT_ROM_INIT_FILE(ROM_IMAGE), .ASYNC_PERIPHERALS(1), .SEPARATE_BOARD_RESET(1)) peer (
        .clk(clk), .n_rst(n_rst), .peripheral_clk(peripheral_clk), .peripheral_n_rst(n_rst),
        .board_n_rst(board_n_rst), .test_port(peer_debug), .halted(), .mmio(peer_external),
        .dbg_addr('0), .dbg_write(1'b0), .dbg_data_in('0), .dbg_data_out(), .RESTART_APPLICATION(1'b0),
`define PRISM_CONNECT_gpio_out peer_gpio
`include "soc_bench_connections.vh"
`undef PRISM_CONNECT_gpio_out
        .soft_irq(1'b0), .timer_irq(1'b0), .external_irq(1'b0)
    );

    task automatic expect_cause(input logic [31:0] expected);
        @(negedge clk);
        debug_bus_addr = `BENCH_WATCHDOG_BASE + 32;
        debug_bus_read_enable = 1;
        do begin
            @(negedge clk);
        end while (!debug_complete);
        assert (debug_complete && !debug_error && debug_bus_load == expected) else begin
            $fatal(1, "Watchdog RESET_CAUSE expected=%h observed=%h", expected, debug_bus_load);
        end
        @(posedge clk);
        @(negedge clk);
        debug_bus_read_enable = 0;
    endtask

    task automatic write_watchdog(input int offset, input logic [31:0] value);
        @(negedge clk);
        debug_bus_addr = `BENCH_WATCHDOG_BASE + offset;
        debug_bus_store = value;
        debug_bus_write_enable = 1;
        do begin
            @(negedge clk);
        end while (!debug_complete);
        assert (!debug_error) else begin
            $fatal(1, "Watchdog write error at offset %0d", offset);
        end
        @(posedge clk);
        @(negedge clk);
        debug_bus_write_enable = 0;
    endtask

    task automatic send_byte(input byte unsigned value);
        rx = 0;
        #(BIT_TIME);
        for (int bit_index = 0; bit_index < 8; bit_index++) begin
            rx = value[bit_index];
            #(BIT_TIME);
        end
        rx = 1;
        #(BIT_TIME);
    endtask

    task automatic receive_byte(input byte unsigned expected);
        byte unsigned value;
        @(negedge tx);
        #(BIT_TIME + BIT_TIME/2);
        for (int bit_index = 0; bit_index < 8; bit_index++) begin
            value[bit_index] = tx;
            #(BIT_TIME);
        end
        assert (tx && value == expected) else begin
            $fatal(1, "UART expected %02x received %02x", expected, value);
        end
    endtask

    task automatic send_word(input logic [31:0] value);
        for (int byte_index = 0; byte_index < 4; byte_index++) begin
            send_byte(value[8*byte_index +: 8]);
        end
    endtask

    task automatic synchronize_loader;
        fork
            begin
                send_byte("P");
                send_byte("R");
                send_byte("S");
                send_byte("M");
            end
            begin
                receive_byte("P");
                receive_byte("B");
                receive_byte("L");
                receive_byte("3");
            end
        join
    endtask

    always @(posedge system_tb.watchdog_restart.dut.reset_active) begin
        reset_count++;
        $display("Watchdog reset %0d", reset_count);
        cpu_reset_edges = 0;
        peripheral_reset_edges = 0;
        #1;
        assert (!system_tb.watchdog_restart.dut.cpu_n_rst && !system_tb.watchdog_restart.dut.device_n_rst) else begin
            $fatal(1, "Sequencer failed to assert both resets asynchronously");
        end
    end

    always @(posedge clk) begin
        if (!system_tb.watchdog_restart.dut.cpu_n_rst) begin
            cpu_reset_edges++;
        end
    end

    always @(posedge peripheral_clk) begin
        // The UART reset value is also 868; observing the completed store
        // distinguishes ROM setup from an application inheriting that default.
        // DIVIDER at +0x0c uses the upper word of the aligned beat at +8.
        if (system_tb.watchdog_restart.dut.peripherals.n_rst && system_tb.watchdog_restart.dut.peripherals.valid && system_tb.watchdog_restart.dut.peripherals.ready &&
                !system_tb.watchdog_restart.dut.peripherals.error && system_tb.watchdog_restart.dut.peripherals.write &&
                system_tb.watchdog_restart.dut.peripherals.address == `BENCH_UART_BASE + 8 &&
                system_tb.watchdog_restart.dut.peripherals.byte_enable == 8'hf0 && system_tb.watchdog_restart.dut.peripherals.write_data[63:32] == 868) begin
            divider_writes++;
        end
        if (!system_tb.watchdog_restart.dut.device_n_rst) begin
            peripheral_reset_edges++;
        end
    end

    always @(posedge system_tb.watchdog_restart.dut.cpu_n_rst) begin
        if (running) begin
            assert (clk && cpu_reset_edges >= 3) else begin
                $fatal(1, "CPU reset release lacks three local clocks");
            end
        end
    end

    always @(posedge system_tb.watchdog_restart.dut.device_n_rst) begin
        if (running) begin
            assert (peripheral_clk && peripheral_reset_edges >= 3) else begin
                $fatal(1, "Peripheral reset release lacks three local clocks");
            end
        end
    end

    always @(negedge clk) begin
        if (running) begin
            assert (system_tb.watchdog_restart.peer.cpu_n_rst && system_tb.watchdog_restart.peer.device_n_rst && peer_gpio == 8'ha6) else begin
                $fatal(1, "Watchdog reset escaped its SoC");
            end
            assert (gpio != 8'hee) else begin
                $fatal(1, "Application initialization/cause check failed");
            end
            if (int'(gpio) > entries) begin
                assert (divider_writes == 1) else begin
                    $fatal(1, "Valid restart reprogrammed UART");
                end
                entries = int'(gpio);
            end
            if (system_tb.watchdog_restart.dut.romif.valid && system_tb.watchdog_restart.dut.romif.address == memory_map_pkg::BOOT_ROM_BASE + 32'h40) begin
                restart_entries++;
            end
        end
    end

    initial begin
        logic [7:0] value;
        wait (entries == 2);
        @(negedge tx);
        #9600; // 1.5 bits at DIVIDER=640 and 100 MHz
        for (int bit_index = 0; bit_index < 8; bit_index++) begin
            value[bit_index] = tx;
            #6400;
        end
        assert (tx && value == 8'ha5) else begin
            $fatal(1, "ROM restart corrupted exempt UART frame: %h", value);
        end
        retained_frame_complete = 1;
    end

    initial begin
        $readmemh(PAYLOAD, payload);
        debug_bus_read_enable = 0;
        debug_bus_write_enable = 0;
        debug_bus_addr = 0;
        debug_bus_store = 0;
        peer_debug_read_enable = 0;
        peer_debug_write_enable = 0;
        peer_debug_addr = 0;
        peer_debug_store = 0;
        // Deterministic application-owned scratch; upload leaves this word alone.
        system_tb.watchdog_restart.dut.RAM.poke_word((soc_config_pkg::RAM_BYTES - 4096)/4, 0);
        repeat (5) begin
            @(negedge clk);
        end
        board_n_rst = 1;
        n_rst = 1;
        repeat (8) begin
            @(negedge clk);
        end
        peer_debug_addr = `BENCH_GPIO_A_BASE + 4;
        peer_debug_store = 8'ha6;
        peer_debug_write_enable = 1;
        wait (peer_complete);
        assert (peer_complete && !peer_error) else begin
            $fatal(1, "Peer GPIO setup failed");
        end
        @(posedge clk);
        @(negedge clk);
        peer_debug_write_enable = 0;
        wait (peer_gpio == 8'ha6);
        running = 1;
        #10000;
        $display("UART loader ready; uploading %0d bytes", PAYLOAD_BYTES);
        synchronize_loader();
        fork
            begin
                send_word(PAYLOAD_BYTES);
                send_word(PAYLOAD_CRC);
            end
            receive_byte("H");
        join
        fork
            begin
                for (int i = 0; i < PAYLOAD_BYTES; i++) begin
                    send_byte(payload[i]);
                end
            end
            receive_byte("K");
        join
        $display("UART upload accepted");
        wait (reset_count == 3);
        wait (system_tb.watchdog_restart.dut.cpu_n_rst && system_tb.watchdog_restart.dut.device_n_rst);
        #100000;
        assert (entries == 3 && restart_entries >= 3 && retained_frame_complete && divider_writes == 2 && gpio == 0 &&
                !reset_request) else begin
            $fatal(1, "Restart/fallback entries=%0d redirects=%0d resets=%0d gpio=%h",
                entries, restart_entries, reset_count, gpio);
        end
        synchronize_loader();
        running = 0;
        @(negedge clk);
        n_rst = 0;
        // Reset the CPU before reading the cause; the separate board reset
        // retains RESET_CAUSE while the source reset clears transport.
        repeat (5) begin
            @(negedge clk);
        end
        n_rst = 1;
        wait (system_tb.watchdog_restart.dut.bus_n_rst);
        expect_cause(1);

        write_watchdog(4, 1000); // TIMEOUT: expiry follows the CONTROL write's clock crossing
        write_watchdog(0, 3); // CONTROL.ENABLE and RESET_ENABLE
        wait (reset_request);
        n_rst = 0;
        repeat (5) begin
            @(negedge clk);
        end
        assert (!reset_request) else begin
            $fatal(1, "Source reset left the watchdog request pending");
        end
        interrupted_resets = reset_count;
        n_rst = 1;
        repeat (100) begin
            @(negedge clk);
            assert (reset_count == interrupted_resets && !system_tb.watchdog_restart.dut.restart_redirect_active)
            else begin
                $fatal(1, "Source reset during a watchdog sequence left a reset or restart pending");
            end
        end
        assert (system_tb.watchdog_restart.dut.cpu_n_rst) else begin
            $fatal(1, "CPU reset did not release after the source reset");
        end
        expect_cause(1);
        @(negedge clk);
        board_n_rst = 0;
        n_rst = 0;
        repeat (5) begin
            @(negedge clk);
        end
        board_n_rst = 1;
        n_rst = 1;
        wait (system_tb.watchdog_restart.dut.bus_n_rst);
        expect_cause(0);
        $display("PASS: UART upload, three isolated watchdog resets, ROM restart/fallback, UART divider, fresh data/BSS, cause/W1C and board clear");
        $display("PASS system_tb CASE=watchdog_restart");
        $finish;
    end

    initial begin
        #200000000; // 200 ms includes the 115200-baud application upload
        $fatal(1, "Watchdog restart timeout entries=%0d resets=%0d", entries, reset_count);
    end
