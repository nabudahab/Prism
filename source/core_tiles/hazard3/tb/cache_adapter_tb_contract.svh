// Uncached transports check phases, lanes, faults, reservations, word and halfword
// instruction fetches, reset, and halt deferred behind an outstanding data read.
// Exclusives reach the cache only under a granted line lock, and a successful
// SC completes an edge after its fabric write, when lock_wait rises.
// Run: make sim source/core_tiles/hazard3/core.toml BENCH=cache_adapter_tb

        logic done = 1'b0;
        logic clk = 1'b0;
        logic n_rst = 1'b0;
        ahb_request_t instruction = '0;
        ahb_request_t data = '0;
        ahb_response_t instruction_response;
        ahb_response_t data_response;
        logic fence_d_vld = 1'b0;
        logic fence_rdy;
        logic halted = 1'b0;
        logic flushed;
        int completions = 0;
        int probes = 0;
        cache_fabric_if memory();
        coherent_bus_if coherent();
        assign coherent.shared = 1'b0;
        assign coherent.upgrade_wait = 1'b0;
        assign coherent.lock_wait = 1'b0;
        assign coherent.snoop_command = coherence_pkg::SNOOP_NONE;
        assign coherent.snoop_address = '0;
        always #5 clk = !clk;

        cache_adapter dut (
            .clk(clk), .n_rst(n_rst), .instruction(instruction), .data(data),
            .instruction_response(instruction_response), .data_response(data_response),
            .fence_i_vld(1'b0), .fence_d_vld(fence_d_vld), .fence_rdy(fence_rdy),
            .halted(halted), .flushed(flushed), .cache_bus(memory), .coherent(coherent)
        );

        always @(posedge clk) begin
            if (n_rst) begin
                // Exclusive addresses follow the preceding exclusive data phase;
                // ordinary stores may share its completion edge.
                assert (!(data_response.hready && data.htrans[1] && data.hexcl &&
                    contract.dut.data_port.command.hexcl && contract.dut.data_port.state != contract.dut.data_port.IDLE))
                else begin
                    $fatal(1, "Bench overlaps exclusive address and data phases");
                end
                if ((contract.memory.data_read || contract.memory.data_write) && !contract.memory.data_wait) begin
                    completions++;
                end
                if (contract.dut.access.probe_accept) begin
                    probes++;
                end
                if ((contract.dut.access.read_enable || contract.dut.access.write_enable) &&
                        contract.dut.data_port.command.hexcl) begin
                    assert (contract.dut.access.lock && !contract.dut.access.lock_wait)
                    else begin
                        $fatal(1, "Exclusive reached the cache outside a granted line lock");
                    end
                end
            end
        end

        task automatic cycle;
            @(posedge clk);
            #1;
        endtask

        function automatic logic [63:0] enabled_bits(input logic [7:0] mask);
            for (int lane = 0; lane < 8; lane++) begin
                enabled_bits[8*lane +: 8] = {8{mask[lane]}};
            end
        endfunction

        task automatic address_phase(input logic [31:0] address, input logic [2:0] size,
                                     input bit write, input bit exclusive = 0, input bit privilege = 1);
            @(negedge clk);
            assert (data_response.hready)
            else begin
                $fatal(1, "Address offered while the previous transfer waits");
            end
            data = '0;
            data.haddr = address;
            data.hsize = size;
            data.htrans = 2'b10;
            data.hwrite = write;
            data.hexcl = exclusive;
            data.hprot[1] = privilege;
            data.hwdata = 32'hdeadbeef;
            cycle();
            @(negedge clk);
            data.htrans = 2'b00;
            data.haddr = '0;
            data.hwdata = 32'hc3b2a190;
        endtask

        task automatic wait_data;
            for (int timeout = 0; !(contract.memory.data_read || contract.memory.data_write) && timeout < 8; timeout++) begin
                cycle();
            end
            assert (contract.memory.data_read || contract.memory.data_write)
            else begin
                $fatal(1, "Captured data phase never reached the fabric");
            end
        endtask

        task automatic transfer(input logic [31:0] address, input logic [2:0] size,
                                input bit write, input bit exclusive = 0,
                                input bit expected_exclusive = 0, input bit fail = 0,
                                input bit privilege = 1);
            logic [7:0] mask;
            logic [63:0] payload;
            logic [31:0] expected_read;
            int completed_before;
            int probed_before;
            mask = 8'((1 << (1 << size)) - 1) << address[2:0];
            payload = address[2] ? {32'hc3b2a190, 32'b0} : {32'b0, 32'hc3b2a190};
            expected_read = address[2] ? contract.memory.data_read_data[63:32] : contract.memory.data_read_data[31:0];
            expected_read &= 32'(enabled_bits(mask) >> (address[2] ? 32 : 0));
            completed_before = completions;
            probed_before = probes;
            address_phase(address, size, write, exclusive, privilege);
            wait_data();
            repeat (3) begin
                assert (!data_response.hready && !data_response.hresp &&
                        contract.memory.data_address == {address[31:3], 3'b0} && contract.memory.data_mask == mask &&
                        contract.memory.data_write == write && contract.memory.data_read != write)
                else begin
                    $fatal(1, "Waiting transfer changed address, mask, kind or response");
                end
                if (write) begin
                    assert ((contract.memory.data_write_data & enabled_bits(mask)) == (payload & enabled_bits(mask)))
                    else begin
                        $fatal(1, "HWDATA was not captured from its data phase and byte lanes");
                    end
                end
                cycle();
            end
            @(negedge clk);
            contract.memory.data_error = fail;
            contract.memory.data_wait = 1'b0;
            #1;
            if (fail) begin
                assert (!data_response.hready && !data_response.hresp)
                else begin
                    $fatal(1, "Fabric error completed before the AHB error response");
                end
                cycle();
                assert (data_response.hresp && !data_response.hready && !contract.memory.data_read && !contract.memory.data_write)
                else begin
                    $fatal(1, "First AHB error cycle must hold HREADY low without fabric traffic");
                end
                cycle();
                assert (data_response.hresp && data_response.hready)
                else begin
                    $fatal(1, "Second AHB error cycle must complete with HREADY high");
                end
            end
            else begin
                // A successful SC completes once its locked write has reached
                // the line, an edge after the fabric completes it.
                if (write && expected_exclusive) begin
                    assert (!data_response.hready && contract.dut.access.lock)
                    else begin
                        $fatal(1, "Locked write completed before lock_wait rose");
                    end
                    cycle();
                end
                assert (data_response.hready && !data_response.hresp &&
                        data_response.hexokay == expected_exclusive)
                else begin
                    $fatal(1, "Successful fabric completion has the wrong AHB response");
                end
                if (!write) begin
                    assert (data_response.hrdata == expected_read)
                    else begin
                        $fatal(1, "Read data has the wrong AHB word or byte lanes");
                    end
                end
            end
            cycle();
            @(negedge clk);
            contract.memory.data_wait = 1'b1;
            contract.memory.data_error = 1'b0;
            // HOLD_CYCLES defaults to zero. The adapter drops the lock on
            // the LR completion edge while keeping its reservation.
            if (exclusive && !write && !fail) begin
                assert (!contract.dut.access.lock)
                else begin
                    $fatal(1, "Zero-cycle hold kept the LR lock after completion");
                end
            end
            assert (!contract.memory.data_read && !contract.memory.data_write &&
                    completions == completed_before + 1 && probes == probed_before + 1)
            else begin
                $fatal(1, "AHB transfer requires exactly one probe and one fabric completion");
            end
        endtask

        task automatic failed_store(input logic [31:0] address, input logic [2:0] size = 2,
                                    input bit privilege = 1);
            int completed_before;
            int probed_before;
            completed_before = completions;
            probed_before = probes;
            address_phase(address, size, 1, 1, privilege);
            cycle();
            assert (data_response.hready && !data_response.hresp && !data_response.hexokay &&
                    !contract.memory.data_read && !contract.memory.data_write)
            else begin
                $fatal(1, "Failed exclusive store must complete without fabric work");
            end
            cycle();
            assert (completions == completed_before && probes == probed_before)
            else begin
                $fatal(1, "Failed exclusive store issued a downstream operation");
            end
        endtask

        // Prism's local policy clears the completing LR's reservation when the
        // accepted ordinary store addresses that granule. RISC-V permits weaker
        // reservation retention; these checks specify this adapter's policy.
        task automatic adjacent_store(input logic [31:0] lr_address,
                                      input logic [31:0] store_address,
                                      input bit clears_reservation,
                                      input bit seed_previous = 0);
            int completed_before;
            failed_store(memory_map_pkg::RAM_BASE);
            if (seed_previous) begin
                transfer(memory_map_pkg::RAM_BASE, 2, 0, 1, 1);
            end
            completed_before = completions;
            address_phase(lr_address, 2, 0, 1);
            wait_data();
            @(negedge clk);
            contract.memory.data_wait = 1'b0;
            data.haddr = store_address;
            data.hsize = 2;
            data.htrans = 2'b10;
            data.hwrite = 1'b1;
            data.hexcl = 1'b0;
            data.hprot[1] = 1'b1;
            #1;
            assert (data_response.hready && data_response.hexokay)
            else begin
                $fatal(1, "Ordinary store address must overlap a successful LR completion");
            end
            cycle();
            @(negedge clk);
            contract.memory.data_wait = 1'b1;
            data.htrans = 2'b00;
            data.hwdata = 32'hc3b2a190;
            wait_data();
            assert (contract.memory.data_write && contract.memory.data_address == {store_address[31:3], 3'b0})
            else begin
                $fatal(1, "Adjacent ordinary store lost its accepted address");
            end
            @(negedge clk);
            contract.memory.data_wait = 1'b0;
            #1;
            assert (data_response.hready && !data_response.hresp && !data_response.hexokay)
            else begin
                $fatal(1, "Ordinary store has the wrong completion response");
            end
            cycle();
            @(negedge clk);
            contract.memory.data_wait = 1'b1;
            assert (completions == completed_before + 2)
            else begin
                $fatal(1, "Adjacent LR/store requires two fabric completions");
            end
            if (clears_reservation) begin
                failed_store(lr_address);
            end
            else begin
                transfer(lr_address, 2, 1, 1, 1);
                failed_store(lr_address);
            end
        endtask

        // A malformed transfer, or an exclusive one outside installed RAM,
        // receives a two-cycle ERROR without a probe or fabric access.
        task automatic refused(input logic [31:0] address, input logic [2:0] size,
                               input bit write = 0, input bit exclusive = 0);
            int completed_before;
            int probed_before;
            completed_before = completions;
            probed_before = probes;
            address_phase(address, size, write, exclusive);
            assert (data_response.hresp && !data_response.hready && !contract.memory.data_read && !contract.memory.data_write)
            else begin
                $fatal(1, "Refused address must enter the first error cycle before issuing");
            end
            cycle();
            assert (data_response.hresp && data_response.hready)
            else begin
                $fatal(1, "Refused address requires a completing second error cycle");
            end
            cycle();
            assert (completions == completed_before && probes == probed_before)
            else begin
                $fatal(1, "Refused address reached the cache or fabric");
            end
        endtask

        initial begin
            contract.memory.instruction_wait = 1'b1;
            contract.memory.instruction_error = 1'b0;
            contract.memory.instruction_data = 64'h8877665544332211;
            contract.memory.data_wait = 1'b1;
            contract.memory.data_error = 1'b0;
            contract.memory.data_read_data = 64'h8877665544332211;
            cycle();
            @(negedge clk);
            n_rst = 1'b1;
            // Each size visits every naturally aligned lane in an eight-byte beat.
            for (int size = 0; size < 3; size++) begin
                for (int offset = 0; offset < 8; offset += 1 << size) begin
                    transfer(memory_map_pkg::RAM_BASE + 32'(offset), 3'(size), 0);
                    transfer(memory_map_pkg::RAM_BASE + 32'(offset), 3'(size), 1);
                end
            end
            refused(memory_map_pkg::RAM_BASE + 1, 1);
            refused(memory_map_pkg::RAM_BASE + 2, 2);
            refused(memory_map_pkg::RAM_BASE, 3);
            transfer(memory_map_pkg::RAM_BASE, 2, 0, 0, 0, 1);
            transfer(memory_map_pkg::RAM_BASE, 2, 1, 0, 0, 1);

            // Reservations are 16-byte coherence lines with matching size/privilege.
            transfer(memory_map_pkg::RAM_BASE, 2, 0, 1, 1);
            transfer(memory_map_pkg::RAM_BASE + 4, 2, 1, 1, 1);
            failed_store(memory_map_pkg::RAM_BASE);
            transfer(memory_map_pkg::RAM_BASE, 2, 0, 1, 1);
            failed_store(memory_map_pkg::RAM_BASE, 1);
            transfer(memory_map_pkg::RAM_BASE, 2, 0, 1, 1);
            failed_store(memory_map_pkg::RAM_BASE, 2, 0);
            transfer(memory_map_pkg::RAM_BASE, 2, 0, 1, 1);
            failed_store(memory_map_pkg::RAM_BASE + 16);
            transfer(memory_map_pkg::RAM_BASE, 2, 0, 1, 1);
            transfer(memory_map_pkg::RAM_BASE + 8, 2, 1);
            failed_store(memory_map_pkg::RAM_BASE);
            transfer(memory_map_pkg::RAM_BASE, 2, 0, 1, 1);
            transfer(memory_map_pkg::RAM_BASE, 2, 0, 0, 0, 1);
            failed_store(memory_map_pkg::RAM_BASE);
            // LR and SC outside installed RAM: beyond it, at the MMIO base and
            // at the ROM base.
            refused(memory_map_pkg::RAM_BASE + soc_config_pkg::RAM_BYTES, 2, 0, 1);
            refused(memory_map_pkg::RAM_BASE + soc_config_pkg::RAM_BYTES, 2, 1, 1);
            refused(memory_map_pkg::MMIO_BASE, 2, 0, 1);
            refused(memory_map_pkg::MMIO_BASE, 2, 1, 1);
            refused(memory_map_pkg::BOOT_ROM_BASE, 2, 0, 1);
            refused(memory_map_pkg::BOOT_ROM_BASE, 2, 1, 1);

            // The store addresses share/differ from the completing LR's granule.
            // The last two trials replace an older, different-granule reservation.
            adjacent_store(memory_map_pkg::RAM_BASE, memory_map_pkg::RAM_BASE + 4, 1);
            adjacent_store(memory_map_pkg::RAM_BASE, memory_map_pkg::RAM_BASE + 16, 0);
            adjacent_store(memory_map_pkg::RAM_BASE + 16, memory_map_pkg::RAM_BASE, 0, 1);
            adjacent_store(memory_map_pkg::RAM_BASE + 16, memory_map_pkg::RAM_BASE + 16, 1, 1);

            // An idle address phase spans the LR completion. SC begins in the
            // following cycle, the first permitted exclusive address phase.
            address_phase(memory_map_pkg::RAM_BASE, 2, 0, 1);
            wait_data();
            @(negedge clk);
            contract.memory.data_wait = 1'b0;
            cycle();
            contract.memory.data_wait = 1'b1;
            transfer(memory_map_pkg::RAM_BASE, 2, 1, 1, 1);
            failed_store(memory_map_pkg::RAM_BASE);

            // Maintenance waits for the older data phase before requesting clean.
            // Five edges cover IDLE through READY, so a fence that skips the wait
            // completes inside this window. Ready is low throughout.
            address_phase(memory_map_pkg::RAM_BASE, 2, 1);
            wait_data();
            @(negedge clk);
            fence_d_vld = 1'b1;
            repeat (5) begin
                cycle();
                assert (!contract.dut.access.clean)
                else begin
                    $fatal(1, "Fence clean overtook an older data transfer");
                end
                assert (!fence_rdy)
                else begin
                    $fatal(1, "Fence completed before its clean");
                end
            end
            @(negedge clk);
            contract.memory.data_wait = 1'b0;
            cycle();
            @(negedge clk);
            contract.memory.data_wait = 1'b1;
            assert (contract.dut.access.clean && !fence_rdy)
            else begin
                $fatal(1, "Fence failed to clean after the older transfer drained");
            end
            cycle();
            cycle();
            assert (fence_rdy)
            else begin
                $fatal(1, "Fence did not complete after clean and release");
            end
            cycle();
            assert (!fence_rdy)
            else begin
                $fatal(1, "fence_rdy outlasted its completion edge");
            end
            @(negedge clk);
            fence_d_vld = 1'b0;

            // Reset cancels a write in another 16-byte granule and clears the LR reservation.
            transfer(memory_map_pkg::RAM_BASE, 2, 0, 1, 1);
            address_phase(memory_map_pkg::RAM_BASE + 16, 2, 1);
            wait_data();
            @(negedge clk);
            n_rst = 1'b0;
            data = '0;
            #1;
            assert (!contract.memory.data_read && !contract.memory.data_write && !contract.memory.instruction_read)
            else begin
                $fatal(1, "Reset leaked a held request");
            end
            cycle();
            @(negedge clk);
            n_rst = 1'b1;
            failed_store(memory_map_pkg::RAM_BASE);

            // Instruction word selection crosses the upper half of a Prism beat.
            // Each fetch returns the AHB word containing its address:
            // trial 0 word at +4, trial 1 halfword at +6 (the beat's last
            // halfword), trial 2 halfword at +2.
            for (int trial = 0; trial < 3; trial++) begin
                @(negedge clk);
                instruction.haddr = memory_map_pkg::RAM_BASE + (trial == 0 ? 4 : (trial == 1 ? 6 : 2));
                instruction.hsize = trial == 0 ? 2 : 1;
                instruction.htrans = 2'b10;
                instruction.hexcl = 1'b1;
                cycle();
                @(negedge clk);
                instruction.htrans = 0;
                repeat (3) begin
                    cycle();
                    assert (contract.memory.instruction_read && !instruction_response.hready &&
                            contract.memory.instruction_address == memory_map_pkg::RAM_BASE)
                    else begin
                        $fatal(1, "Instruction address was not held as an aligned beat");
                    end
                end
                @(negedge clk);
                contract.memory.instruction_wait = 1'b0;
                #1;
                assert (instruction_response.hready && !instruction_response.hexokay &&
                        instruction_response.hrdata == (trial == 2 ? 32'h44332211 : 32'h88776655))
                else begin
                    $fatal(1, "Instruction bridge returned the wrong word or exclusive response trial=%0d", trial);
                end
                cycle();
                @(negedge clk);
                contract.memory.instruction_wait = 1'b1;
            end
            // halted rises while a read waits in the fabric. The cache sees halt
            // only after that read completes with its data; halted then holds.
            address_phase(memory_map_pkg::RAM_BASE + 4, 2, 0);
            wait_data();
            @(negedge clk);
            halted = 1'b1;
            repeat (3) begin
                #1;
                assert (!contract.dut.access.halt && !flushed && contract.memory.data_read)
                else begin
                    $fatal(1, "Halt reached the cache during an outstanding data transfer");
                end
                cycle();
            end
            @(negedge clk);
            contract.memory.data_wait = 1'b0;
            #1;
            assert (data_response.hready && !data_response.hresp && data_response.hrdata == 32'h88776655 &&
                    !contract.dut.access.halt)
            else begin
                $fatal(1, "Data transfer pending at halt did not complete with its data");
            end
            cycle();
            @(negedge clk);
            contract.memory.data_wait = 1'b1;
            #1;
            assert (contract.dut.access.halt && flushed)
            else begin
                $fatal(1, "Halt completion requires drained instruction and data channels");
            end

            done = 1'b1;
        end

        initial begin
            repeat (2000) begin
                cycle();
            end
            if (!done) begin
                $fatal(1, "Adapter contract timeout");
            end
        end
