// CSR instructions that write a CSR which changes on its own while they execute. Forces
// the data cache's writeback_failed for one cycle at every offset around an instruction
// that writes MWBERR, and runs a set of mcycle or mcycleh with zero at every offset
// around a wrap of mcycle[31:0]. Checks that each loss is either in the value that the
// instruction read or recorded after it, that a set keeps VALID, and that the 64-bit
// count wraps once.
// Run: make sim source/core_tiles/serv/core.toml BENCH=core_tile_tb CASE=directed

        localparam int WORDS = 1024;
        localparam logic [31:0] HART_ID = 0;
        localparam int INSTRUCTION_CYCLES = 32 / core_uarch_pkg::DATAPATH_BITS + 16; // more than one instruction takes
        localparam logic [31:0] LINE_A = BASE + 32'h100;
        localparam logic [31:0] LINE_B = BASE + 32'h240;
        `include "core_tile_tb_environment.svh"
        datapath_report_pkg::retirement_t entry;

        logic losing = 1'b0;
        logic [31:0] lost_line = '0;
        logic fetched; // the instruction under test arrives on the next edge

        assign fetched = dut.fetch.hit && dut.fetch.address == BASE + 32'h10;
        always @(losing or lost_line) begin
            force dut.data.writeback_failed = losing;
            force dut.data.writeback_failed_line = lost_line;
        end

        // Lose a line on one rising edge.
        task automatic lose(input logic [31:0] line);
            losing = 1'b1;
            lost_line = line;
            @(negedge clk);
            losing = 1'b0;
        endtask

        // Word 4 is the instruction under test and word 24 reads MWBERR after it.
        // LINE_B is lost delay cycles after the fetch of word 4 completes.
        task automatic race(input logic [31:0] instruction, input bit earlier, input int delay);
            reset();
            foreach (memory[i]) begin
                memory[i] = 32'h00000013; // addi x0, x0, 0
            end
            memory[4] = instruction;
            memory[24] = 32'h7c0023f3; // csrrs x7, mwberr, x0
            n_rst = 1'b1;
            if (earlier) begin
                @(negedge clk);
                lose(LINE_A);
            end
            while (!fetched) begin
                @(negedge clk);
            end
            repeat (delay) begin
                @(negedge clk);
            end
            lose(LINE_B);
            wait_record(25, entry);
            assert (records[4].rd == 5'd5 && entry.rd == 5'd7)
            else begin
                $fatal(1, "MWBERR reads are not at records 4 and 24");
            end
        endtask

        // 64-bit count after a set of mcycle or mcycleh that starts near the wrap.
        task automatic wrap(input logic [31:0] instruction, input int distance);
            logic [63:0] count;
            reset();
            foreach (memory[i]) begin
                memory[i] = 32'h00000013; // addi x0, x0, 0
            end
            // CSRRS with rs1=x0 suppresses the write. Use a writable register holding zero.
            memory[0] = 32'h00000213; // addi x4, x0, 0
            memory[1] = {12'(-distance), 20'h00193}; // addi x3, x0, -distance
            memory[2] = 32'hb8001073; // csrrw x0, mcycleh, x0
            memory[3] = 32'hb0019073; // csrrw x0, mcycle, x3
            memory[4] = instruction;
            memory[20] = 32'hb8002373; // csrrs x6, mcycleh, x0
            memory[21] = 32'hb00023f3; // csrrs x7, mcycle, x0
            n_rst = 1'b1;
            wait_record(22, entry);
            assert (records[4].rs1_value == 0)
            else begin
                $fatal(1, "Counter set mask in x4: expected zero, got %08x", records[4].rs1_value);
            end
            count = {records[20].rd_value, entry.rd_value};
            assert (count[63:32] == 32'd1 && count[31:0] < 32'd2000)
            else begin
                $fatal(1, "%08x, %0d cycles before mcycle wraps: count %016x", instruction, distance, count);
            end
        endtask

        initial begin
            logic [31:0] first;
            logic [31:0] second;
            latency = 1;
            for (int delay = 0; delay < INSTRUCTION_CYCLES; delay++) begin
                race(32'h7c01f2f3, 1'b0, delay); // csrrci x5, mwberr, 3
                first = records[4].rd_value;
                second = entry.rd_value;
                assert ((first[0] && first[31:2] == LINE_B[31:2] && !second[0]) ||
                    (!first[0] && second == (LINE_B | 32'd1)))
                else begin
                    $fatal(1, "Loss %0d cycles after the fetch: read-and-clear %08x, then %08x", delay, first, second);
                end

                race(32'h7c01f2f3, 1'b1, delay); // csrrci x5, mwberr, 3
                first = records[4].rd_value;
                second = entry.rd_value;
                assert (first[0] && first[31:2] == LINE_A[31:2] &&
                    (first[1] ? !second[0] : second == (LINE_B | 32'd1)))
                else begin
                    $fatal(1, "Second loss %0d cycles after the fetch: read-and-clear %08x, then %08x", delay, first,
                        second);
                end

                race(32'h7c0162f3, 1'b0, delay); // csrrsi x5, mwberr, 2
                assert (entry.rd_value == (LINE_B | 32'd1))
                else begin
                    $fatal(1, "Loss %0d cycles after the fetch: set, then %08x", delay, entry.rd_value);
                end
            end

            for (int distance = 1; distance < 3 * INSTRUCTION_CYCLES; distance++) begin
                wrap(32'hb0022073, distance); // csrrs x0, mcycle, x4
                wrap(32'hb8022073, distance); // csrrs x0, mcycleh, x4
            end
            $display("CASE core_tile CSR updates");
            done = 1'b1;
        end
