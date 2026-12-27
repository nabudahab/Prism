// Every CSR address, and encodings whose reserved or unused fields are nonzero. A set with
// a zero register writes a CSR without changing it: it traps for each address that the tile
// does not implement and for each read-only one, whose plain read retires. FENCE and FENCE.I
// ignore their rd, rs1 and immediate fields.
// Run: make sim source/core_tiles/serv/core.toml BENCH=core_tile_tb CASE=directed

        localparam int WORDS = 8192;
        localparam logic [31:0] HART_ID = 32'h12345678;
        localparam logic [31:0] HANDLER = BASE + 32'h6000;
        localparam int FIRST = 8; // word index of the first encoding under test
        localparam int HANDLER_LENGTH = 4;
        `include "core_tile_tb_environment.svh"
        int length = FIRST;
        bit traps_expected[WORDS];

        function automatic bit implemented(input logic [11:0] address);
            return address inside {12'h300, 12'h301, 12'h304, 12'h305, 12'h306, 12'h30a, 12'h310, 12'h31a, 12'h320,
                [12'h340:12'h344], 12'h7c0, 12'hb00, 12'hb02, 12'hb80, 12'hb82, 12'hc00, 12'hc02, 12'hc80, 12'hc82,
                [12'hf11:12'hf15]};
        endfunction

        task automatic add(input logic [31:0] instruction, input bit traps);
            memory[length] = instruction;
            traps_expected[length] = traps;
            length++;
        endtask

        initial begin
            datapath_report_pkg::retirement_t entry;
            int index;
            int count;
            latency = 0;
            reset();
            foreach (memory[i]) begin
                memory[i] = 32'h00000013; // addi x0, x0, 0
            end
            memory[0] = 32'h00006097; // auipc x1, 6
            memory[1] = 32'h30509073; // csrrw x0, mtvec, x1
            memory[2] = 32'h00000113; // addi x2, x0, 0
            memory[3] = 32'h00300193; // addi x3, x0, 3
            memory[HANDLER[14:2]] = 32'h34102573; // csrrs x10, mepc, x0
            memory[HANDLER[14:2] + 1] = 32'h00450513; // addi x10, x10, 4
            memory[HANDLER[14:2] + 2] = 32'h34151073; // csrrw x0, mepc, x10
            memory[HANDLER[14:2] + 3] = 32'h30200073; // mret
            for (int address = 0; address < 4096; address++) begin
                add({12'(address), 20'h122f3}, !implemented(12'(address)) || address >= 12'hc00); // csrrs x5, address, x2
                if (implemented(12'(address))) begin
                    add({12'(address), 20'h022f3}, 1'b0); // csrrs x5, address, x0
                end
            end
            add(32'h3f01c18f, 1'b1); // FENCE's opcode with funct3 = 4
            add(32'hfff1818f, 1'b0); // fence with rd = x3, rs1 = x3 and every immediate bit set
            add(32'h0001918f, 1'b0); // fence.i with rd = x3 and rs1 = x3, whose value is odd
            add(32'h10500173, 1'b1); // wfi with rd = x2
            add(32'h1051a073, 1'b1); // csrrs x0, 0x105, x3: an absent CSR with the immediate of WFI
            add(32'h00018213, 1'b0); // addi x4, x3, 0
            n_rst = 1'b1;

            count = FIRST;
            for (index = FIRST; index < length; index++) begin
                count++;
                wait_record(count, entry);
                assert (entry.pc == BASE + 32'(4 * index) && entry.trap == traps_expected[index] &&
                    (!entry.trap || (entry.cause == 32'd2 && entry.instruction == memory[index])))
                else begin
                    $fatal(1, "Word %0d, %08x: record of pc=%08x with trap=%b cause=%0d", index, memory[index], entry.pc,
                        entry.trap, entry.cause);
                end
                if (memory[index] == 32'h301022f3 || memory[index] == 32'hf14022f3) begin
                    assert (entry.rd_value == (memory[index][31:20] == 12'h301 ? 32'h40000100 : HART_ID))
                    else begin
                        $fatal(1, "%08x read %08x", memory[index], entry.rd_value);
                    end
                end
                if (entry.trap) begin
                    count += HANDLER_LENGTH;
                end
            end
            assert (entry.rd_value == 32'd3)
            else begin
                $fatal(1, "A fence wrote its rd: x3=%08x", entry.rd_value);
            end
            $display("CASE core_tile encodings");
            done = 1'b1;
        end
