// Interrupt entry around delayed fetches and data accesses. Checks that the instruction
// in progress completes once, that the handler returns to the following one, that an
// interrupt pending at the end of an instruction, a CSR write that enables it, an MRET
// or a WFI is taken without a fetch of the next instruction, that a fetch in progress
// is held to its end, that a CSR write completes before the interrupt after it, the
// external, software, timer priority, WFI wakeup with global MIE clear, that mcause names
// the interrupt that was taken, that mip reads as one sample, and CSRRW, CSRRS and CSRRC
// on mie.
// Run: make sim source/core_tiles/serv/core.toml BENCH=core_tile_tb CASE=directed

        localparam logic [31:0] HANDLER = BASE + 32'h200;
        localparam int WORDS = 1024;
        localparam logic [31:0] HART_ID = 7;
        `include "core_tile_tb_environment.svh"
        datapath_report_pkg::retirement_t entry;
        logic [31:0] unfetched = '0; // No fetch may ask for this word; zero turns the check off.

        always @(posedge clk) begin
            assert (!(n_rst && unfetched != 0 && dut.fetch.read_enable && dut.fetch.address == unfetched))
            else begin
                $fatal(1, "An interrupt waited for the fetch at %08x", unfetched);
            end
        end

        // Six instructions set mtvec, mie to enables and mstatus.MIE to global.
        task automatic start(input logic [11:0] enables, input bit global_enable);
            reset();
            foreach (memory[i]) begin
                memory[i] = 32'h00000013; // addi x0, x0, 0
            end
            memory[0] = 32'h00000097; // auipc x1, 0
            memory[1] = 32'h20008113; // addi x2, x1, 0x200
            memory[2] = 32'h30511073; // csrrw x0, mtvec, x2
            memory[3] = {enables, 20'h00193}; // addi x3, x0, enables
            memory[4] = 32'h30419073; // csrrw x0, mie, x3
            memory[5] = global_enable ? 32'h30046073 : 32'h00000013; // csrrsi x0, mstatus, 8 or nop
            memory[128] = 32'h342025f3; // csrrs x11, mcause, x0
            memory[129] = 32'h30200073; // mret
            memory[256] = 32'hdeadbeef;
        endtask

        // The trap record follows the instruction at word index 6 and returns to index 7.
        task automatic expect_interrupt(input string name, input logic [31:0] cause);
            wait_record(8, entry);
            assert (entry.trap && entry.cause == cause && entry.pc == BASE + 32'h1c && entry.pc_after == HANDLER &&
                entry.instruction == 0 && entry.rs1_value == 0 && entry.rs2_value == 0)
            else begin
                $fatal(1, "%s: trap=%b cause=%08x pc=%08x after=%08x operands=%08x,%08x", name, entry.trap, entry.cause,
                    entry.pc, entry.pc_after, entry.rs1_value, entry.rs2_value);
            end
            unfetched = '0;
            soft_irq = 1'b0;
            timer_irq = 1'b0;
            external_irq = 1'b0;
            wait_record(9, entry);
            assert (entry.rd == 5'd11 && entry.rd_value == cause)
            else begin
                $fatal(1, "%s: mcause=%08x", name, entry.rd_value);
            end
            wait_record(11, entry);
            assert (!entry.trap && entry.pc == BASE + 32'h1c)
            else begin
                $fatal(1, "%s: resumed at %08x", name, entry.pc);
            end
        endtask

        initial begin
            latency = 9;

            start(12'h008, 1'b1);
            memory[6] = 32'h4000a203; // lw x4, 0x400(x1)
            n_rst = 1'b1;
            wait (dut.data.read_enable);
            repeat (2) begin
                @(negedge clk);
            end
            soft_irq = 1'b1;
            unfetched = BASE + 32'h1c;
            expect_interrupt("software interrupt during a load", 32'h80000003);
            assert (records[6].rd_value == 32'hdeadbeef)
            else begin
                $fatal(1, "The interrupted load did not complete");
            end

            start(12'h080, 1'b1);
            memory[6] = 32'h4030a223; // sw x3, 0x404(x1)
            n_rst = 1'b1;
            wait (dut.data.write_enable);
            repeat (2) begin
                @(negedge clk);
            end
            timer_irq = 1'b1;
            expect_interrupt("timer interrupt during a store", 32'h80000007);
            assert (records[6].write_mask == 4'hf && records[6].write_value == 32'h080)
            else begin
                $fatal(1, "The interrupted store did not complete");
            end
`ifndef PRISM_HAS_DCACHE
            assert (stores == 1 && memory[257] == 32'h080)
            else begin
                $fatal(1, "The interrupted store reached memory %0d times", stores);
            end
`endif

            start(12'h7f8, 1'b1); // Bits of mie without an interrupt read zero.
            memory[6] = 32'h30402273; // csrrs x4, mie, x0
            n_rst = 1'b1;
            wait (dut.fetch.read_enable && dut.fetch.address == BASE + 32'h18);
            repeat (2) begin
                @(negedge clk);
            end
            soft_irq = 1'b1;
            timer_irq = 1'b1;
            expect_interrupt("software before timer, during a fetch", 32'h80000003);
            assert (records[6].rd_value == 32'h088)
            else begin
                $fatal(1, "mie=%08x", records[6].rd_value);
            end

            start(12'h888, 1'b1); // addi sign-extends; mie keeps bits 16, 11, 7 and 3.
            memory[6] = 32'h10500073; // wfi
            n_rst = 1'b1;
            wait_record(7, entry);
            repeat (200) begin
                @(negedge clk);
            end
            assert (records.size() == 7 && !bus.instruction_read)
            else begin
                $fatal(1, "WFI did not wait");
            end
            soft_irq = 1'b1;
            timer_irq = 1'b1;
            external_irq = 1'b1;
            unfetched = BASE + 32'h1c;
            expect_interrupt("external interrupt first, from WFI", 32'h8000000b);

            // The instruction at word index 6 enables the pending interrupt.
            start(12'h008, 1'b0);
            memory[6] = 32'h30046073; // csrrsi x0, mstatus, 8
            soft_irq = 1'b1;
            unfetched = BASE + 32'h1c;
            n_rst = 1'b1;
            expect_interrupt("software interrupt after mstatus.MIE", 32'h80000003);

            start(12'h000, 1'b1);
            memory[6] = 32'h30446073; // csrrsi x0, mie, 8
            soft_irq = 1'b1;
            unfetched = BASE + 32'h1c;
            n_rst = 1'b1;
            expect_interrupt("software interrupt after mie.MSIE", 32'h80000003);

            start(12'h008, 1'b0);
            memory[4] = 32'h30419073; // csrrw x0, mie, x3
            memory[5] = 32'h30045073; // csrrwi x0, mstatus, 8 leaves MPIE clear.
            memory[6] = 32'h00000013; // addi x0, x0, 0
            n_rst = 1'b1;
            wait_record(7, entry);
            soft_irq = 1'b1;
            // The fetch at word index 7 has started, so that instruction completes first.
            wait_record(9, entry);
            assert (!records[7].trap && records[7].pc == BASE + 32'h1c && entry.trap && entry.pc == BASE + 32'h20)
            else begin
                $fatal(1, "An interrupt during a fetch: trap=%b pc=%08x", entry.trap, entry.pc);
            end

            // The handler leaves the interrupt pending, so MRET takes it again at once.
            start(12'h008, 1'b1);
            memory[6] = 32'h4000a203; // lw x4, 0x400(x1)
            n_rst = 1'b1;
            wait (dut.data.read_enable);
            @(negedge clk);
            soft_irq = 1'b1;
            unfetched = BASE + 32'h1c;
            wait_record(11, entry);
            assert (records[9].pc == BASE + 32'h204 && entry.trap && entry.cause == 32'h80000003 &&
                entry.pc == BASE + 32'h1c)
            else begin
                $fatal(1, "A pending interrupt after MRET: trap=%b pc=%08x", entry.trap, entry.pc);
            end
            unfetched = '0;

            // With global MIE clear, WFI wakes and execution continues without a trap.
            start(12'h080, 1'b0);
            memory[6] = 32'h10500073; // wfi
            memory[7] = 32'h34402273; // csrrs x4, mip, x0
            memory[8] = 32'h304462f3; // csrrsi x5, mie, 8
            memory[9] = 32'h3041b373; // csrrc x6, mie, x3
            memory[10] = 32'h304023f3; // csrrs x7, mie, x0
            memory[11] = 32'hf1402473; // csrrs x8, mhartid, x0
            memory[12] = 32'h305024f3; // csrrs x9, mtvec, x0
            memory[13] = 32'h3400d573; // csrrwi x10, mscratch, 1
            memory[14] = 32'h340b75f3; // csrrci x11, mscratch, 22
            memory[15] = 32'h34002673; // csrrs x12, mscratch, x0
            memory[16] = 32'h0ff0000f; // fence iorw, iorw
            memory[17] = 32'h0000100f; // fence.i
            memory[18] = 32'h00118713; // addi x14, x3, 1
            n_rst = 1'b1;
            wait_record(7, entry);
            timer_irq = 1'b1;
            wait_record(19, entry);
            assert (entry.rd_value == 32'h81 && entry.pc == BASE + 32'h48)
            else begin
                $fatal(1, "Execution after the fences: pc=%08x x14=%08x", entry.pc, entry.rd_value);
            end
            for (int i = 0; i < records.size(); i++) begin
                assert (!records[i].trap)
                else begin
                    $fatal(1, "A globally masked interrupt trapped");
                end
            end
            assert (records[7].rd_value == 32'h80 && records[8].rd_value == 32'h80 &&
                records[9].rd_value == 32'h88 && records[10].rd_value == 32'h08 &&
                records[11].rd_value == 32'd7 && records[12].rd_value == HANDLER &&
                records[14].rd_value == 32'd1 && records[15].rd_value == 32'd1)
            else begin
                $fatal(1, "CSR values: mip=%0x mie=%0x,%0x,%0x mhartid=%0d mtvec=%08x mscratch=%0x,%0x",
                    records[7].rd_value, records[8].rd_value,
                    records[9].rd_value, records[10].rd_value,
                    records[11].rd_value, records[12].rd_value,
                    records[14].rd_value, records[15].rd_value);
            end

            // With four bits per clock, mie[16] and the unimplemented bit 19 arrive together.
            start(12'h000, 1'b0);
            memory[6] = 32'h000101b7; // lui x3, 0x10
            memory[7] = 32'h30419073; // csrrw x0, mie, x3
            memory[8] = 32'h000801b7; // lui x3, 0x80
            memory[9] = 32'h30419273; // csrrw x4, mie, x3
            memory[10] = 32'h304022f3; // csrrs x5, mie, x0
            n_rst = 1'b1;
            wait_record(11, entry);
            assert (records[9].rd_value == 32'h00010000 && entry.rd_value == 0)
            else begin
                $fatal(1, "mie: expected 00010000 then zero, got %08x then %08x", records[9].rd_value, entry.rd_value);
            end

            // The instruction that the interrupt follows writes a CSR in SERV's register file,
            // whose last bits arrive after the instruction ends.
            for (int target = 0; target < 2; target++) begin
                start(12'h008, 1'b1);
                memory[6] = target == 0 ? 32'h34001073 : 32'h30501073; // csrrw x0, mscratch or mtvec, x0
                memory[7] = target == 0 ? 32'h34011073 : 32'h30511073; // csrrw x0, mscratch or mtvec, x2
                memory[128] = 32'h340025f3; // csrrs x11, mscratch, x0
                n_rst = 1'b1;
                wait_record(7, entry);
                soft_irq = 1'b1;
                wait_record(9, entry);
                assert (entry.trap && entry.cause == 32'h80000003 && entry.pc == BASE + 32'h20 &&
                    entry.pc_after == HANDLER)
                else begin
                    $fatal(1, "Interrupt after a CSR write: trap=%b pc=%08x after=%08x", entry.trap, entry.pc,
                        entry.pc_after);
                end
                wait_record(10, entry);
                assert (target == 1 || entry.rd_value == HANDLER)
                else begin
                    $fatal(1, "mscratch=%08x after an interrupted write", entry.rd_value);
                end
            end

            // The level rises in the last clock of a CSR instruction's pass.
            for (int target = 0; target < 2; target++) begin
                start(12'h008, 1'b1);
                memory[6] = target == 0 ? 32'h30046073 : 32'h34401073; // csrrsi x0, mstatus, 8 or csrrw x0, mip, x0
                n_rst = 1'b1;
                do begin
                    @(negedge clk);
                end
                while (!(records.size() == 6 && dut.core.csr_access && dut.core.slot == 1));
                soft_irq = 1'b1;
                expect_interrupt("software interrupt at the end of a CSR instruction", 32'h80000003);
            end

            // The levels change after the interrupt is taken, and mcause still names it.
            for (int delay = 1; delay < 41; delay++) begin
                start(12'h888, 1'b1);
                memory[6] = 32'h4000a203; // lw x4, 0x400(x1)
                n_rst = 1'b1;
                wait (dut.data.read_enable);
                @(negedge clk);
                soft_irq = 1'b1;
                wait_record(7, entry);
                repeat (delay) begin
                    @(negedge clk);
                end
                soft_irq = 1'b0;
                external_irq = 1'b1;
                wait_record(9, entry);
                assert (records[7].trap && records[7].cause == 32'h80000003 && entry.rd_value == 32'h80000003)
                else begin
                    $fatal(1, "The levels changed %0d clocks into a trap: cause=%08x mcause=%08x", delay,
                        records[7].cause, entry.rd_value);
                end
            end

            // The level moves from software to timer at every clock around a read of mip.
            for (int delay = 0; delay < 80; delay++) begin
                start(12'h000, 1'b0);
                memory[6] = 32'h34402273; // csrrs x4, mip, x0
                n_rst = 1'b1;
                soft_irq = 1'b1;
                wait_record(6, entry);
                repeat (delay) begin
                    @(negedge clk);
                end
                soft_irq = 1'b0;
                timer_irq = 1'b1;
                wait_record(7, entry);
                assert (entry.rd_value == 32'h008 || entry.rd_value == 32'h080)
                else begin
                    $fatal(1, "mip read %03x across a change of level at clock %0d", entry.rd_value, delay);
                end
            end
            $display("CASE core_tile interrupts");
            done = 1'b1;
        end
