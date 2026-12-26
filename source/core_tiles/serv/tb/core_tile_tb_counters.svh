// mcycle, minstret, mcountinhibit and mcause as a program sees them. Checks that the
// differences between mcycle reads equal the clocks between those instructions, that
// minstret counts each retirement once, that a write replaces the writer's own increment,
// that a retirement carries into minstreth for the next read, that the unprivileged
// addresses read the same counters, that each inhibit bit stops its counter and that
// mcycle counts exactly the clocks between two changes of CY. mcause keeps all 32
// written bits and reads zero after a second reset.
// Run: make sim source/core_tiles/serv/core.toml BENCH=core_tile_tb CASE=directed

        localparam int WORDS = 1024;
        localparam logic [31:0] HART_ID = 0;
        localparam logic [2:0] RW = 3'b001;
        localparam logic [2:0] RS = 3'b010;
        localparam logic [2:0] RC = 3'b011;
        localparam logic [2:0] RWI = 3'b101;
        localparam logic [31:0] NOP = 32'h00000013; // addi x0, x0, 0
        `include "core_tile_tb_environment.svh"
        int length; // instructions of the program

        function automatic logic [31:0] csr(input logic [2:0] operation, input logic [4:0] rd,
                                            input logic [11:0] address, input logic [4:0] source);
            return {address, source, operation, rd, 7'b1110011};
        endfunction

        task automatic start();
            reset();
            foreach (memory[i]) begin
                memory[i] = NOP;
            end
            length = 0;
        endtask

        task automatic add(input logic [31:0] instruction);
            memory[length] = instruction;
            length++;
        endtask

        task automatic expect_value(input string name, input int index, input logic [31:0] value);
            datapath_report_pkg::retirement_t entry;
            wait_record(index + 1, entry);
            assert (!entry.trap && entry.rd_value == value)
            else begin
                $fatal(1, "%s: trap=%b, read %08x instead of %08x", name, entry.trap, entry.rd_value, value);
            end
        endtask

        // Clock of the record and value of a counter read.
        task automatic timestamp(input int index, output int clock, output logic [31:0] value);
            datapath_report_pkg::retirement_t entry;
            wait_record(index + 1, entry);
            clock = cycles;
            value = entry.rd_value;
        endtask

        initial begin
            int clocks[4];
            logic [31:0] values[4];
            for (int edges = 0; edges <= 5; edges += 5) begin
                latency = edges;

                start();
                add(csr(RS, 5'd5, 12'hb00, 5'd0)); // csrr x5, mcycle
                add(csr(RS, 5'd5, 12'hc00, 5'd0)); // csrr x5, cycle
                add(NOP);
                add(NOP);
                add(NOP);
                add(csr(RS, 5'd5, 12'hb00, 5'd0)); // csrr x5, mcycle
                add(NOP);
                add(csr(RS, 5'd5, 12'hb00, 5'd0)); // csrr x5, mcycle
                n_rst = 1'b1;
                timestamp(0, clocks[0], values[0]);
                timestamp(1, clocks[1], values[1]);
                timestamp(5, clocks[2], values[2]);
                timestamp(7, clocks[3], values[3]);
                for (int i = 1; i < 4; i++) begin
                    assert (values[i] - values[i - 1] == 32'(clocks[i] - clocks[i - 1]))
                    else begin
                        $fatal(1, "mcycle advanced by %0d in %0d clocks", values[i] - values[i - 1],
                            clocks[i] - clocks[i - 1]);
                    end
                end

                start();
                add(csr(RWI, 5'd0, 12'h320, 5'd1)); // csrwi mcountinhibit, 1 (CY)
                add(csr(RS, 5'd5, 12'hb00, 5'd0)); // csrr x5, mcycle
                add(NOP);
                add(NOP);
                add(csr(RS, 5'd5, 12'hb00, 5'd0)); // csrr x5, mcycle
                add(csr(RWI, 5'd5, 12'h320, 5'd31)); // csrrwi x5, mcountinhibit, 31
                add(csr(RWI, 5'd5, 12'h320, 5'd0)); // csrrwi x5, mcountinhibit, 0
                add(csr(RS, 5'd5, 12'h320, 5'd0)); // csrr x5, mcountinhibit
                add(csr(RS, 5'd5, 12'hb00, 5'd0)); // csrr x5, mcycle
                add(csr(RS, 5'd5, 12'hb00, 5'd0)); // csrr x5, mcycle
                n_rst = 1'b1;
                timestamp(1, clocks[0], values[0]);
                expect_value("mcycle while CY is set", 4, values[0]);
                expect_value("mcountinhibit with CY", 5, 32'd1);
                expect_value("mcountinhibit with CY and IR", 6, 32'd5);
                expect_value("mcountinhibit cleared", 7, 32'd0);
                timestamp(8, clocks[1], values[1]);
                timestamp(9, clocks[2], values[2]);
                assert (values[2] - values[1] == 32'(clocks[2] - clocks[1]))
                else begin
                    $fatal(1, "mcycle did not resume: %08x, then %08x", values[1], values[2]);
                end

                // CY is clear for gap instructions, which end at any point of a counter step.
                for (int gap = 0; gap < 4; gap++) begin
                    start();
                    add(csr(RWI, 5'd0, 12'h320, 5'd1)); // csrwi mcountinhibit, 1 (CY)
                    add(csr(RS, 5'd5, 12'hb00, 5'd0)); // csrr x5, mcycle
                    add(csr(RWI, 5'd0, 12'h320, 5'd0)); // csrwi mcountinhibit, 0
                    repeat (gap) begin
                        add(NOP);
                    end
                    add(csr(RWI, 5'd0, 12'h320, 5'd1)); // csrwi mcountinhibit, 1
                    add(csr(RS, 5'd5, 12'hb00, 5'd0)); // csrr x5, mcycle
                    add(csr(RWI, 5'd0, 12'h320, 5'd0)); // csrwi mcountinhibit, 0
                    add(NOP);
                    add(csr(RS, 5'd5, 12'hb00, 5'd0)); // csrr x5, mcycle
                    add(NOP);
                    add(csr(RWI, 5'd0, 12'h320, 5'd1)); // csrwi mcountinhibit, 1
                    add(csr(RS, 5'd5, 12'hb00, 5'd0)); // csrr x5, mcycle
                    n_rst = 1'b1;
                    timestamp(1, clocks[0], values[0]);
                    timestamp(2, clocks[0], values[3]); // CY clears.
                    timestamp(3 + gap, clocks[1], values[3]); // CY sets.
                    timestamp(4 + gap, clocks[2], values[1]);
                    assert (values[1] - values[0] == 32'(clocks[1] - clocks[0]))
                    else begin
                        $fatal(1, "mcycle counted %0d of %0d clocks with CY clear", values[1] - values[0],
                            clocks[1] - clocks[0]);
                    end
                    timestamp(5 + gap, clocks[0], values[3]); // CY clears.
                    timestamp(7 + gap, clocks[1], values[2]);
                    timestamp(9 + gap, clocks[2], values[3]); // CY sets.
                    timestamp(10 + gap, clocks[3], values[3]);
                    assert (values[2] - values[1] == 32'(clocks[1] - clocks[0]) &&
                        values[3] - values[2] == 32'(clocks[2] - clocks[1]))
                    else begin
                        $fatal(1, "mcycle counted %0d of %0d clocks before a read and %0d of %0d after it",
                            values[2] - values[1], clocks[1] - clocks[0], values[3] - values[2], clocks[2] - clocks[1]);
                    end
                end

                start();
                add(csr(RS, 5'd5, 12'hb02, 5'd0)); // csrr x5, minstret: nothing has retired
                add(NOP);
                add(csr(RS, 5'd5, 12'hc02, 5'd0)); // csrr x5, instret
                add(32'hfff00193); // addi x3, x0, -1
                add(csr(RWI, 5'd0, 12'hb82, 5'd5)); // csrwi minstreth, 5
                add(csr(RW, 5'd5, 12'hb02, 5'd3)); // csrrw x5, minstret, x3
                add(csr(RS, 5'd5, 12'hb82, 5'd0)); // csrr x5, minstreth
                add(csr(RS, 5'd5, 12'hb02, 5'd0)); // csrr x5, minstret
                add(csr(RS, 5'd5, 12'hb82, 5'd0)); // csrr x5, minstreth
                add(csr(RW, 5'd0, 12'hb02, 5'd3)); // csrw minstret, x3
                add(NOP);
                add(csr(RS, 5'd5, 12'hc82, 5'd0)); // csrr x5, instreth
                add(csr(RC, 5'd5, 12'hb02, 5'd3)); // csrrc x5, minstret, x3
                add(csr(RS, 5'd5, 12'hb02, 5'd0)); // csrr x5, minstret
                add(csr(RWI, 5'd0, 12'h320, 5'd4)); // csrwi mcountinhibit, 4 (IR)
                add(NOP);
                add(csr(RS, 5'd5, 12'hb02, 5'd0)); // csrr x5, minstret
                add(csr(RWI, 5'd0, 12'h320, 5'd0)); // csrwi mcountinhibit, 0
                add(NOP);
                add(csr(RS, 5'd5, 12'hb02, 5'd0)); // csrr x5, minstret
                n_rst = 1'b1;
                expect_value("minstret at reset", 0, 32'd0);
                expect_value("instret after two instructions", 2, 32'd2);
                // The write of minstreth replaced its own increment.
                expect_value("minstret after four counted instructions", 5, 32'd4);
                expect_value("minstreth before the carry", 6, 32'd5);
                expect_value("minstret after the carry", 7, 32'd0);
                expect_value("minstreth after the carry", 8, 32'd6);
                expect_value("instreth one instruction after minstret = -1", 11, 32'd7);
                expect_value("minstret read by csrrc", 12, 32'd1);
                expect_value("minstret after csrrc cleared it", 13, 32'd0);
                // The instruction that changes IR counts under the old value.
                expect_value("minstret while IR is set", 16, 32'd2);
                expect_value("minstret after IR is clear", 19, 32'd3);

                start();
                add(csr(RS, 5'd5, 12'h342, 5'd0)); // csrr x5, mcause
                add(32'hdeadc1b7); // lui x3, 0xdeadc
                add(32'heef18193); // addi x3, x3, -273
                add(csr(RW, 5'd5, 12'h342, 5'd3)); // csrrw x5, mcause, x3
                add(csr(RC, 5'd5, 12'h342, 5'd3)); // csrrc x5, mcause, x3
                add(csr(RW, 5'd5, 12'h342, 5'd3)); // csrrw x5, mcause, x3
                n_rst = 1'b1;
                expect_value("mcause after reset", 0, 32'd0);
                expect_value("mcause before its first write", 3, 32'd0);
                expect_value("mcause after csrrw", 4, 32'hdeadbeef);
                expect_value("mcause after csrrc", 5, 32'd0);
            end
            $display("CASE core_tile counters");
            done = 1'b1;
        end
