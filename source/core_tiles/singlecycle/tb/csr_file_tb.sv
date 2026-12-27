`timescale 1ns/1ps
`include "core_uarch_pkg.vh"
`include "csr_file_if.vh"

// Singlecycle CSR file under the selected core_uarch_pkg profile, with IRQ
// inputs held low and lost write-back lines pulsed by the bench. The bench
// drives the CSR request directly: it presents an operation after a falling
// edge and raises commit, trap_enter or mret for the following rising edge.
// Checks MISA (MXL=1 and exactly the profile's integer base bit), exists and
// write_illegal for every address and CSR operation, that CSRRS/CSRRC with a
// zero source neither trap on read-only counters nor replace a counter
// increment, and that each 64-bit counter's high half reads, writes and carries
// separately from its low half through both address aliases.
// MCOUNTINHIBIT.IR set holds minstret across retirements while mcycle counts.
// Trap entry moves MIE to MPIE and MRET restores MIE from MPIE. MWBERR places
// the first lost line in LINE[31:2] with VALID[0], sets OVERFLOW[1] for a later
// loss, drives mip bit 16 from VALID, and clears VALID/OVERFLOW by writing zero.
// Run: make sim source/core_tiles/singlecycle/core.toml BENCH=csr_file_tb
module csr_file_tb;
    import riscv_pkg::*;
    import core_uarch_pkg::*;
    logic clk = 1'b0;
    logic n_rst = 1'b0;
    always #5 clk = ~clk;
    csr_file_if csrfif();
    logic writeback_failed = 1'b0;
    word_t writeback_failed_line = '0;
    csr_file DUT(.clk(clk), .n_rst(n_rst), .soft_irq(1'b0), .timer_irq(1'b0),
        .external_irq(1'b0), .writeback_failed(writeback_failed),
        .writeback_failed_line(writeback_failed_line), .csrfif(csrfif));

    localparam funct3_system_t OPERATIONS[6] = '{CSRRW, CSRRS, CSRRC, CSRRWI, CSRRSI, CSRRCI};
    localparam funct3_system_t SET_CLEAR[4] = '{CSRRS, CSRRC, CSRRSI, CSRRCI};

    // Addresses this CSR file implements.
    function automatic logic implemented(input logic [11:0] address);
        case (address)
            12'h300, 12'h301, 12'h304, 12'h305, 12'h306, 12'h310, 12'h30a, 12'h31a,
            12'h320, 12'h340, 12'h341, 12'h342, 12'h343, 12'h344, 12'h7c0,
            12'hb00, 12'hb02, 12'hb80, 12'hb82, 12'hc00, 12'hc02, 12'hc80, 12'hc82,
            12'hf11, 12'hf12, 12'hf13, 12'hf14, 12'hf15: begin
                return 1'b1;
            end

            default: begin
                return 1'b0;
            end
        endcase
    endfunction

    // Present an operation without commit; operand_nonzero encodes rs1/zimm != 0.
    task automatic present(input logic [11:0] address,
        input logic [2:0] operation,
        input word_t operand,
        input logic operand_nonzero);
        csrfif.address = address;
        csrfif.operation = operation;
        csrfif.operand = operand;
        csrfif.operand_nonzero = operand_nonzero;
        #1;
    endtask

    // Commit the presented operation on the next rising edge.
    task automatic commit(input logic retired);
        csrfif.commit = 1'b1;
        csrfif.retired = retired;
        @(posedge clk);
        #1;
        csrfif.commit = 1'b0;
        csrfif.retired = 1'b0;
    endtask

    task automatic csr_write(input logic [11:0] address,
        input word_t value);
        @(negedge clk);
        present(address, CSRRW, value, 1'b1);
        commit(1'b0);
    endtask

    // Read with CSRRS x0 and no commit.
    task automatic read_check(input logic [11:0] address,
        input word_t expected);
        present(address, CSRRS, '0, 1'b0);
        assert (csrfif.exists && csrfif.read_data == expected)
        else begin
            $fatal(1, "CSR %h read %h exists=%0d, expected %h", address, csrfif.read_data,
                csrfif.exists, expected);
        end
    endtask

    // Every address and operation: absent addresses trap, and only a requested
    // write to a read-only ([11:10] = 2'b11) address adds a trap. CSRRS/CSRRC
    // request a write only with a nonzero rs1/zimm field.
    task automatic check_legality;
        logic writes;
        for (int address = 0; address < 4096; address++) begin
            foreach (OPERATIONS[i]) begin
                for (int nonzero = 0; nonzero < 2; nonzero++) begin
                    present(12'(address), OPERATIONS[i], '0, nonzero[0]);
                    writes = OPERATIONS[i] == CSRRW || OPERATIONS[i] == CSRRWI || nonzero[0];
                    assert (csrfif.exists == implemented(12'(address)) &&
                        csrfif.write_illegal == (!implemented(12'(address)) ||
                        (writes && address[11:10] == 2'b11)))
                    else begin
                        $fatal(1, "CSR %h funct3=%0d nonzero=%0d: exists=%0d write_illegal=%0d",
                            address, OPERATIONS[i], nonzero, csrfif.exists, csrfif.write_illegal);
                    end
                end
            end
        end
    endtask

    // A committed CSRRS/CSRRC with a zero source writes nothing, so mcycle and
    // a retiring minstret still increment on that edge.
    task automatic check_zero_source_commits;
        word_t previous;
        foreach (SET_CLEAR[i]) begin
            @(negedge clk);
            present(12'hb00, SET_CLEAR[i], '0, 1'b0);
            previous = csrfif.read_data;
            commit(1'b0);
            read_check(12'hb00, previous + 1);
            @(negedge clk);
            present(12'hb02, SET_CLEAR[i], '0, 1'b0);
            previous = csrfif.read_data;
            commit(1'b1);
            read_check(12'hb02, previous + 1);
        end
    endtask

    // High halves hold their own values, take carries from the low halves and
    // read the same through the machine and user aliases.
    task automatic check_counter_halves;
        csr_write(12'hb80, 32'h89abcdef); // mcycleh
        csr_write(12'hb00, 32'hfffffffe); // mcycle
        @(negedge clk);
        read_check(12'hb00, 32'hfffffffe);
        read_check(12'hc00, 32'hfffffffe);
        read_check(12'hb80, 32'h89abcdef);
        read_check(12'hc80, 32'h89abcdef);
        repeat (2) begin
            @(negedge clk);
        end
        read_check(12'hb00, 32'h0);
        read_check(12'hb80, 32'h89abcdf0);
        read_check(12'hc80, 32'h89abcdf0);

        csr_write(12'hb82, 32'h76543210); // minstreth
        csr_write(12'hb02, 32'hffffffff); // minstret
        @(negedge clk);
        read_check(12'hb02, 32'hffffffff);
        read_check(12'hc02, 32'hffffffff);
        read_check(12'hb82, 32'h76543210);
        read_check(12'hc82, 32'h76543210);
        csrfif.retired = 1'b1;
        @(posedge clk);
        #1;
        csrfif.retired = 1'b0;
        read_check(12'hb02, 32'h0);
        read_check(12'hb82, 32'h76543211);
        read_check(12'hc82, 32'h76543211);
    endtask

    // MCOUNTINHIBIT.IR (bit 2) holds both minstret halves across retirements
    // while mcycle keeps counting; clearing it resumes counting with carry.
    task automatic check_instret_inhibit;
        word_t cycles;
        csr_write(12'hb82, 32'h00000005); // minstreth
        csr_write(12'hb02, 32'hffffffff); // minstret
        csr_write(12'h320, 32'h00000004); // mcountinhibit.IR
        @(negedge clk);
        read_check(12'h320, 32'h00000004);
        present(12'hb00, CSRRS, '0, 1'b0);
        cycles = csrfif.read_data;
        csrfif.retired = 1'b1;
        repeat (3) begin
            @(posedge clk);
            #1;
        end
        csrfif.retired = 1'b0;
        read_check(12'hb02, 32'hffffffff);
        read_check(12'hc02, 32'hffffffff);
        read_check(12'hb82, 32'h00000005);
        read_check(12'hc82, 32'h00000005);
        read_check(12'hb00, cycles + 3);

        csr_write(12'h320, 32'h00000000);
        @(negedge clk);
        read_check(12'h320, 32'h00000000);
        csrfif.retired = 1'b1;
        @(posedge clk);
        #1;
        csrfif.retired = 1'b0;
        read_check(12'hb02, 32'h0);
        read_check(12'hb82, 32'h00000006);
    endtask

    // Raise trap_enter or mret alone for one rising edge.
    task automatic trap_stack_event(input logic trap, input word_t cause);
        @(negedge clk);
        csrfif.trap_enter = trap;
        csrfif.mret = !trap;
        csrfif.trap_pc = 32'h0000_0100;
        csrfif.trap_cause = cause;
        csrfif.trap_value = '0;
        @(posedge clk);
        #1;
        csrfif.trap_enter = 1'b0;
        csrfif.mret = 1'b0;
    endtask

    // MPP reads M (0x1800). An interrupt entry with MIE set saves it in MPIE
    // and clears MIE; MRET restores MIE from MPIE and sets MPIE.
    task automatic check_trap_stack;
        csr_write(12'h300, 32'h00000008); // MIE=1, MPIE=0
        @(negedge clk);
        read_check(12'h300, 32'h00001808);
        trap_stack_event(1'b1, 32'h80000007); // machine timer interrupt
        read_check(12'h300, 32'h00001880);
        read_check(12'h342, 32'h80000007);
        trap_stack_event(1'b0, '0);
        read_check(12'h300, 32'h00001888);

        csr_write(12'h300, 32'h00000000);
        trap_stack_event(1'b1, 32'h80000003); // machine software interrupt
        read_check(12'h300, 32'h00001800);
        trap_stack_event(1'b0, '0);
        read_check(12'h300, 32'h00001880);

        csr_write(12'h300, 32'h00000008); // MIE=1, MPIE=0
        trap_stack_event(1'b0, '0);
        read_check(12'h300, 32'h00001880);
    endtask

    // Pulse writeback_failed for one rising edge with a lost line's address.
    task automatic lose_line(input word_t line);
        @(negedge clk);
        writeback_failed = 1'b1;
        writeback_failed_line = line;
        @(posedge clk);
        #1;
        writeback_failed = 1'b0;
        writeback_failed_line = '0;
    endtask

    // MWBERR: LINE[31:2] holds the first lost line, OVERFLOW[1] a later loss
    // while VALID[0] is set; VALID drives mip bit 16. The line addresses are
    // line-aligned and differ in every nibble.
    task automatic check_writeback_error_record;
        csr_write(12'h304, 32'h00010000); // mie bit 16
        @(negedge clk);
        read_check(12'h7c0, 32'h00000000);
        read_check(12'h344, 32'h00000000);
        lose_line(32'h9abcdef0);
        read_check(12'h7c0, 32'h9abcdef1);
        read_check(12'h344, 32'h00010000);
        assert (csrfif.pending == 32'h00010000)
        else begin
            $fatal(1, "MWBERR.VALID pending %h, expected mip bit 16", csrfif.pending);
        end
        lose_line(32'h12345670);
        read_check(12'h7c0, 32'h9abcdef3);
        csr_write(12'h7c0, 32'hffffffff); // ones preserve VALID/OVERFLOW
        @(negedge clk);
        read_check(12'h7c0, 32'h9abcdef3);
        @(negedge clk);
        present(12'h7c0, CSRRC, 32'h00000003, 1'b1); // csrrc clears VALID/OVERFLOW
        commit(1'b0);
        present(12'h7c0, CSRRS, '0, 1'b0);
        assert (csrfif.exists && csrfif.read_data[1:0] == 2'b00 && csrfif.pending == 0)
        else begin
            $fatal(1, "MWBERR %h pending %h after clearing VALID/OVERFLOW", csrfif.read_data,
                csrfif.pending);
        end
        lose_line(32'h56789ab0);
        read_check(12'h7c0, 32'h56789ab1);
        csr_write(12'h7c0, 32'h00000000);
        csr_write(12'h304, 32'h00000000);
    endtask

    initial begin
        csrfif.address = '0;
        csrfif.operation = '0;
        csrfif.operand = '0;
        csrfif.operand_nonzero = 1'b0;
        csrfif.commit = 1'b0;
        csrfif.retired = 1'b0;
        csrfif.mret = 1'b0;
        csrfif.trap_enter = 1'b0;
        csrfif.trap_pc = '0;
        csrfif.trap_cause = '0;
        csrfif.trap_value = '0;
        @(negedge clk);
        n_rst = 1'b1;
        present(12'h301, CSRRS, '0, 1'b0); // misa
        assert (csrfif.exists && csrfif.read_data == {2'b01, 4'b0, ISA_EXTENSIONS} &&
            csrfif.read_data[4] == E_EXTENSION && csrfif.read_data[8] == !E_EXTENSION)
        else begin
            $fatal(1, "MISA %h disagrees with E_EXTENSION=%0d", csrfif.read_data, E_EXTENSION);
        end
        check_legality();
        check_zero_source_commits();
        check_counter_halves();
        check_instret_inhibit();
        check_trap_stack();
        check_writeback_error_record();
        $display("CSR_SUMMARY|PASS|Singlecycle CSR legality, zero-source CSRRS/CSRRC, counter halves, MCOUNTINHIBIT.IR, MRET and MWBERR for the %s integer base",
            E_EXTENSION ? "E" : "I");
        $finish;
    end
endmodule
