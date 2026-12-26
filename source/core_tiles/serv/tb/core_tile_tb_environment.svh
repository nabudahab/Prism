// Shared fixture for the cases of core_tile_tb: a SERV core_tile with a delayed-memory
// model of WORDS words at RAM_BASE, where the core also starts. The including case
// defines WORDS and HART_ID and owns memory, latency, the interrupt levels, the failing
// beat and n_rst. records collects every retirement and trap entry since reset. Checks
// that a waiting request holds its fields, that maintenance never meets a request, as the
// direct connection of icache_if.vh and dcache_if.vh requires, that no request leaves the
// model and that record order is contiguous. done ends the clock.

        localparam logic [31:0] BASE = memory_map_pkg::RAM_BASE;
        bit done = 1'b0;
        import datapath_report_pkg::*;
        logic clk = 1'b0;
        logic n_rst = 1'b0;
        logic soft_irq = 1'b0;
        logic timer_irq = 1'b0;
        logic external_irq = 1'b0;
        logic halted;
        logic flushed;
        int latency = 2; // edges each beat waits
        logic fail = 1'b0; // Beats at fail_address complete with an error.
        logic [31:0] fail_address = '0; // beat address
        logic [31:0] memory[WORDS];
        int cycles = 0;
        int stores = 0; // completed fabric writes
        retirement_t records[$];

        typedef struct packed {
            logic read;
            logic write;
            logic [31:0] address;
            logic [63:0] write_data;
            logic [7:0] mask;
        } request_t;
        request_t instruction_request;
        request_t data_request;
        request_t instruction_held;
        request_t data_held;
        int instruction_age = 0; // edges the held request has waited
        int data_age = 0;

        cache_fabric_if bus();
        coherent_bus_if coherent();
        datapath_report_if report();
        assign coherent.shared = 1'b0;
        assign coherent.upgrade_wait = 1'b0;
        assign coherent.lock_wait = 1'b0;
        assign coherent.snoop_command = coherence_pkg::SNOOP_NONE;
        assign coherent.snoop_address = '0;

        core_tile #(.RESET_PC(BASE), .HART_ID(HART_ID)) dut (
            .clk(clk), .n_rst(n_rst), .cache_bus(bus), .coherent(coherent), .report(report),
            .halted(halted), .flushed(flushed),
            .soft_irq(soft_irq), .timer_irq(timer_irq), .external_irq(external_irq)
        );

        always #5 begin
            if (!done) begin
                clk = !clk;
            end
        end

        function automatic int unsigned word_index(input logic [31:0] address);
            return (address - BASE) >> 2;
        endfunction

        assign instruction_request = '{read: bus.instruction_read, write: 1'b0,
            address: bus.instruction_address, write_data: '0, mask: '0};
        assign data_request = '{read: bus.data_read, write: bus.data_write, address: bus.data_address,
            write_data: bus.data_write ? bus.data_write_data : '0, mask: bus.data_write ? bus.data_mask : '0};
        assign bus.instruction_wait = instruction_age < latency;
        assign bus.data_wait = data_age < latency;
        assign bus.instruction_error = fail && bus.instruction_address == fail_address;
        assign bus.data_error = fail && bus.data_address == fail_address;
        assign bus.instruction_data = {memory[word_index(bus.instruction_address) + 1],
            memory[word_index(bus.instruction_address)]};
        assign bus.data_read_data = {memory[word_index(bus.data_address) + 1],
            memory[word_index(bus.data_address)]};

        always @(posedge clk) begin
            if (!n_rst) begin
                instruction_age <= 0;
                data_age <= 0;
                cycles <= 0;
                stores <= 0;
            end
            else begin
                cycles <= cycles + 1;
                instruction_held <= instruction_request;
                data_held <= data_request;
                instruction_age <= bus.instruction_read && bus.instruction_wait ? instruction_age + 1 : 0;
                data_age <= (bus.data_read || bus.data_write) && bus.data_wait ? data_age + 1 : 0;
                assert (instruction_age == 0 || instruction_request == instruction_held)
                else begin
                    $fatal(1, "Fetch changed while waiting");
                end
                assert (data_age == 0 || data_request == data_held)
                else begin
                    $fatal(1, "Data access changed while waiting");
                end
                assert (!(dut.fetch.invalidate && dut.fetch.read_enable) &&
                    !(dut.data.clean && (dut.data.read_enable || dut.data.write_enable)))
                else begin
                    $fatal(1, "Maintenance during a request");
                end
                assert (!(bus.instruction_read && !bus.instruction_wait && !bus.instruction_error) ||
                    word_index(bus.instruction_address) < WORDS)
                else begin
                    $fatal(1, "Fetch outside RAM at %08x", bus.instruction_address);
                end
                if ((bus.data_read || bus.data_write) && !bus.data_wait && !bus.data_error) begin
                    assert (word_index(bus.data_address) < WORDS)
                    else begin
                        $fatal(1, "Data access outside RAM at %08x", bus.data_address);
                    end
                    if (bus.data_write) begin
                        stores <= stores + 1;
                        for (int lane = 0; lane < 8; lane++) begin
                            if (bus.data_mask[lane]) begin
                                memory[word_index(bus.data_address) + lane / 4][8 * (lane % 4) +: 8]
                                    <= bus.data_write_data[8 * lane +: 8];
                            end
                        end
                    end
                end
            end
        end

        always @(negedge clk) begin
            #2;
            if (n_rst && report.retired[0].valid) begin
                assert (report.retired[0].order == 64'(records.size()))
                else begin
                    $fatal(1, "Repeated or missing record");
                end
                records.push_back(report.retired[0]);
            end
        end

        // Hold reset over several edges and discard the previous run's records.
        task automatic reset();
            @(negedge clk);
            n_rst = 1'b0;
            soft_irq = 1'b0;
            timer_irq = 1'b0;
            external_irq = 1'b0;
            fail = 1'b0;
            repeat (3) begin
                @(negedge clk);
            end
            records.delete();
        endtask

        // Wait until count records exist and return the last of them.
        task automatic wait_record(input int count, output retirement_t entry);
            int limit = cycles + 5000;
            while (records.size() < count) begin
                @(negedge clk);
                #3;
                assert (cycles < limit)
                else begin
                    $fatal(1, "No record %0d within 5000 cycles", count);
                end
            end
            entry = records[count - 1];
        endtask
