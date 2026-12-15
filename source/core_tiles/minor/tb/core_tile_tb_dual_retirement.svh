// Pairs in which an older ADDI retires with a younger instruction: a minstret
// or minstreth read, a minstret write, a minstreth write after a carry (SYS-02),
// an ECALL (a synchronous trap in the younger lane) and a WFI that sleeps until
// the wake timer. directed_env checks each counter read against the count
// of older records, with a write replacing its half and suppressing only its
// own increment; the case requires that every read names t2 and every write
// names no register, so each read value reaches that check. The one
// synchronous trap in a pass is the ECALL's. With COMMIT_LIMIT = 2 each kind of
// pair must retire in one cycle at least once over the latency settings, since
// only a shared cycle tests the combination; with 1 the pairs are skipped.
// Included by directed_env.sv with CASE="dual_retirement".
// Run: make sim configs/minor.toml BENCH=core_tile_tb CASE=directed

    // Pairs seen in one cycle: 0 counter read, 1 counter write, 2 trap, 3 WFI.
    int paired [4];

    localparam logic [31:0] ECALL_PC = RAM_BASE + 4 * 22;
    localparam logic [31:0] ECALL = 32'h00000073;
    localparam logic [31:0] MACHINE_ECALL = 32'd11; // mcause

    function automatic bit counter_access(input logic [31:0] instruction, input logic [1:0] operation);
        return instruction[6:0] == 7'h73 && instruction[13:12] == operation &&
            (instruction[31:20] == 12'hb02 || instruction[31:20] == 12'hb82); // minstret, minstreth
    endfunction

    task automatic check_records();
        int reads = 0;
        int writes = 0;
        foreach (records[index]) begin
            automatic datapath_report_pkg::retirement_t entry = records[index];
            if (entry.trap && !entry.cause[31]) begin
                if (entry.pc != ECALL_PC || entry.instruction != ECALL || entry.cause != MACHINE_ECALL) begin
                    $fatal(1, "dual_retirement: trap at pc %08x, instruction %08x, cause %0d, not the ECALL at %08x",
                        entry.pc, entry.instruction, entry.cause, ECALL_PC);
                end
            end
            else if (counter_access(entry.instruction, 2'b10)) begin // csrrs t2,counter,x0
                reads++;
                if (!entry.rd_write || entry.rd != 5'd7) begin
                    $fatal(1, "dual_retirement: counter read at pc %08x writes x%0d (%b), expected x7", entry.pc,
                        entry.rd, entry.rd_write);
                end
            end
            else if (counter_access(entry.instruction, 2'b01)) begin // csrrw x0, csrrwi x0
                writes++;
                if (entry.rd_write) begin
                    $fatal(1, "dual_retirement: counter write at pc %08x writes x%0d", entry.pc, entry.rd);
                end
            end
        end

        if (reads != 8 || writes != 4) begin // four reads and two writes in each of two passes
            $fatal(1, "dual_retirement: %0d counter reads and %0d writes, expected 8 and 4", reads, writes);
        end
    endtask

    task automatic count_pairs();
        for (int index = 1; index < records.size(); index++) begin
            automatic datapath_report_pkg::retirement_t older = records[index - 1];
            automatic datapath_report_pkg::retirement_t younger = records[index];
            if (record_cycle[index] == record_cycle[index - 1] && !older.trap &&
                    older.instruction == 32'h00130313) begin // addi t1,t1,1
                if (younger.trap) begin
                    if (younger.pc == ECALL_PC && younger.cause == MACHINE_ECALL) begin
                        paired[2]++;
                    end
                end
                else if (younger.instruction == 32'h10500073) begin
                    paired[3]++;
                end
                else if (counter_access(younger.instruction, 2'b01)) begin
                    paired[1]++;
                end
                else if (counter_access(younger.instruction, 2'b10)) begin
                    paired[0]++;
                end
            end
        end
    endtask

    initial begin
        image = '{default: 32'h00000013}; // addi x0,x0,0
        device_initial = '{default: 32'h0};
        image[0] = 32'h800002b7; // lui t0,0x80000; handler at RAM_BASE + 0x200
        image[1] = 32'h20028293; // addi t0,t0,0x200
        image[2] = 32'h30529073; // csrrw x0,mtvec,t0
        image[3] = 32'h000012b7; // lui t0,0x1
        image[4] = 32'h88028293; // addi t0,t0,-1920; t0 = 0x880: MEIE | MTIE
        image[5] = 32'h30429073; // csrrw x0,mie,t0
        image[6] = 32'h30046073; // csrrsi x0,mstatus,8; mstatus.MIE = 1
        image[7] = 32'h00200493; // addi s1,x0,2; two passes; the second runs from the I-cache
        image[8] = 32'hfff00513; // addi a0,x0,-1; a0 = 0xffffffff
        image[9] = 32'h00130313; // loop: addi t1,t1,1
        image[10] = 32'hb02023f3; // csrrs t2,minstret,x0
        image[11] = 32'h00130313; // addi t1,t1,1
        image[12] = 32'hb82023f3; // csrrs t2,minstreth,x0
        image[13] = 32'h00130313; // addi t1,t1,1
        image[14] = 32'hb0251073; // csrrw x0,minstret,a0; minstret = 0xffffffff
        image[15] = 32'h00130313; // addi t1,t1,1
        image[16] = 32'hb82023f3; // csrrs t2,minstreth,x0
        image[17] = 32'h00130313; // addi t1,t1,1
        image[18] = 32'hb823d073; // csrrwi x0,minstreth,7; minstreth = 7 (SYS-02)
        image[19] = 32'h00130313; // addi t1,t1,1
        image[20] = 32'hb02023f3; // csrrs t2,minstret,x0
        image[21] = 32'h00130313; // addi t1,t1,1
        image[22] = 32'h00000073; // ecall
        image[23] = 32'h00130313; // addi t1,t1,1
        image[24] = 32'h10500073; // wfi; sleeps until the wake timer
        image[25] = 32'hfff48493; // addi s1,s1,-1
        image[26] = 32'hfa049ee3; // bne s1,x0,loop
        image[27] = 32'h30047073; // csrrci x0,mstatus,8
        image[28] = 32'h30401073; // csrrw x0,mie,x0
        image[29] = 32'h10500073; // wfi; terminal: mie == 0
        image[128] = 32'h341026f3; // handler: csrrs a3,mepc,x0
        image[129] = 32'h34202773; // csrrs a4,mcause,x0
        image[130] = 32'h00074863; // blt a4,x0,interrupt; mcause bit 31: interrupt
        image[131] = 32'h00468693; // addi a3,a3,4; skip the ECALL
        image[132] = 32'h34169073; // csrrw x0,mepc,a3
        image[133] = 32'h30200073; // mret
        image[134] = 32'h400007b7; // interrupt: lui a5,0x40000
        image[135] = 32'h0e07ae23; // sw x0,252(a5); ACK_EXTERNAL
        image[136] = 32'h0e07ac23; // sw x0,248(a5); ACK_TIMER
        image[137] = 32'h30200073; // mret
        wake_delay = 30;
        for (int latency = 1; latency <= 7; latency += 2) begin
            instruction_latency = latency;
            data_latency = latency;
            run();
            check_records();
            count_pairs();
            if (exceptions != 2 || registers[6] != 16) begin
                $fatal(1, "dual_retirement latency %0d: %0d ECALL traps, t1 = %0d", latency, exceptions,
                    registers[6]);
            end
        end

        if (core_uarch_pkg::COMMIT_LIMIT == 1) begin
            $display("SKIP: dual_retirement pairs: one instruction retires per cycle, needs COMMIT_LIMIT = 2");
        end
        else if (paired[0] == 0 || paired[1] == 0 || paired[2] == 0 || paired[3] == 0) begin
            $fatal(1, "dual_retirement: pairs with a counter read %0d, counter write %0d, trap %0d, WFI %0d",
                paired[0], paired[1], paired[2], paired[3]);
        end

        $display("CASE dual_retirement: pairs with a counter read %0d, counter write %0d, trap %0d, WFI %0d",
            paired[0], paired[1], paired[2], paired[3]);
        finish();
    end
