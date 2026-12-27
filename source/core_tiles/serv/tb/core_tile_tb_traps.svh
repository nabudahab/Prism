// Each synchronous exception in turn, at two memory latencies. The handler
// reads mepc, mcause, mtval and mstatus, then skips the instruction. Checks the trap
// record, the four CSR values, that a failed access leaves rd and memory unchanged,
// and that minstret counts only retirements.
// Run: make sim source/core_tiles/serv/core.toml BENCH=core_tile_tb CASE=directed

        localparam logic [31:0] HANDLER = BASE + 32'h200;
        localparam logic [31:0] FAILING = BASE + 32'h400; // beat that completes with an error
        localparam int HANDLER_LENGTH = 7;
        localparam int WORDS = 1024;
        localparam logic [31:0] HART_ID = 0;
        `include "core_tile_tb_environment.svh"

        // Execute the held instruction at word index 8 and check its trap.
        // x1 holds FAILING, x2 holds 0x55 and x3 starts at 0x77.
        task automatic expect_trap(input string name, input logic [31:0] instruction, input logic [31:0] cause,
                                   input logic [31:0] value, input logic [31:0] recorded);
            datapath_report_pkg::retirement_t entry;
            logic [31:0] observed[4];
            reset();
            foreach (memory[i]) begin
                memory[i] = 32'h00000013; // addi x0, x0, 0
            end
            memory[0] = 32'h00000097; // auipc x1, 0
            memory[1] = 32'h20008113; // addi x2, x1, 0x200
            memory[2] = 32'h30511073; // csrrw x0, mtvec, x2
            memory[3] = 32'h40008093; // addi x1, x1, 0x400
            memory[4] = 32'h05500113; // addi x2, x0, 0x55
            memory[5] = 32'h07700193; // addi x3, x0, 0x77
            memory[6] = 32'h30046073; // csrrsi x0, mstatus, 8
            memory[8] = instruction;
            memory[9] = 32'h00018213; // addi x4, x3, 0
            memory[10] = 32'hb02022f3; // csrrs x5, minstret, x0
            memory[128] = 32'h34102573; // csrrs x10, mepc, x0
            memory[129] = 32'h342025f3; // csrrs x11, mcause, x0
            memory[130] = 32'h34302673; // csrrs x12, mtval, x0
            memory[131] = 32'h300026f3; // csrrs x13, mstatus, x0
            memory[132] = 32'h00450513; // addi x10, x10, 4
            memory[133] = 32'h34151073; // csrrw x0, mepc, x10
            memory[134] = 32'h30200073; // mret
            memory[256] = 32'h12345678;
            memory[257] = 32'h9abcdef0;
            fail = 1'b1;
            fail_address = cause == 32'd1 ? BASE + 32'h20 : FAILING;
            n_rst = 1'b1;

            wait_record(9, entry);
            assert (entry.trap && entry.cause == cause && entry.pc == BASE + 32'h20 && entry.pc_after == HANDLER &&
                entry.instruction == recorded && !entry.rd_write && !entry.memory_completed &&
                (recorded != 0 || (entry.rs1_value == 0 && entry.rs2_value == 0)))
            else begin
                $fatal(1, "%s: record trap=%b cause=%0d pc=%08x after=%08x instruction=%08x", name, entry.trap,
                    entry.cause, entry.pc, entry.pc_after, entry.instruction);
            end
            fail = 1'b0; // The next instruction shares the failing fetch beat.
            for (int i = 0; i < 4; i++) begin
                wait_record(10 + i, entry);
                observed[i] = entry.rd_value;
            end
            assert (observed[0] == BASE + 32'h20 && observed[1] == cause && observed[2] == value &&
                observed[3] == 32'h1880) // MPP=M, MPIE=1, MIE=0
            else begin
                $fatal(1, "%s: mepc=%08x mcause=%08x mtval=%08x mstatus=%08x", name, observed[0], observed[1],
                    observed[2], observed[3]);
            end
            wait_record(9 + HANDLER_LENGTH + 1, entry);
            assert (entry.pc == BASE + 32'h24 && entry.rd_value == 32'h77)
            else begin
                $fatal(1, "%s: resumed at %08x with x3=%08x", name, entry.pc, entry.rd_value);
            end
            wait_record(9 + HANDLER_LENGTH + 2, entry);
            assert (entry.rd_value == 32'(8 + HANDLER_LENGTH + 1))
            else begin
                $fatal(1, "%s: minstret=%0d", name, entry.rd_value);
            end
            assert (memory[256] == 32'h12345678 && stores == 0)
            else begin
                $fatal(1, "%s: a trapping instruction wrote memory", name);
            end
        endtask

        initial begin
            for (int edges = 0; edges <= 5; edges += 5) begin
                latency = edges;
                expect_trap("fetch access fault", 32'h00000013, 32'd1, BASE + 32'h20, '0);
                expect_trap("all-ones encoding", 32'hffffffff, 32'd2, 32'hffffffff, 32'hffffffff);
                expect_trap("mul x3,x2,x2", 32'h022101b3, 32'd2, 32'h022101b3, 32'h022101b3);
                expect_trap("absent CSR", 32'h7c1021f3, 32'd2, 32'h7c1021f3, 32'h7c1021f3);
                expect_trap("csrw mhartid,x2", 32'hf1411073, 32'd2, 32'hf1411073, 32'hf1411073);
                expect_trap("ebreak", 32'h00100073, 32'd3, BASE + 32'h20, 32'h00100073);
                expect_trap("ecall", 32'h00000073, 32'd11, 32'd0, 32'h00000073);
                expect_trap("lw x3,2(x1)", 32'h0020a183, 32'd4, FAILING + 32'd2, 32'h0020a183);
                expect_trap("lh x3,1(x1)", 32'h00109183, 32'd4, FAILING + 32'd1, 32'h00109183);
                expect_trap("sw x2,1(x1)", 32'h0020a0a3, 32'd6, FAILING + 32'd1, 32'h0020a0a3);
                expect_trap("jalr x3,2(x1)", 32'h002081e7, 32'd0, FAILING + 32'd2, 32'h002081e7);
                expect_trap("beq x0,x0,+6", 32'h00000363, 32'd0, BASE + 32'h26, 32'h00000363);
                expect_trap("lw x3,4(x1)", 32'h0040a183, 32'd5, FAILING + 32'd4, 32'h0040a183);
                expect_trap("lbu x3,7(x1)", 32'h0070c183, 32'd5, FAILING + 32'd7, 32'h0070c183);
`ifndef PRISM_HAS_DCACHE
                // A data cache can complete this store and report the lost line in MWBERR.
                expect_trap("sb x2,3(x1)", 32'h002081a3, 32'd7, FAILING + 32'd3, 32'h002081a3);
`endif
            end
            $display("CASE core_tile traps");
            done = 1'b1;
        end
