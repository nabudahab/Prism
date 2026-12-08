`timescale 1ns/1ps
`include "mmio_if.vh"

// Nine independent dma instances, one per case, each with a register host,
// bench-driven request lines and a byte-addressed memory device on the master
// port with programmable waits and beat errors. The memory holds 4 KiB and
// aliases every address into it, so beat addresses are checked exactly while
// data repeats every 4 KiB. Each fixture records completed
// beats, checks that a stalled request stays stable, and compares lane
// placement, memory contents and channel progress with a unit-copy model.
// cases[0] registers: reset values, byte merging, byte-0 effects, illegal accesses, busy-write protection.
// cases[1] transfers: every unit size, offset and increment setting; SOURCE crossing 4 KiB; read and write beats with address bits 31:12 set; zero count; refused starts; stop and restart.
// cases[2] pacing: requests 1 and 31 gate units; an accepted idle stop wins over a rising request; COUNT 65536 arms.
// cases[3] channels: both channels alternate units; a request-blocked channel or a held STOP to one channel leaves the other running.
// cases[4] errors: read and write failures stop one channel and keep its failed unit's registers.
// cases[5] irq: IRQ_ENABLE masking, IRQ_PENDING, the irq level, a flag set on the edge of its W1C, and a refused start beside a busy channel.
// cases[6] reset_transfer: asynchronous reset during a stalled read and a stalled write.
// cases[7] random_transfers: 200 seeded copies with random zero-to-five-cycle waits.
// cases[8] repeat: unpaced and paced REPEAT passes reload the start values, DONE and the IRQ per pass, COUNT zero, busy protection of REPEAT, an error ending a repeating channel.
// The memory device models a bus target, so a peripheral's side effects appear
// only as request-line changes the bench drives.
// Case files beside this bench use dma_tb_<case>.svh.
// Run: make sim source/soc/peripherals/dma/component.toml BENCH=dma_tb
module dma_tb;
    wire [8:0] done;
    for (genvar case_id = 0; case_id < 9; case_id++) begin : cases
        localparam int CASE_ID = case_id;
        logic clk = 0;
        logic n_rst = 0;
        logic [31:0] requests = 0;
        logic irq_level;
        bit case_done = 0;
        mmio_if bus();
        mmio_if memory();
        assign done[CASE_ID] = case_done;
        assign cases[case_id].bus.clk = clk;
        assign cases[case_id].bus.n_rst = n_rst;
        always #5 begin
            clk = !clk;
        end
        // Requests 1 and 31 exercise both ends of the connected request-number range.
        dma #(.REQUEST_PRESENT(32'h8000_0002)) dut(bus, memory, requests, irq_level);

        typedef struct packed {
            logic [31:0] address;
            logic write;
            logic [7:0] lanes;
            logic [63:0] data;
            logic error;
        } beat_t;
        beat_t history[$];
        beat_t held;
        bit stalled = 0;
        byte unsigned storage[4096];
        byte unsigned reference_memory[4096];
        int wait_cycles = 0;
        int age = 0;
        int fail_beat = -1;
        bit random_waits = 0;
        logic [31:0] seed = 32'h38a5_7c91 + 32'(CASE_ID);
        logic [31:0] expected_source[2];
        logic [31:0] expected_destination[2];
        int remaining[2];
        int unit_bytes[2];
        bit increment_source[2];
        bit increment_destination[2];
        bit armed[2];
        bit stopped[2];
        bit repeating[2]; // CONTROL.REPEAT of the started pass
        logic [31:0] pass_source[2]; // start values a REPEAT pass reloads
        logic [31:0] pass_destination[2];
        int pass_count[2];
        int passes[2]; // passes finished since the start
        bit pass_done[2]; // DONE from a finished REPEAT pass, until the bench clears it
        int in_flight = -1;
        logic [63:0] payload;
        int units[2];
        string trial;

        function automatic logic [31:0] random_word();
            seed ^= seed << 13;
            seed ^= seed >> 17;
            seed ^= seed << 5;
            return seed;
        endfunction

        task automatic check(input bit condition, input string message);
            if (!condition) begin
                $fatal(1, "DMA case=%0d trial=%s t=%0t beats=%0d: %s", CASE_ID, trial, $time, history.size(), message);
            end
        endtask

        always_comb begin
            cases[case_id].memory.ready = age >= wait_cycles;
            cases[case_id].memory.error = history.size() == fail_beat;
            cases[case_id].memory.read_data = 0;
            for (int lane = 0; lane < 8; lane++) begin
                cases[case_id].memory.read_data[8*lane +: 8] = storage[(cases[case_id].memory.address + 32'(lane)) % 4096];
            end
        end

        // A read captures the reference unit once. Its write completes that same unit,
        // even if firmware clears ENABLE or the request line falls between the beats.
        always @(posedge clk) begin : memory_device
            beat_t current;
            int channel;
            logic [7:0] lanes;
            logic [63:0] write_value;
            current = '{cases[case_id].memory.address, cases[case_id].memory.write, cases[case_id].memory.byte_enable, cases[case_id].memory.write_data, cases[case_id].memory.error};
            if (!n_rst) begin
                age = 0;
                stalled = 0;
                in_flight = -1;
            end
            else if (cases[case_id].memory.valid) begin
                if (stalled) begin
                    check(current.address == held.address && current.write == held.write &&
                        current.lanes == held.lanes && current.data == held.data, "request changed before completion");
                end
                held = current;
                stalled = !cases[case_id].memory.ready;
                if (cases[case_id].memory.ready) begin
                    channel = in_flight;
                    if (!cases[case_id].memory.write) begin
                        check(in_flight == -1, "read before preceding unit finishes");
                        channel = -1;
                        for (int candidate = 0; candidate < 2; candidate++) begin
                            if (armed[candidate] && remaining[candidate] > 0 &&
                                cases[case_id].memory.address == (expected_source[candidate] & 32'hffff_fff8)) begin
                                check(channel == -1, "ambiguous reference source");
                                channel = candidate;
                            end
                        end
                        check(channel >= 0, "unexpected source beat");
                        in_flight = channel;
                        payload = 0;
                        for (int lane = 0; lane < unit_bytes[channel]; lane++) begin
                            payload[8*lane +: 8] = reference_memory[(expected_source[channel] + 32'(lane)) % 4096];
                        end
                    end
                    check(channel >= 0, "write without a source read");
                    lanes = 8'((1 << unit_bytes[channel]) - 1);
                    if (cases[case_id].memory.write) begin
                        check(cases[case_id].memory.address == (expected_destination[channel] & 32'hffff_fff8), "destination beat address");
                        lanes <<= expected_destination[channel][2:0];
                        write_value = payload << (8 * expected_destination[channel][2:0]);
                        check(cases[case_id].memory.write_data == write_value, $sformatf("write lane data got=%h expected=%h", cases[case_id].memory.write_data, write_value));
                    end
                    else begin
                        lanes <<= expected_source[channel][2:0];
                    end
                    check(cases[case_id].memory.byte_enable == lanes, "unit byte lanes");
                    check(cases[case_id].dut.count[channel] == 32'(remaining[channel]), "COUNT changes before unit write completion");
                    check(cases[case_id].dut.busy[channel] && (!cases[case_id].dut.done[channel] || pass_done[channel]),
                        "BUSY/DONE before unit completion");
                    // Target responses change after every participant samples this edge.
                    #1;
                    history.push_back(current);
                    if (current.error) begin
                        armed[channel] = 0;
                        in_flight = -1;
                    end
                    else if (current.write) begin
                        for (int lane = 0; lane < 8; lane++) begin
                            if (current.lanes[lane]) begin
                                storage[(current.address + 32'(lane)) % 4096] = current.data[8*lane +: 8];
                            end
                        end
                        for (int lane = 0; lane < unit_bytes[channel]; lane++) begin
                            reference_memory[(expected_destination[channel] + 32'(lane)) % 4096] = payload[8*lane +: 8];
                        end
                        if (increment_source[channel]) begin
                            expected_source[channel] += 32'(unit_bytes[channel]);
                        end
                        if (increment_destination[channel]) begin
                            expected_destination[channel] += 32'(unit_bytes[channel]);
                        end
                        remaining[channel]--;
                        units[channel]++;
                        if (remaining[channel] == 0 && repeating[channel]) begin
                            expected_source[channel] = pass_source[channel];
                            expected_destination[channel] = pass_destination[channel];
                            remaining[channel] = pass_count[channel];
                            passes[channel]++;
                            pass_done[channel] = 1;
                        end
                        else if (remaining[channel] == 0) begin
                            armed[channel] = 0;
                        end
                        in_flight = -1;
                    end
                    age = 0;
                    if (random_waits) begin
                        wait_cycles = int'(random_word() % 6);
                    end
                    #1;
                    check(cases[case_id].dut.source[channel] == expected_source[channel] &&
                        cases[case_id].dut.destination[channel] == expected_destination[channel] &&
                        cases[case_id].dut.count[channel] == 32'(remaining[channel]), "progress updates only after successful write");
                    if (current.error) begin
                        check(!cases[case_id].dut.busy[channel] && cases[case_id].dut.done[channel] == pass_done[channel],
                            "error completion stops BUSY and preserves prior DONE");
                    end
                    else if (current.write) begin
                        check(cases[case_id].dut.busy[channel] == (remaining[channel] > 0 && !stopped[channel]), "BUSY completion edge");
                        check(cases[case_id].dut.done[channel] == (remaining[channel] == 0 || pass_done[channel]),
                            "DONE completion edge");
                    end
                end
                else begin
                    #1;
                    age++;
                end
            end
            else begin
                check(!stalled, "valid withdrawn before completion");
                #1;
                age = 0;
            end
        end

        task automatic raw_access(input bit writing, input logic [31:0] address,
            input logic [7:0] lanes, input logic [63:0] value,
            output logic [63:0] result, input bit error = 0);
            @(negedge clk);
            cases[case_id].bus.valid = 1;
            cases[case_id].bus.write = writing;
            cases[case_id].bus.address = address;
            cases[case_id].bus.byte_enable = lanes;
            cases[case_id].bus.write_data = value;
            #1;
            check(cases[case_id].bus.ready && cases[case_id].bus.error == error, "register completion/error");
            result = cases[case_id].bus.read_data;
            @(posedge clk);
            @(negedge clk);
            cases[case_id].bus.valid = 0;
        endtask

        task automatic write_word(input int offset, input logic [31:0] value, input logic [3:0] lanes = 4'hf);
            logic [63:0] ignored;
            raw_access(1, 32'(offset) & 32'hffff_fff8, offset[2] ? {lanes, 4'b0} : {4'b0, lanes},
                offset[2] ? {value, 32'b0} : {32'b0, value}, ignored);
        endtask

        task automatic expect_word(input int offset, input logic [31:0] value);
            logic [63:0] result;
            raw_access(0, 32'(offset) & 32'hffff_fff8, offset[2] ? 8'hf0 : 8'h0f, 0, result);
            check(result == (offset[2] ? {value, 32'b0} : {32'b0, value}),
                $sformatf("register offset=%h got=%h expected=%h", offset, result, value));
        endtask

        task automatic reset_case();
            @(negedge clk);
            n_rst = 0;
            cases[case_id].bus.valid = 0;
            requests = 0;
            #1;
            check(!irq_level && !cases[case_id].memory.valid, "reset output levels");
            for (int channel = 0; channel < 2; channel++) begin
                armed[channel] = 0;
                stopped[channel] = 0;
                repeating[channel] = 0;
                pass_done[channel] = 0;
                units[channel] = 0;
            end
            repeat (2) begin
                @(negedge clk);
            end
            history.delete();
            fail_beat = -1;
            n_rst = 1;
        endtask

        task automatic configure(input int channel, input int source_address, input int destination_address,
            input int count, input int size, input bit source_inc = 1, input bit destination_inc = 1,
            input int request_number = 0, input bit repeat_mode = 0);
            expected_source[channel] = 32'(source_address);
            expected_destination[channel] = 32'(destination_address);
            remaining[channel] = count;
            unit_bytes[channel] = 1 << size;
            increment_source[channel] = source_inc;
            increment_destination[channel] = destination_inc;
            repeating[channel] = repeat_mode;
            pass_source[channel] = 32'(source_address);
            pass_destination[channel] = 32'(destination_address);
            pass_count[channel] = count;
            write_word(channel * 32, 32'(source_address));
            write_word(channel * 32 + 4, 32'(destination_address));
            write_word(channel * 32 + 8, 32'(count));
            write_word(channel * 32 + 12, 32'((request_number << 8) | (int'(repeat_mode) << 5) |
                (int'(destination_inc) << 4) | (int'(source_inc) << 3) | (size << 1)));
        endtask

        task automatic start_channel(input int channel);
            logic [63:0] result;
            logic [31:0] control;
            raw_access(0, 32'(channel * 32 + 8), 8'hf0, 0, result);
            control = result[63:32];
            armed[channel] = remaining[channel] > 0;
            stopped[channel] = 0;
            passes[channel] = 0;
            pass_done[channel] = 0;
            write_word(channel * 32 + 12, control | 1);
        endtask

        // Keep W1C presented until the selected memory completion; the event on its
        // final edge must win, even though preceding wait edges also acknowledge it.
        task automatic acknowledge_on_beat(input bit writing, input logic [31:0] flags);
            wait (cases[case_id].memory.valid && cases[case_id].memory.write == writing);
            @(negedge clk);
            cases[case_id].bus.valid = 1;
            cases[case_id].bus.write = 1;
            cases[case_id].bus.address = 16;
            cases[case_id].bus.byte_enable = 1;
            cases[case_id].bus.write_data = {32'b0, flags};
            do begin
                @(posedge clk);
            end while (!cases[case_id].memory.ready);
            @(negedge clk);
            cases[case_id].bus.valid = 0;
        endtask

        task automatic await_stop(input int channel, input logic [31:0] status = 2);
            logic [63:0] result;
            int polls;
            polls = 0;
            do begin
                raw_access(0, 32'(channel * 32 + 16), 8'h0f, 0, result);
                polls++;
                check(polls < 1000, "channel stop timeout");
            end while (result[0]);
            check(result == {32'b0, status}, "final status");
            expect_word(channel * 32, expected_source[channel]);
            expect_word(channel * 32 + 4, expected_destination[channel]);
            expect_word(channel * 32 + 8, 32'(remaining[channel]));
            for (int address = 0; address < 4096; address++) begin
                check(storage[address] == reference_memory[address], "reference memory mismatch");
            end
        endtask

        initial begin : stimulus
            logic [63:0] result;
            logic [31:0] value;
            logic [31:0] merged;
            logic [31:0] snapshot[12];
            int before_beats;
            int size;
            int source_offset;
            int destination_offset;
            int count;
            bit source_inc;
            bit destination_inc;
            trial = "initial reset";
            cases[case_id].bus.valid = 0;
            cases[case_id].bus.write = 0;
            cases[case_id].bus.address = 0;
            cases[case_id].bus.byte_enable = 0;
            cases[case_id].bus.write_data = 0;
            for (int address = 0; address < 4096; address++) begin
                storage[address] = 8'((address * 37) ^ (address >> 3));
                reference_memory[address] = storage[address];
            end
            reset_case();
            case (CASE_ID)
                0: begin
                    `include "dma_tb_registers.svh"
                end

                1: begin
                    `include "dma_tb_transfers.svh"
                end

                2: begin
                    `include "dma_tb_pacing.svh"
                end

                3: begin
                    `include "dma_tb_channels.svh"
                end

                4: begin
                    `include "dma_tb_errors.svh"
                end

                5: begin
                    `include "dma_tb_irq.svh"
                end

                6: begin
                    `include "dma_tb_reset_transfer.svh"
                end

                7: begin
                    `include "dma_tb_random_transfers.svh"
                end

                8: begin
                    `include "dma_tb_repeat.svh"
                end
            endcase
            $display("PASS dma case=%0d beats=%0d seed=%h", CASE_ID, history.size(), seed);
            case_done = 1;
        end

        initial begin
            #2000000;
            check(case_done, "case timeout");
        end
    end

    initial begin
        wait (&done);
        $display("PASS dma_tb: nine cases");
        $finish;
    end
endmodule
