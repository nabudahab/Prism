// A router drives registered RAM, ROM and MMIO targets. Check capture, read and error
// latency, RAM addresses relative to RAM_BASE, a RAM read error returned to the
// fabric and to the test requester, requester arbitration and isolation between
// adjacent transfers.
// Run: make sim source/soc/buses/blocking.toml BENCH=system_bus_tb

    logic clk = 0;
    logic n_rst = 0;
    memory_port_if bus();
    memory_port_if physical();
    memory_port_if rom();
    memory_port_if debug_bus();
    mmio_if mmio();
    system_bus #(.ENABLE_MMIO(1)) DUT(clk, n_rst, bus, physical, rom, debug_bus, mmio);
    logic ram_error = 1'b0; // RAM stub completes with error
    assign physical.error = physical.complete && ram_error;
    assign rom.error = 1'b0;
    always #5 clk = !clk;

    always_ff @(posedge clk or negedge n_rst) begin
        if (!n_rst) begin
            physical.complete <= 1'b0;
            physical.read_data <= '0;
            rom.complete <= 1'b0;
            rom.read_data <= '0;
            mmio.ready <= 0;
            mmio.error <= 0;
            mmio.read_data <= 0;
        end
        else begin
            physical.complete <= physical.valid && !physical.complete;
            physical.read_data <= 64'h123456789abcdef0;
            rom.complete <= rom.valid && !rom.complete;
            rom.read_data <= 64'h000000130000006f; // nop; jal x0,0
            mmio.ready <= !mmio.ready && mmio.valid;
            mmio.read_data <= 64'h0123456789abcdef;
        end
    end

    task automatic transfer(input logic [31:0] address, input bit writing,
        input bit instruction, input bit bad, input logic [63:0] expected,
        input int expected_edges = 2);
        bus.address = address;
        bus.valid = 1'b1;
        bus.operation = instruction ? MEMORY_FETCH : (writing ? MEMORY_WRITE : MEMORY_READ);
        #1;
        assert (!bus.complete)
        else begin
            $fatal(1, "Router completes before the registered target responds");
        end
        assert (!physical.valid || physical.address == address - RAM_BASE)
        else begin
            $fatal(1, "RAM port address %h for system address %h", physical.address, address);
        end
        for (int edge_index = 1; edge_index < expected_edges; edge_index++) begin
            @(posedge clk);
            assert (!bus.complete)
            else begin
                $fatal(1, "Router completes before its response edge");
            end
        end
        @(posedge clk);
        assert (bus.complete && bus.error == bad && (bad || bus.read_data == expected))
        else begin
            $fatal(1, "Router completion state/data at %h", address);
        end
        if (bad) begin
            assert (!physical.valid && !rom.valid && !mmio.valid)
            else begin
                $fatal(1, "Rejected command reaches target");
            end
        end
        #1;
    endtask

    initial begin
        bus.valid = 1'b0;
        bus.operation = MEMORY_READ;
        bus.address = '0;
        bus.write_data = '0;
        bus.byte_enable = '1;
        debug_bus.valid = 1'b0;
        debug_bus.operation = MEMORY_READ;
        debug_bus.address = RAM_BASE;
        debug_bus.byte_enable = 8'hf0;
        debug_bus.write_data = '0;
        repeat (2) begin
            @(negedge clk);
        end
        n_rst = 1;
        @(negedge clk); // The first edge after release starts request acceptance.
        transfer(RAM_BASE, 0, 0, 0, 64'h123456789abcdef0);
        transfer(RAM_BASE + 32'h1238, 0, 0, 0, 64'h123456789abcdef0);
        transfer(BOOT_ROM_BASE, 0, 1, 0, 64'h000000130000006f); // nop; jal x0,0
        transfer(TIMER_BASE, 0, 0, 0, 64'h0123456789abcdef, 3);
        transfer(RAM_BASE + 1, 0, 0, 1, 0);
        transfer(BOOT_ROM_BASE, 1, 0, 1, 0);
        transfer(TIMER_BASE, 0, 1, 1, 0);
        transfer(32'hfffffff8, 0, 0, 1, 0);

        // A RAM read that completes with error reaches its requester as an
        // error, first from the fabric, then from the test port.
        ram_error = 1'b1;
        bus.operation = MEMORY_READ;
        bus.address = RAM_BASE + 32'h10;
        #1;
        assert (physical.valid && !bus.complete)
        else begin
            $fatal(1, "Fabric RAM read did not reach RAM");
        end
        @(posedge clk);
        assert (!bus.complete)
        else begin
            $fatal(1, "Router completes before its response edge");
        end
        @(posedge clk);
        assert (physical.complete && physical.error && bus.complete && bus.error && !debug_bus.complete)
        else begin
            $fatal(1, "RAM read error reported to the fabric as success");
        end
        #1;
        bus.valid = 1'b0;
        debug_bus.valid = 1'b1;
        debug_bus.operation = MEMORY_READ;
        debug_bus.address = RAM_BASE + 32'h18;
        #1;
        assert (physical.valid && !debug_bus.complete)
        else begin
            $fatal(1, "Test RAM read did not reach RAM");
        end
        @(posedge clk);
        assert (!debug_bus.complete)
        else begin
            $fatal(1, "Router completes before its response edge");
        end
        @(posedge clk);
        assert (physical.complete && physical.error && debug_bus.complete && debug_bus.error && !bus.complete)
        else begin
            $fatal(1, "RAM read error reported to the test requester as success");
        end
        #1;
        debug_bus.valid = 1'b0;
        debug_bus.address = RAM_BASE;
        ram_error = 1'b0;
        bus.valid = 1'b1;
        bus.operation = MEMORY_INVALID;
        bus.address = RAM_BASE;
        @(posedge clk);
        @(posedge clk);
        assert (bus.complete && bus.error && !physical.valid)
        else begin
            $fatal(1, "Reserved operation reached RAM");
        end
        #1;

        // A test request arrives after a fabric read has captured its grant.
        bus.operation = MEMORY_READ;
        bus.address = RAM_BASE;
        @(posedge clk);
        #1;
        debug_bus.valid = 1'b1;
        debug_bus.address = BOOT_ROM_BASE;
        @(posedge clk);
        assert (bus.complete && !bus.error && !debug_bus.complete &&
            bus.read_data == 64'h123456789abcdef0 && physical.valid && !rom.valid)
        else begin
            $fatal(1, "Test request displaced the in-flight fabric read");
        end
        #1;

        // The fabric has another read pending. The waiting test request wins
        // the next capture edge and its completion goes only to its own port.
        @(posedge clk);
        assert (rom.valid && !physical.valid && !bus.complete && !debug_bus.complete)
        else begin
            $fatal(1, "Waiting test request did not take the idle router");
        end
        @(posedge clk);
        assert (debug_bus.complete && !debug_bus.error && !bus.complete &&
            debug_bus.read_data == 64'h000000130000006f)
        else begin
            $fatal(1, "Test master did not receive its own data and completion");
        end
        #1;
        debug_bus.valid = 1'b0;
        @(posedge clk);
        @(posedge clk);
        assert (bus.complete && !bus.error && !debug_bus.complete &&
            bus.read_data == 64'h123456789abcdef0)
        else begin
            $fatal(1, "Pending fabric read was lost after the test request");
        end
        #1;

        // An idle fabric leaves read control on its port. A test-port RAM
        // write still reaches RAM as a write with the test port's command.
        bus.valid = 1'b0;
        bus.operation = MEMORY_READ;
        bus.address = RAM_BASE + 32'h40;
        bus.byte_enable = '1;
        bus.write_data = 64'h0f1e2d3c4b5a6978;
        debug_bus.valid = 1'b1;
        debug_bus.operation = MEMORY_WRITE;
        debug_bus.address = RAM_BASE + 32'h18;
        debug_bus.byte_enable = 8'h3c;
        debug_bus.write_data = 64'h8796a5b4c3d2e1f0;
        #1;
        assert (physical.valid && physical.operation == MEMORY_WRITE &&
            physical.address == 32'h18 && physical.byte_enable == 8'h3c &&
            physical.write_data == 64'h8796a5b4c3d2e1f0 && !rom.valid && !mmio.valid)
        else begin
            $fatal(1, "Test-port RAM write command %0d at %h", physical.operation, physical.address);
        end
        @(posedge clk);
        @(posedge clk);
        assert (debug_bus.complete && !debug_bus.error && !bus.complete)
        else begin
            $fatal(1, "Test-port RAM write completion");
        end
        #1;
        debug_bus.valid = 1'b0;
        debug_bus.operation = MEMORY_READ;
        n_rst = 0;
        #1;
        assert (!bus.complete && !debug_bus.complete && !physical.valid && !mmio.valid)
        else begin
            $fatal(1, "Reset routing");
        end
        $display("PASS: system_bus timing, errors, arbitration and target changes");
        registered_done = 1;
    end
