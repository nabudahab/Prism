// A selected peripheral bank sits behind the MMIO crossing. Vary the clocks and serial
// enable, pause the host and check exactly-once completion and optional GPIO routes.
// Run: make sim configs/base.toml BENCH=soc_peripherals_tb CASE=integration
module soc_peripherals_trial #(
    parameter bit ENABLE_SERIAL = 1,
    parameter bit GPIO_ROUTES = 0
) (
    output bit done = 0
);
    logic cpu_clk = 0;
    logic peripheral_clk = 0;
    logic cpu_n_rst = 0;
    logic peripheral_n_rst = 0;
    bit pause_cpu = 0;
    bit clocks_configured = 0;
    int cpu_half_period = 4;
    int peripheral_half_period = 5;
    int peripheral_phase = 1;
    int destination_completions = 0;
    int cpu_completions = 0;
    int peripheral_stall_cycles = 0;
    logic [104:0] issued_request;
    logic [64:0] completed_response;
    logic [63:0] result;

    mmio_if host();
    mmio_if peripheral();
    mmio_if external_bus();
    assign host.clk = cpu_clk;
    assign host.n_rst = cpu_n_rst;
    assign external_bus.ready = 1;
    assign external_bus.error = 1;
    assign external_bus.read_data = 0;

    wire machine_timer_irq;
    wire machine_external_irq;
    `include "soc_peripheral_layout.vh"

    // Empty banks export an eight-bit ABI placeholder; 192 bits hold the longest tested ID (24 bytes).
    localparam int ABI_BITS = PERIPHERAL_ABI_BITS > 192 ? PERIPHERAL_ABI_BITS : 192;
    typedef logic [ABI_BITS-1:0] abi_t;
    localparam logic [31:0] PRESENT = ENABLE_SERIAL ? PERIPHERAL_IRQ_PRESENT : PERIPHERAL_GATED_IRQ_PRESENT;
    logic [7:0] gpio_inputs[2];
    wire [7:0] gpio_outputs[2];
    wire [7:0] gpio_enables[2];

    function automatic bit live_device(input int device);
        return ENABLE_SERIAL || !PERIPHERAL_SERIAL_GATED[device];
    endfunction

    function automatic int gpio_pin(input logic [31:0] base);
        if (`BENCH_HAS_GPIO_A && base == `BENCH_GPIO_A_BASE) begin
            return 0;
        end
        if (`BENCH_HAS_GPIO_B && base == `BENCH_GPIO_B_BASE) begin
            return 1;
        end
        return -1;
    endfunction

    function automatic int gpio_irq(input int pin);
        if (pin == 0) begin
            return `BENCH_HAS_IRQ_GPIO_A ? int'(`BENCH_IRQ_GPIO_A_BIT) : -1;
        end
        return `BENCH_HAS_IRQ_GPIO_B ? int'(`BENCH_IRQ_GPIO_B_BIT) : -1;
    endfunction

    task automatic check_hole(input logic [31:0] base, input logic [31:0] bytes);
        bit installed;
        installed = 0;
        for (int device = 0; device < PERIPHERAL_COUNT; device++) begin
            if (live_device(device) && PERIPHERAL_BASES[device] < base + bytes &&
                base < PERIPHERAL_BASES[device] + PERIPHERAL_BYTES[device]) begin
                installed = 1;
            end
        end
        if (!installed) begin
            expect32(base, 0, 4'hf, 1);
            write32(base + bytes - 4, 32'hffffffff, 4'hf, 1);
        end
    endtask

    task automatic run_scenario;
        logic [31:0] first_time;
        logic [31:0] second_time;
        logic [31:0] base;
        logic [31:0] gpio_mask;
        logic [31:0] remaining;
        int before_stalls;
        int controller;
        bit timer_connected;
        int pin;
        controller = -1;
        timer_connected = 0;
        gpio_mask = 0;
        for (int region_index = 0; region_index < MMIO_REGION_COUNT; region_index++) begin
            check_hole(MMIO_REGION_BASES[region_index], MMIO_REGION_BYTES[region_index]);
        end
        for (int device = 0; device < PERIPHERAL_COUNT; device++) begin
            base = PERIPHERAL_BASES[device];
            if (!live_device(device)) begin
                expect32(base, 0, 4'hf, 1);
            end
            else begin
                if (device == PERIPHERAL_TIMER_INDEX) begin
                    timer_connected = 1;
                end
                case (abi_t'(PERIPHERAL_ABIS[device]))
                    abi_t'("prism_uart_registers_v1"): begin
                        // 64 peripheral edges per UART bit keep the second write behind a frame.
                        write32(base + 12, 64);
                        expect32(base + 12, 64);
                        write32(base, 32'ha5);
                        before_stalls = peripheral_stall_cycles;
                        write32(base, 32'h3c);
                        assert (peripheral_stall_cycles > before_stalls)
                        else begin
                            $fatal(1, "UART trial misses destination backpressure");
                        end
                        do begin
                            read32(base + 8, first_time);
                        end while (!first_time[0]);
                        expect32(base + 20, 2);
                        write32(base + 20, 2);
                        expect32(base + 20, 0);
                    end

                    abi_t'("prism_gpio_registers_v1"): begin
                        // Alternating bytes expose lane swaps in the upper word.
                        expect32(base + 4, 0);
                        write32(base + 4, 32'h5a, 4'h1);
                        write32(base + 4, 32'hff00, 4'h2);
                        expect32(base + 4, 32'h5a);
                        write32(base + 8, 32'ha5);
                        pin = gpio_pin(base);
                        if (GPIO_ROUTES && pin >= 0) begin
                            assert (gpio_outputs[pin] == 8'h5a && gpio_enables[pin] == 8'ha5)
                            else begin
                                $fatal(1, "GPIO output or enable routing failed at %h", base);
                            end
                        end
                        write32(base + 12, 32'h81);
                        write32(base + 16, 32'h12);
                        expect32(base + 4, 32'hc9);
                        write32(base + 20, 32'hff, 4'h1, 0, 1);
                        expect32(base + 4, 32'h36);
                        write32(base, 32'hffffffff, 4'hf, 1);
                        write32(base + 4, 0, 4'h0, 1);
                        transfer(1, base, 64'hffffffffffffffff, 8'hff, 1, result);
                        transfer(1, base + 1, 0, 8'hf0, 1, result);
                        write32(base + 40, 32'hffffffff, 4'hf, 1);
                        expect32(base + 4, 32'h36);
                        expect32(base + 8, 32'ha5);
                        // Odd TOGGLE count catches duplicate execution after CDC completion.
                        for (int toggle = 0; toggle < 17; toggle++) begin
                            write32(base + 20, 32'h01);
                        end
                        expect32(base + 4, 32'h37);
                    end

                    abi_t'("prism_timer_registers_v1"): begin
                        bit drives_irq;
                        logic previous_irq;
                        logic expected_irq;

                        // The routed timer can still be at its reset compare value
                        // while this trial programs a different timer.
                        drives_irq = device == PERIPHERAL_TIMER_INDEX;
                        previous_irq = machine_timer_irq;
                        // Mask 0x81 changes only the endpoint bytes of the compare beat.
                        transfer(1, base + 8, 64'h1122334455667788, 8'hff, 0, result);
                        transfer(1, base + 8, 64'hffeeddccbbaa0099, 8'h81, 0, result);
                        transfer(0, base + 8, 0, 8'hff, 0, result);
                        assert (result == 64'hff22334455667799)
                        else begin
                            $fatal(1, "Timer mask changes unselected bytes");
                        end
                        transfer(1, base + 8, 0, 8'h00, 1, result);
                        transfer(1, base + 9, 0, 8'hff, 1, result);
                        transfer(1, base + 16, 0, 8'hff, 1, result);
                        transfer(0, base + 8, 0, 8'hff, 0, result);
                        assert (result == 64'hff22334455667799)
                        else begin
                            $fatal(1, "Invalid timer write changes compare");
                        end
                        transfer(1, base, 0, 8'hff, 0, result);
                        read32(base, first_time);
                        read32(base, second_time);
                        assert (second_time > first_time && first_time > 0)
                        else begin
                            $fatal(1, "Timer does not advance across completion");
                        end
                        transfer(1, base + 8, 0, 8'hff, 0, result);
                        expected_irq = drives_irq || previous_irq;
                        assert (machine_timer_irq == expected_irq)
                        else begin
                            $fatal(1, "Timer at %h set compare to zero, machine_timer_irq=%b expected %b",
                                base, machine_timer_irq, expected_irq);
                        end
                        transfer(1, base + 8, 64'hffffffffffffffff, 8'hff, 0, result);
                        expected_irq = !drives_irq && previous_irq;
                        assert (machine_timer_irq == expected_irq)
                        else begin
                            $fatal(1, "Timer at %h set compare to maximum, machine_timer_irq=%b expected %b",
                                base, machine_timer_irq, expected_irq);
                        end
                    end

                    abi_t'("prism_irq_registers_v1"): begin
                        controller = device;
                        expect32(base + 20, PRESENT);
                        write32(base + 4, 32'hffffffff, 4'h1);
                        expect32(base + 4, PRESENT & 32'hff);
                        write32(base + 4, 0);
                        write32(base + 20, 0, 4'hf, 1);
                        write32(base + 28, 32'hffffffff, 4'hf, 1);
                        expect32(base + 4, 0);
                    end

                    default: begin
                    end
                endcase
            end
        end
        if (controller >= 0) begin
            for (int device = 0; device < PERIPHERAL_COUNT; device++) begin
                if (live_device(device) && abi_t'(PERIPHERAL_ABIS[device]) == abi_t'("prism_gpio_registers_v1")) begin
                    base = PERIPHERAL_BASES[device];
                    pin = gpio_pin(base);
                    if (GPIO_ROUTES && pin >= 0 && gpio_irq(pin) >= 0 && PRESENT[gpio_irq(pin)]) begin
                        write32(base + 32, 1);
                        write32(base + 24, 1);
                        gpio_mask |= 32'b1 << gpio_irq(pin);
                    end
                end
            end
            base = PERIPHERAL_BASES[controller];
            if (gpio_mask != 0) begin
                // Arm both banks before the edge when they sample one input bus.
                gpio_inputs[0] = 1;
                gpio_inputs[1] = 1;
                // Eight receiving edges cover input synchronization and edge detection.
                repeat (8) begin
                    @(negedge peripheral_clk);
                end
                expect32(base, gpio_mask);
                assert (!machine_external_irq)
                else begin
                    $fatal(1, "Disabled source interrupts");
                end
                write32(base + 4, gpio_mask);
                assert (machine_external_irq)
                else begin
                    $fatal(1, "GPIO IRQ route is missing");
                end
                read32(base + 24, first_time, 4'h1, 1);
                remaining = gpio_mask;
                for (int source_id = 0; source_id < 32; source_id++) begin
                    if (gpio_mask[source_id]) begin
                        expect32(base + 24, 32'(source_id + 1));
                        remaining &= ~(32'b1 << source_id);
                        expect32(base + 8, remaining);
                    end
                end
                expect32(base + 24, 0);
                assert (!machine_external_irq)
                else begin
                    $fatal(1, "In-service source remains active");
                end
                for (int source_id = 0; source_id < 32; source_id++) begin
                    if (gpio_mask[source_id]) begin
                        write32(base + 24, 32'(source_id + 1));
                        assert (machine_external_irq)
                        else begin
                            $fatal(1, "Held level fails to reassert after complete");
                        end
                        expect32(base + 24, 32'(source_id + 1));
                        for (int device = 0; device < PERIPHERAL_COUNT; device++) begin
                            pin = gpio_pin(PERIPHERAL_BASES[device]);
                            if (pin >= 0 && gpio_irq(pin) == source_id &&
                                abi_t'(PERIPHERAL_ABIS[device]) == abi_t'("prism_gpio_registers_v1")) begin
                                write32(PERIPHERAL_BASES[device] + 28, 1);
                            end
                        end
                        write32(base + 24, 32'(source_id + 1));
                        write32(base + 24, 32'(source_id + 1), 4'hf, 1);
                    end
                end
                expect32(base, 0);
                expect32(base + 8, 0);
                assert (!machine_external_irq)
                else begin
                    $fatal(1, "Cleared GPIO source interrupts");
                end
                expect32(base + 4, gpio_mask);
            end
        end
        else begin
            assert (!machine_external_irq)
            else begin
                $fatal(1, "Absent controller raises IRQ");
            end
        end
        if (!timer_connected) begin
            assert (!machine_timer_irq)
            else begin
                $fatal(1, "Machine timer IRQ high without a connected timer");
            end
        end
    endtask

    mmio_cdc crossing (
        .cpu(host),
        .peripheral_clk(peripheral_clk),
        .peripheral_n_rst(peripheral_n_rst),
        .peripheral(peripheral)
    );

    // Idle master targets hold ready low; this case issues only register accesses.
    mmio_if masters[`PRISM_NUM_MASTERS > 0 ? `PRISM_NUM_MASTERS : 1]();
    for (genvar master = 0; master < (`PRISM_NUM_MASTERS > 0 ? `PRISM_NUM_MASTERS : 1); master++) begin : master_ports
        assign masters[master].ready = 1'b0;
        assign masters[master].error = 1'b0;
        assign masters[master].read_data = '0;
    end

    soc_peripherals #(.ENABLE_SERIAL(ENABLE_SERIAL), .ENABLE_EXTERNAL(0)) bank (
`define PRISM_CONNECT_gpio_in gpio_inputs[0]
`define PRISM_CONNECT_gpio_out gpio_outputs[0]
`define PRISM_CONNECT_gpio_oe gpio_enables[0]
`define PRISM_CONNECT_gpio_b_in gpio_inputs[1]
`define PRISM_CONNECT_gpio_b_out gpio_outputs[1]
`define PRISM_CONNECT_gpio_b_oe gpio_enables[1]
`include "soc_bench_connections.vh"
`undef PRISM_CONNECT_gpio_in
`undef PRISM_CONNECT_gpio_out
`undef PRISM_CONNECT_gpio_oe
`undef PRISM_CONNECT_gpio_b_in
`undef PRISM_CONNECT_gpio_b_out
`undef PRISM_CONNECT_gpio_b_oe
        .private_clk('0), .private_n_rst('0),
        .bus(peripheral), .board_n_rst(peripheral_n_rst), .source_n_rst(peripheral_n_rst),
        .reset_active(1'b0), .reset_acknowledge(1'b0), .exempt_snapshot('0),
        .reset_observed(), .reset_released(), .watchdog_exempt(), .soc_reset_request(),
        .external_bus(external_bus),
        .masters(masters),
        .machine_software_irq(),
        .machine_timer_irq(machine_timer_irq),
        .machine_external_irq(machine_external_irq)
    );

    initial begin
        forever begin
            wait (clocks_configured);
            while (clocks_configured) begin
                #(cpu_half_period);
                if (!pause_cpu && clocks_configured) begin
                    cpu_clk = ~cpu_clk;
                end
            end
            cpu_clk = 0;
        end
    end

    initial begin
        forever begin
            wait (clocks_configured);
            #(peripheral_phase);
            while (clocks_configured) begin
                #(peripheral_half_period);
                if (clocks_configured) begin
                    peripheral_clk = ~peripheral_clk;
                end
            end
            peripheral_clk = 0;
        end
    end

    always @(posedge peripheral_clk) begin
        if (peripheral_n_rst && peripheral.valid) begin
            assert ({peripheral.write, peripheral.address, peripheral.write_data,
                peripheral.byte_enable} === issued_request)
                else begin
                    $fatal(1, "CDC changed the issued request bundle");
                end
            if (peripheral.ready) begin
                destination_completions++;
                completed_response = {peripheral.error, peripheral.read_data};
                assert (destination_completions == cpu_completions + 1)
                    else begin
                        $fatal(1, "Duplicate destination completion");
                    end
            end
            else begin
                peripheral_stall_cycles++;
            end
        end
        assert (!external_bus.valid)
            else begin
                $fatal(1, "Disabled external fallback received a request");
            end
    end

    always @(posedge cpu_clk) begin
        if (cpu_n_rst && host.valid && host.ready) begin
            cpu_completions++;
            assert (destination_completions == cpu_completions)
                else begin
                    $fatal(1, "CPU completion without exactly one destination completion");
                end
            assert ({host.error, host.read_data} === completed_response)
                else begin
                    $fatal(1, "CDC changed the completed response bundle");
                end
        end
    end

    task automatic reset_domains;
        host.valid = 0;
        cpu_n_rst = 0;
        peripheral_n_rst = 0;
        destination_completions = 0;
        cpu_completions = 0;
        peripheral_stall_cycles = 0;
        repeat (4) begin
            @(negedge peripheral_clk);
        end
        peripheral_n_rst = 1;
        repeat (4) begin
            @(negedge cpu_clk);
        end
        cpu_n_rst = 1;
    endtask

    // One timed driver serves the stimulus tasks, keeping each transaction's
    // wait loop in one process when Verilator expands the clock trials.
    bit transfer_pending = 0;
    bit transfer_write;
    logic [31:0] transfer_address;
    logic [63:0] transfer_data;
    logic [7:0] transfer_mask;
    bit transfer_error;
    bit transfer_pause;
    logic [63:0] transfer_response;

    task automatic transfer(
        input bit write_access,
        input logic [31:0] address,
        input logic [63:0] data,
        input logic [7:0] mask,
        input bit expected_error,
        output logic [63:0] response,
        input bit pause_after_launch = 0
    );
        transfer_write = write_access;
        transfer_address = address;
        transfer_data = data;
        transfer_mask = mask;
        transfer_error = expected_error;
        transfer_pause = pause_after_launch;
        transfer_pending = 1;
        wait (!transfer_pending);
        response = transfer_response;
    endtask

    initial begin
        forever begin
            wait (transfer_pending);
            execute_transfer(transfer_write, transfer_address, transfer_data,
                transfer_mask, transfer_error, transfer_response, transfer_pause);
            transfer_pending = 0;
        end
    end

    // pause_after_launch stops the CPU after capture, so the bank must
    // complete once and retain its response while the CPU clock is stopped.
    task automatic execute_transfer(
        input bit write_access,
        input logic [31:0] address,
        input logic [63:0] data,
        input logic [7:0] mask,
        input bit expected_error,
        output logic [63:0] response,
        input bit pause_after_launch = 0
    );
        int before_count;
        int cycles;
        int destination_cycles;
        if (cpu_clk) begin
            @(negedge cpu_clk);
        end
        before_count = destination_completions;
        issued_request = {write_access, address, data, mask};
        host.valid = 1;
        host.write = write_access;
        host.address = address;
        host.write_data = data;
        host.byte_enable = mask;
        if (pause_after_launch) begin
            @(posedge cpu_clk);
            #1;
            pause_cpu = 1;
            destination_cycles = 0;
            do begin
                @(negedge peripheral_clk);
                destination_cycles++;
                assert (destination_cycles < 10000)
                    else begin
                        $fatal(1, "Device stalled with CPU stopped at %08x", address);
                    end
            end while (destination_completions == before_count);
            assert (destination_completions == before_count + 1 && !peripheral.valid)
                else begin
                    $fatal(1, "Stopped CPU lost or repeated device execution");
                end
            // Keep the response pending for 24 peripheral edges to expose repeats.
            repeat (24) begin
                @(negedge peripheral_clk);
            end
            assert (destination_completions == before_count + 1)
                else begin
                    $fatal(1, "Device executed again with CPU stopped");
                end
            pause_cpu = 0;
        end
        cycles = 0;
        do begin
            @(posedge cpu_clk);
            cycles++;
            assert (cycles < 10000)
                else begin
                    $fatal(1, "MMIO timeout at %08x", address);
                end
        end while (!host.ready);
        response = host.read_data;
        assert (host.error === expected_error)
            else begin
                $fatal(1, "MMIO error at %08x: got %0b expected %0b", address,
                    host.error, expected_error);
            end
        assert (destination_completions == before_count + 1)
            else begin
                $fatal(1, "Request did not execute exactly once at %08x", address);
            end
        @(negedge cpu_clk);
        host.valid = 0;
    endtask

    task automatic write32(
        input logic [31:0] address,
        input logic [31:0] data,
        input logic [3:0] mask = 4'hf,
        input bit expected_error = 0,
        input bit pause_after_launch = 0
    );
        logic [63:0] ignored_response;
        transfer(1, {address[31:3], 3'b0}, address[2] ? {data, 32'b0} : {32'b0, data},
            address[2] ? {mask, 4'b0} : {4'b0, mask}, expected_error,
            ignored_response, pause_after_launch);
    endtask

    task automatic read32(
        input logic [31:0] address,
        output logic [31:0] data,
        input logic [3:0] mask = 4'hf,
        input bit expected_error = 0
    );
        logic [63:0] response;
        transfer(0, {address[31:3], 3'b0}, 0,
            address[2] ? {mask, 4'b0} : {4'b0, mask}, expected_error, response);
        data = address[2] ? response[63:32] : response[31:0];
    endtask

    task automatic expect32(
        input logic [31:0] address,
        input logic [31:0] expected,
        input logic [3:0] mask = 4'hf,
        input bit expected_error = 0
    );
        logic [31:0] data;
        read32(address, data, mask, expected_error);
        assert (data === expected)
            else begin
                $fatal(1, "Read %08x returned %08x expected %08x", address, data, expected);
            end
    endtask

    initial begin
        host.valid = 0;
        host.write = 0;
        host.address = 0;
        host.write_data = 0;
        host.byte_enable = 0;
        for (int trial = 0; trial < 4; trial++) begin
            // CPU:peripheral half periods and phase, in ns.
            case (trial)
                0: begin // 4:5:1, CPU faster than the bank.
                    cpu_half_period = 4;
                    peripheral_half_period = 5;
                    peripheral_phase = 1;
                end

                1: begin // 17:5:3, bank faster than the CPU.
                    cpu_half_period = 17;
                    peripheral_half_period = 5;
                    peripheral_phase = 3;
                end

                2: begin // 5:17:2, slow bank with stopped-CPU completion.
                    cpu_half_period = 5;
                    peripheral_half_period = 17;
                    peripheral_phase = 2;
                end

                default: begin // 5:5:2, equal rates with displaced edges.
                    cpu_half_period = 5;
                    peripheral_half_period = 5;
                    peripheral_phase = 2;
                end
            endcase
            gpio_inputs[0] = 0;
            gpio_inputs[1] = 0;
            clocks_configured = 1;
            reset_domains();
            run_scenario();
            // Observe 24 idle CPU cycles after completion for late repeats.
            repeat (24) begin
                @(negedge cpu_clk);
            end
            assert (cpu_completions == destination_completions && cpu_completions > 0)
            else begin
                $fatal(1, "Unbalanced or empty completion trial");
            end
            $display("PASS: peripheral integration serial=%0d CPU_HALF=%0d PERIPHERAL_HALF=%0d completions=%0d",
                ENABLE_SERIAL, cpu_half_period, peripheral_half_period, cpu_completions);
            cpu_n_rst = 0;
            peripheral_n_rst = 0;
            clocks_configured = 0;
            // Let both clock generators finish their current half-period.
            #(2 * (cpu_half_period + peripheral_half_period) + peripheral_phase);
        end
        done = 1;
    end

    initial begin
        // 100 ms bounds an unresponsive scenario independently of clock ratio.
        #100000000;
        if (!done) begin
            $fatal(1, "Peripheral integration timeout");
        end
    end
endmodule
