`timescale 1ns/1ps
`include "riscv_pkg.vh"
`include "datapath_packets_pkg.vh"
`include "datapath_report_pkg.vh"
`include "trap_causes_pkg.vh"
`include "datapath_reporter.sv"

// Base retirement observer with an EX/MEM driver, registered WB model and cache responses.
// Checks held-WB and bubble suppression, saved memory completion, failed-SC
// and AMO read-then-write metadata, subword lanes, resolved branch targets,
// completions of an EX/MEM occupant discarded without WB advance,
// trap entry after a partial AMO and terminal WFI suppression.
// Run: make sim configs/base.toml BENCH=source/core_tiles/base/tb/units/datapath_reporter_tb.sv
module datapath_reporter_tb;
    import riscv_pkg::*;
    import core_uarch_pkg::*;
    import datapath_packets_pkg::*;
    import datapath_report_pkg::*;
    import trap_causes_pkg::*;

    logic clk = 0;
    logic n_rst = 0;
    logic advance = 0;
    logic read_ready = 0;
    logic write_ready = 0;
    word_t write_data = 0;
    logic wb_fresh = 0;
    logic terminal_wfi = 0;
    logic trap_enter = 0;
    logic discard = 0; // EX/MEM occupant leaves without WB advance or trap entry
    pipeline_packet_t exmem;
    pipeline_packet_t memwb;
    word_t data = 0;
    word_t result = 0;
    retirement_t retired;
    always #5 clk = !clk;

    datapath_reporter DUT (
        .clk(clk), .n_rst(n_rst), .wb_advance(advance), .wb_commit(wb_fresh && memwb.valid),
        .trap_enter(trap_enter), .exmem_release(advance || trap_enter || discard),
        .trap_pc(32'd36), .trap_instruction(exmem.instruction.encoding.raw),
        .trap_target(32'h100), .trap_cause(STORE_ACCESS_FAULT),
        .exmem(exmem), .memwb(memwb),
        .memory_read_ready(read_ready), .memory_write_ready(write_ready), .memory_result(result),
        .memory_write_data(write_data), .wb_data(data),
        .terminal_wfi(terminal_wfi), .retired(retired)
    );

    always @(posedge clk) begin
        wb_fresh <= n_rst && advance;
        if (advance) begin
            memwb <= exmem;
        end
    end

    task automatic observe;
        logic requested_advance;
        requested_advance = advance;
        @(posedge clk);
        #1;
        advance = 0;
        @(posedge clk);
        #1;
        advance = requested_advance;
    endtask

    initial begin
        retirement_t expected_trap;
        exmem = '0;
        observe();
        #1;
        n_rst = 1;
        exmem.valid = 1;
        exmem.instruction.encoding.raw = 32'h00000013; // addi x0,x0,0
        exmem.instruction.sequential_pc = 4;
        advance = 1;
        observe();
        assert (retired.valid && retired.order == 0 && retired.pc_after == 4)
        else begin
            $fatal(1, "NOP retirement");
        end
        #1;
        advance = 0;
        repeat (3) begin
            observe();
            assert (retired == '0)
            else begin
                $fatal(1, "Held WB reported twice");
            end
        end

        // Cache completion precedes WB transfer; dropping the request preserves its report.
        #1;
        exmem = '0;
        exmem.valid = 1;
        exmem.instruction.encoding.raw = 32'h00152023; // sw x1,0(x10)
        exmem.instruction.pc = 4;
        exmem.instruction.sequential_pc = 8;
        exmem.control.memory.write = 1;
        exmem.result.alu_out = 32'h400;
        exmem.result.store_data = 32'h12345678;
        write_data = 32'h12345678;
        write_ready = 1;
        observe();
        #1;
        write_ready = 0;
        exmem.control.memory.write = 0;
        observe();
        #1;
        advance = 1;
        observe();
        assert (retired.valid && retired.order == 1 && retired.memory_completed &&
            retired.write_mask == 15 && retired.write_value == 32'h12345678 &&
            retired.memory_address == 32'h400)
        else begin
            $fatal(1, "Saved memory completion lost");
        end

        #1;
        exmem = '0;
        exmem.valid = 1;
        exmem.instruction.encoding.raw = 32'h1815212f; // sc.w x2,x1,(x10)
        exmem.control.memory.atomic = 1;
        exmem.control.memory.write = 1;
        exmem.result.alu_out = 32'h400;
        exmem.instruction.pc = 8;
        exmem.instruction.sequential_pc = 12;
        exmem.control.writeback.write = 1;
        exmem.registers.rd = 2;
        data = 1;
        observe();
        assert (retired.valid && retired.order == 2 && retired.memory_completed &&
            retired.memory_address == 32'h400 && retired.read_mask == 0 && retired.write_mask == 0 &&
            retired.rd_write && retired.rd == 2 && retired.rd_value == 1)
        else begin
            $fatal(1, "Failed SC metadata");
        end

        // An AMO's read completion and its later write completion both reach one record.
        #1;
        advance = 0;
        exmem = '0;
        exmem.valid = 1;
        exmem.instruction.encoding.raw = 32'h0015212f; // amoadd.w x2,x1,(x10)
        exmem.control.memory.atomic = 1;
        exmem.control.memory.read = 1;
        exmem.control.memory.write = 1;
        exmem.result.alu_out = 32'h400;
        exmem.instruction.pc = 8;
        exmem.instruction.sequential_pc = 12;
        exmem.control.writeback.write = 1;
        exmem.registers.rd = 2;
        result = 32'h00000005;
        read_ready = 1;
        observe();
        #1;
        read_ready = 0;
        write_data = 32'h00000008;
        write_ready = 1;
        observe();
        #1;
        write_ready = 0;
        data = 5;
        advance = 1;
        observe();
        assert (retired.valid && retired.order == 3 && retired.memory_completed &&
            retired.read_mask == 15 && retired.read_value == 5 && retired.write_mask == 15 &&
            retired.write_value == 8 && retired.rd_value == 5)
        else begin
            $fatal(1, "AMO read and write metadata");
        end

        // Low-packed cache values are placed in the touched word lanes.
        for (int sample = 0; sample < 4; sample++) begin
            #1;
            exmem = '0;
            exmem.valid = 1;
            exmem.instruction.pc = 32'(12 + 4*sample);
            exmem.instruction.sequential_pc = 32'(16 + 4*sample);
            // Trial key: SB at lane 1, SH at lanes 2-3, LB at lane 3, LH at lanes 0-1.
            case (sample)
                0: begin
                    exmem.instruction.encoding.raw = 32'h001500a3; // sb x1,1(x10)
                    exmem.result.alu_out = 32'h401;
                end

                1: begin
                    exmem.instruction.encoding.raw = 32'h00151123; // sh x1,2(x10)
                    exmem.result.alu_out = 32'h402;
                end

                2: begin
                    exmem.instruction.encoding.raw = 32'h00350003; // lb x0,3(x10)
                    exmem.result.alu_out = 32'h403;
                end

                3: begin
                    exmem.instruction.encoding.raw = 32'h00051003; // lh x0,0(x10)
                    exmem.result.alu_out = 32'h400;
                end
            endcase
            exmem.control.memory.write = sample < 2;
            exmem.control.memory.read = sample >= 2;
            exmem.control.memory.size = sample%2 == 0 ? ACCESS_BYTE : ACCESS_HALF;
            exmem.result.store_data = sample == 0 ? 32'hdeadbeef : 32'hdead80ff;
            write_data = exmem.result.store_data;
            write_ready = sample < 2;
            read_ready = sample >= 2;
            result = sample == 2 ? 32'h80 : 32'h80ff;
            observe();
            assert (retired.valid && retired.order == 64'(4 + sample))
            else begin
                $fatal(1, "Subword retirement order");
            end
            case (sample)
                0: begin
                    assert (retired.write_mask == 2 && retired.write_value == 32'hef00)
                    else begin
                        $fatal(1, "SB trace lanes");
                    end
                end

                1: begin
                    assert (retired.write_mask == 12 && retired.write_value == 32'h80ff0000)
                    else begin
                        $fatal(1, "SH trace lanes");
                    end
                end

                2: begin
                    assert (retired.read_mask == 8 && retired.read_value == 32'h80000000)
                    else begin
                        $fatal(1, "LB trace lanes");
                    end
                end

                3: begin
                    assert (retired.read_mask == 3 && retired.read_value == 32'h80ff)
                    else begin
                        $fatal(1, "LH trace lanes");
                    end
                end
            endcase
        end

        #1;
        exmem = '0;
        exmem.valid = 1;
        exmem.instruction.encoding.raw = 32'h00008067; // jalr x0,0(x1)
        exmem.instruction.pc = 28;
        exmem.branch.action = BRANCH;
        exmem.result.alu_out = 101;
        exmem.branch.target = 100;
        read_ready = 0;
        write_ready = 0;
        observe();
        assert (retired.valid && retired.order == 8 && retired.pc_after == 100)
        else begin
            $fatal(1, "Resolved JALR target");
        end

        // A bubble transfer publishes nothing and consumes no order number.
        #1;
        exmem = '0;
        observe();
        assert (retired == '0)
        else begin
            $fatal(1, "Bubble created a record");
        end

        // An EX/MEM occupant that leaves without WB advance or trap entry
        // passes no completion to the next record. Trial key: a captured SC
        // leaves before a bubble; a store's write completes, then it leaves
        // as its replacement loads on the same edge.
        for (int trial = 0; trial < 2; trial++) begin
            #1;
            advance = 0;
            exmem = '0;
            exmem.valid = 1;
            exmem.result.alu_out = 32'h400;
            exmem.control.memory.write = 1;
            if (trial == 0) begin
                exmem.instruction.encoding.raw = 32'h1815212f; // sc.w x2,x1,(x10)
                exmem.control.memory.atomic = 1;
            end
            else begin
                exmem.instruction.encoding.raw = 32'h00152023; // sw x1,0(x10)
                write_data = 32'h12345678;
                write_ready = 1;
            end
            @(posedge clk);
            #1;
            write_ready = 0;
            discard = 1;
            @(posedge clk);
            #1;
            discard = 0;
            exmem = '0;
            if (trial == 0) begin
                @(posedge clk);
                #1;
            end
            exmem.valid = 1;
            exmem.instruction.pc = 32'(40 + 4*trial);
            exmem.instruction.sequential_pc = 32'(44 + 4*trial);
            exmem.instruction.encoding.raw = 32'h00000013; // addi x0,x0,0
            advance = 1;
            observe();
            assert (retired.valid && retired.order == 64'(9 + trial) && !retired.memory_completed &&
                retired.memory_address == 0 && retired.write_mask == 0)
            else begin
                $fatal(1, "Discarded EX/MEM completion reached the next record");
            end
        end

        #1;
        exmem = '0;
        exmem.valid = 1;
        exmem.instruction.pc = 32;
        exmem.instruction.sequential_pc = 36;
        exmem.instruction.encoding.raw = 32'h30405073; // csrwi mie,0
        observe();
        assert (retired.valid && retired.order == 11 && !retired.halt)
        else begin
            $fatal(1, "CSRWI retirement");
        end

        #1;
        advance = 0;
        exmem.instruction.encoding.raw = 32'h0015212f; // amoadd.w x2,x1,(x10)
        exmem.control.memory.atomic = 1;
        exmem.control.memory.read = 1;
        read_ready = 1;
        observe();
        #1;
        read_ready = 0;
        trap_enter = 1;
        @(posedge clk);
        #1;
        expected_trap = '{valid: 1'b1, order: 64'd12, pc: 32'd36,
                          instruction: 32'h0015212f, pc_after: 32'h100,
                          trap: 1'b1, cause: STORE_ACCESS_FAULT, default: '0};
        assert (retired == expected_trap)
        else begin
            $fatal(1, "Trap record includes an invalid or partial effect");
        end

        #1;
        trap_enter = 0;
        advance = 1;
        exmem = '0;
        exmem.valid = 1;
        exmem.instruction.pc = 32'h100;
        exmem.instruction.sequential_pc = 32'h104;
        exmem.instruction.encoding.raw = 32'h10500073; // wfi
        terminal_wfi = 1;
        observe();
        assert (retired.valid && retired.order == 13 && retired.halt && !retired.trap &&
            retired.cause == '0 && !retired.memory_completed &&
            retired.instruction == 32'h10500073 && retired.pc_after == 32'h104)
        else begin
            $fatal(1, "Terminal WFI retirement");
        end

        // Later valid transfers are suppressed by the stop state alone.
        #1;
        terminal_wfi = 0;
        exmem.instruction.pc = 32'h104;
        exmem.instruction.sequential_pc = 32'h108;
        exmem.instruction.encoding.raw = 32'h00000013; // addi x0,x0,0
        repeat (3) begin
            observe();
            assert (retired == '0)
            else begin
                $fatal(1, "Record published after terminal WFI");
            end
        end
        $display("PASS: scalar reporter validity, memory effects, JALR, trap entry and terminal WFI");
        $finish;
    end

    initial begin
        #1000;
        $fatal(1, "Reporter timeout");
    end
endmodule
