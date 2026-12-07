// Shared debug-host fixture for the system_tb peripheral_<device> cases: a complete
// SoC with digital pad models and CPU/peripheral clocks at 25/100 MHz. Local request
// variables drive the SoC test_port (memory_port_if.vh), which the idle system_bus
// router serves before CPU fabric requests. Device IRQ checks observe the CPU-domain
// level.
// Each scenario supplies a task in this scope. Select one after the SoC's CPU and
// device resets release; the remaining scenarios share this DUT but do not run.
// Run: make sim verification/configs/base_peripherals.toml BENCH=system_tb
    logic clk = 1'b0;
    logic peripheral_clk = 1'b0;
    logic n_rst = 1'b0;
    always #20 begin
        clk = ~clk;
    end
    always #5 begin
        peripheral_clk = ~peripheral_clk;
    end

    memory_port_if debug_bus();
    mmio_if external_bus();
    logic debug_control;
    logic debug_read_enable;
    logic debug_write_enable;
    logic [31:0] debug_address;
    logic [31:0] debug_write_data;
    wire [31:0] debug_read_data = test_read_word(debug_address, debug_bus.read_data);
    wire debug_complete = debug_bus.complete;
    wire debug_error = debug_bus.error;

    assign debug_bus.valid = debug_control && (debug_read_enable || debug_write_enable);
    assign debug_bus.operation = debug_write_enable ? memory_bus_pkg::MEMORY_WRITE : memory_bus_pkg::MEMORY_READ;
    assign debug_bus.address = debug_address & 32'hffff_fff8;
    assign debug_bus.write_data = {debug_write_data, debug_write_data};
    assign debug_bus.byte_enable = test_word_lanes(debug_address);

    int access_limit = 1000; // CPU edges allowed per debug request
    logic [15:0] adc_sample = 16'b0;
    logic [4:0] adc_sample_channel = 5'b0;
    logic adc_sample_valid = 1'b0;
    logic adc_enable;
    logic [4:0] adc_channel_select;
    logic watchdog_reset_request;
    logic [3:0] qspi_dq_in = 4'b0;
    logic [3:0] qspi_dq_out;
    logic [3:0] qspi_dq_oe;
    wire i2c_scl_in;
    wire i2c_sda_in;
    logic i2c_peer_scl_low = 1'b0;
    logic i2c_peer_sda_low = 1'b0;
    logic i2c_scl_low;
    logic i2c_sda_low;
    logic spi_sck;
    logic spi_cs_n;
    logic [7:0] external_a = 8'ha6;
    logic [7:0] external_b = 8'h59;
    wire [7:0] value_a;
    wire [7:0] enable_a;
    wire [7:0] value_b;
    wire [7:0] enable_b;
    wire [7:0] input_a = (value_a & enable_a) | (external_a & ~enable_a);
    wire [7:0] input_b = (value_b & enable_b) | (external_b & ~enable_b);
    wire [31:0] pwm_out;
    wire [31:0] pwm_oe;

    // Wired-AND pad levels include controller and test-target drive-low requests.
    assign i2c_scl_in = !(i2c_scl_low || i2c_peer_scl_low);
    assign i2c_sda_in = !(i2c_sda_low || i2c_peer_sda_low);

    assign external_bus.ready = 1'b1;
    assign external_bus.error = 1'b1;
    assign external_bus.read_data = 64'b0;

    system #(.MEM_INIT_FILE(""), .BOOT_ROM_INIT_FILE(""),
        .ASYNC_PERIPHERALS(1)) dut (
        .clk(clk), .n_rst(n_rst), .peripheral_clk(peripheral_clk),
        .peripheral_n_rst(n_rst), .test_port(debug_bus), .halted(), .mmio(external_bus),
        .dbg_addr('0), .dbg_write(1'b0), .dbg_data_in('0), .dbg_data_out(),
`define PRISM_CONNECT_spi_sck spi_sck
`define PRISM_CONNECT_spi_cs_n spi_cs_n
`define PRISM_CONNECT_gpio_in input_a
`define PRISM_CONNECT_gpio_out value_a
`define PRISM_CONNECT_gpio_oe enable_a
`define PRISM_CONNECT_gpio_b_in input_b
`define PRISM_CONNECT_gpio_b_out value_b
`define PRISM_CONNECT_gpio_b_oe enable_b
`define PRISM_CONNECT_pwm_out pwm_out
`define PRISM_CONNECT_pwm_oe pwm_oe
`define PRISM_CONNECT_i2c_scl_in i2c_scl_in
`define PRISM_CONNECT_i2c_sda_in i2c_sda_in
`define PRISM_CONNECT_i2c_scl_low i2c_scl_low
`define PRISM_CONNECT_i2c_sda_low i2c_sda_low
`define PRISM_CONNECT_qspi_dq_in qspi_dq_in
`define PRISM_CONNECT_qspi_dq_out qspi_dq_out
`define PRISM_CONNECT_qspi_dq_oe qspi_dq_oe
`define PRISM_CONNECT_watchdog_reset_request watchdog_reset_request
`define PRISM_CONNECT_adc_sample adc_sample
`define PRISM_CONNECT_adc_sample_channel adc_sample_channel
`define PRISM_CONNECT_adc_sample_valid adc_sample_valid
`define PRISM_CONNECT_adc_enable adc_enable
`define PRISM_CONNECT_adc_channel_select adc_channel_select
`include "soc_bench_connections.vh"
`undef PRISM_CONNECT_spi_sck
`undef PRISM_CONNECT_spi_cs_n
`undef PRISM_CONNECT_gpio_in
`undef PRISM_CONNECT_gpio_out
`undef PRISM_CONNECT_gpio_oe
`undef PRISM_CONNECT_gpio_b_in
`undef PRISM_CONNECT_gpio_b_out
`undef PRISM_CONNECT_gpio_b_oe
`undef PRISM_CONNECT_pwm_out
`undef PRISM_CONNECT_pwm_oe
`undef PRISM_CONNECT_i2c_scl_in
`undef PRISM_CONNECT_i2c_sda_in
`undef PRISM_CONNECT_i2c_scl_low
`undef PRISM_CONNECT_i2c_sda_low
`undef PRISM_CONNECT_qspi_dq_in
`undef PRISM_CONNECT_qspi_dq_out
`undef PRISM_CONNECT_qspi_dq_oe
`undef PRISM_CONNECT_watchdog_reset_request
`undef PRISM_CONNECT_adc_sample
`undef PRISM_CONNECT_adc_sample_channel
`undef PRISM_CONNECT_adc_sample_valid
`undef PRISM_CONNECT_adc_enable
`undef PRISM_CONNECT_adc_channel_select
        .soft_irq(1'b0), .timer_irq(1'b0), .external_irq(1'b0),
        .RESTART_APPLICATION(1'b0)
    );

    task automatic access(input bit write_access, input logic [31:0] address,
        input logic [31:0] value, output logic [31:0] response,
        input bit expected_error = 1'b0);
        @(negedge clk);
        debug_address = address;
        debug_write_data = value;
        debug_write_enable = write_access;
        debug_read_enable = !write_access;
        #1;
        for (int cycle = 0; cycle < access_limit &&
            !debug_complete; cycle++) begin
            @(negedge clk);
            #1;
        end
        assert (debug_complete && debug_error == expected_error) else begin
            $fatal(1, "System completion/error at %08x", address);
        end
        response = debug_read_data;
        @(posedge clk);
        #1;
        @(negedge clk);
        debug_write_enable = 1'b0;
        debug_read_enable = 1'b0;
    endtask

    task automatic write32(input logic [31:0] address,
        input logic [31:0] value, input bit expected_error = 1'b0);
        logic [31:0] ignored;
        access(1'b1, address, value, ignored, expected_error);
    endtask

    task automatic read32(input logic [31:0] address,
        output logic [31:0] response, input bit expected_error = 1'b0);
        access(1'b0, address, 32'b0, response, expected_error);
    endtask

    task automatic expect32(input logic [31:0] address,
        input logic [31:0] expected, input bit expected_error = 1'b0);
        logic [31:0] response;
        read32(address, response, expected_error);
        assert (expected_error || response === expected) else begin
            $fatal(1, "Read %08x returned %08x expected %08x", address, response, expected);
        end
    endtask

    initial begin
        string selection;
        selection = CASE;
        if (CASE == "peripheral") begin
            if (!$value$plusargs("case=%s", selection)) begin
                $fatal(1, "Select a peripheral scenario with +case=<name>");
            end
        end
        debug_control = 1'b0;
        debug_read_enable = 1'b0;
        debug_write_enable = 1'b0;
        debug_address = 32'b0;
        debug_write_data = 32'b0;
        repeat (4) begin
            @(negedge clk);
        end
        debug_control = 1'b1;
        n_rst = 1'b1;
        wait (dut.cpu_n_rst && dut.device_n_rst);
        case (selection)
            "peripheral_adc": begin
                run_adc();
            end

            "peripheral_dma": begin
                run_dma();
            end

            "peripheral_gpio_single": begin
                run_gpio_single();
            end

            "peripheral_gpio": begin
                run_gpio();
            end

            "peripheral_i2c": begin
                run_i2c();
            end

            "peripheral_pwm": begin
                run_pwm();
            end

            "peripheral_spi": begin
                run_spi();
            end

            "peripheral_watchdog": begin
                run_watchdog();
            end

            default: begin
                $fatal(1, "Unknown peripheral scenario %s", selection);
            end
        endcase
        $display("PASS system_tb CASE=%s", selection);
        $finish;
    end

    initial begin
        #10000000; // 10 ms bounds a stalled device or scenario.
        $fatal(1, "Peripheral SoC scenario timeout");
    end
