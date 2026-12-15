// The program runs at every instruction and data latency from 0 to 5
// cycles and with one held miss: the loop's first lookup, the first store or
// the device load waits 200 cycles. It stores, loads and extends bytes,
// halfwords and words, loops on a backward branch, calls and returns, reads
// and writes a device word and takes an ECALL; with C it adds compressed
// loads, stores and jumps and a 32-bit instruction that spans two beats.
// icache_if and dcache_if let a response take any number of cycles, so the
// retirement records (values, addresses and order), the RAM words and the
// device word must equal those of the first run, and the stored results
// their known values. directed_env checks the port obligations in every run.
// With M a second part resets the datapath in every cycle of a program with a
// divide and a held load, then runs a program that opens with the remainder of
// zero by zero, so a result left in the divider has an instruction to reach,
// and repeats the other operations with different operands. Reset clears the
// report order, minstret and mcycle (datapath_report_if.vh, csr_file.sv), so
// the second program's records must equal those of a run without an earlier
// program, and mcycle must not exceed the cycles since reset release. One
// reset must come while the divide has not retired and the load waits at the
// port.
// Included by directed_env.sv with CASE="latency" and USE_TILE = 0.
// Run: make sim source/core_tiles/minor/core.toml BENCH=datapath_tb CASE=directed

    localparam int RESULTS = 14; // result words from RAM_BASE + 0x800
    logic [31:0] golden [RESULTS];
    retirement_t baseline [$];
    int runs = 0;

    task automatic compare(input string setting);
        runs++;
        for (int index = 0; index < RESULTS; index++) begin
            if (memory[512 + index] != golden[index]) begin
                $fatal(1, "latency %s: result word %0d is %08x, expected %08x", setting, index, memory[512 + index],
                    golden[index]);
            end
        end

        if (device[0] != 32'd55 || memory[768] != 32'd11 || exceptions != 1) begin
            $fatal(1, "latency %s: device word %08x, logged cause %08x, %0d exceptions", setting, device[0], memory[768],
                exceptions);
        end

        if (records.size() != baseline.size()) begin
            $fatal(1, "latency %s: %0d records, %0d in the first run", setting, records.size(), baseline.size());
        end

        foreach (records[index]) begin
            if (records[index] != baseline[index]) begin
                $fatal(1, "latency %s: record %0d (pc %08x) differs from the first run", setting, index,
                    records[index].pc);
            end
        end
    endtask

    localparam int RESET_WAIT = 30; // cycles the load waits in the interrupted program
    int resets = 0;
    int busy_resets = 0; // resets with the divide not retired and the load waiting

    task automatic interrupted_image();
        clear_image();
        image[0] = 32'h80001437; // lui s0,0x80001
        image[1] = 32'h80040413; // addi s0,s0,-2048; s0 = RAM_BASE + 0x800: data
        image[2] = 32'h3e800513; // addi a0,x0,1000
        image[3] = 32'h00900593; // addi a1,x0,9
        image[4] = 32'h02b54333; // div t1,a0,a1
        image[5] = 32'h00042383; // lw t2,0(s0); waits reset_wait cycles
        image[6] = 32'h00100613; // addi a2,x0,1
        image[7] = 32'h00200693; // addi a3,x0,2
        image[8] = 32'h00d607b3; // add a5,a2,a3
        image[9] = 32'h00730733; // add a4,t1,t2
        image[10] = 32'h00e42423; // sw a4,8(s0)
        image[11] = 32'h00f42623; // sw a5,12(s0)
        image[12] = 32'h10500073; // wfi; terminal: mie == 0
        image[512] = 32'h40;
        data_hold_address = RAM_BASE + 32'h800;
        data_hold_cycles = RESET_WAIT;
    endtask

    task automatic following_image();
        clear_image();
        image[0] = 32'h020062b3; // rem t0,x0,x0; 0
        image[1] = 32'h80001437; // lui s0,0x80001
        image[2] = 32'h80040413; // addi s0,s0,-2048; s0 = RAM_BASE + 0x800: data
        image[3] = 32'hfb300513; // addi a0,x0,-77
        image[4] = 32'h00500593; // addi a1,x0,5
        image[5] = 32'h02b56333; // rem t1,a0,a1; -2
        image[6] = 32'h00442383; // lw t2,4(s0); 0x80
        image[7] = 32'hffd00493; // addi s1,x0,-3
        image[8] = 32'hffc00193; // addi gp,x0,-4
        image[9] = 32'h003487b3; // add a5,s1,gp; -7
        image[10] = 32'hb0202673; // csrrs a2,minstret,x0; 10
        image[11] = 32'hb00026f3; // csrrs a3,mcycle,x0
        image[12] = 32'h00730733; // add a4,t1,t2; 0x7e
        image[13] = 32'h00e42423; // sw a4,8(s0)
        image[14] = 32'h00f42623; // sw a5,12(s0)
        image[15] = 32'h10500073; // wfi; terminal: mie == 0
        image[513] = 32'h80;
        data_hold_cycles = 0;
    endtask

    // Records equal those of the first run apart from the mcycle value.
    task automatic compare_after_reset(input int stop);
        if (records.size() != baseline.size()) begin
            $fatal(1, "latency reset at cycle %0d: %0d records, expected %0d", stop, records.size(), baseline.size());
        end

        foreach (records[index]) begin
            automatic retirement_t expected_record = baseline[index];
            if (records[index].pc == 32'h8000002c) begin // csrrs a3,mcycle,x0
                expected_record.rd_value = records[index].rd_value;
                if (records[index].rd_value > record_cycle[index]) begin
                    $fatal(1, "latency reset at cycle %0d: mcycle is %0d in cycle %0d", stop, records[index].rd_value,
                        record_cycle[index]);
                end
            end

            if (records[index] != expected_record) begin
                $fatal(1, "latency reset at cycle %0d: record %0d (pc %08x) differs from the first run", stop, index,
                    records[index].pc);
            end
        end

        if (memory[514] != 32'h7e || memory[515] != 32'hfffffff9) begin
            $fatal(1, "latency reset at cycle %0d: results %08x %08x", stop, memory[514], memory[515]);
        end
    endtask

    task automatic reset_sweep();
        int length;
        instruction_latency = 0;
        data_latency = 0;
        following_image();
        run();
        baseline = records;
        compare_after_reset(0);
        if (baseline[0].rd_value != 32'd0) begin // rem t0,x0,x0
            $fatal(1, "latency: the remainder of 0 by 0 is %08x", baseline[0].rd_value);
        end

        if (baseline[10].rd_value != 32'd10) begin // csrrs a2,minstret,x0
            $fatal(1, "latency: minstret is %0d after ten instructions", baseline[10].rd_value);
        end

        interrupted_image();
        run();
        length = cycle;
        for (int stop = 1; stop <= length; stop++) begin
            interrupted_image();
            start();
            wait_until(stop);
            if (next_pc == 32'h80000010 && load_waiting) begin // div
                busy_resets++;
            end

            following_image();
            run();
            compare_after_reset(stop);
            resets++;
        end

        if (busy_resets == 0) begin
            $fatal(1, "latency: no reset came with the divide running and the load waiting");
        end
    endtask

    initial begin
        golden = '{32'h00000123, 32'h00002400, 32'h01240000, 32'h0, 32'hffffffff, 32'h23, 32'hffff, 32'h124, 32'd55,
            32'd62, 32'd55, 32'd55, 32'd0, 32'd0};
        clear_image();
        image[0] = 32'h800002b7; // lui t0,0x80000
        image[1] = 32'h20028293; // addi t0,t0,0x200; handler at RAM_BASE + 0x200
        image[2] = 32'h30529073; // csrrw x0,mtvec,t0
        image[3] = 32'h80001437; // lui s0,0x80001
        image[4] = 32'h80040413; // addi s0,s0,-2048; s0 = RAM_BASE + 0x800: data
        image[5] = 32'h800011b7; // lui gp,0x80001
        image[6] = 32'hc0018193; // addi gp,gp,-1024; gp = RAM_BASE + 0xc00: trap log
        image[7] = 32'h400007b7; // lui a5,0x40000; a5 = DEVICE_BASE
        image[8] = 32'h12300293; // addi t0,x0,0x123
        image[9] = 32'h00542023; // sw t0,0(s0)
        image[10] = 32'h00042303; // lw t1,0(s0); from the store just retired
        image[11] = 32'h00130313; // addi t1,t1,1
        image[12] = 32'h006402a3; // sb t1,5(s0)
        image[13] = 32'h00641523; // sh t1,10(s0)
        image[14] = 32'h00540383; // lb t2,5(s0)
        image[15] = 32'h00a41503; // lh a0,10(s0)
        image[16] = 32'h00544583; // lbu a1,5(s0)
        image[17] = 32'h00a45603; // lhu a2,10(s0)
        image[18] = 32'hfff00293; // addi t0,x0,-1
        image[19] = 32'h00542823; // sw t0,16(s0)
        image[20] = 32'h01140383; // lb t2,17(s0); sign-extended: -1
        image[21] = 32'h01245503; // lhu a0,18(s0); zero-extended: 0xffff
        image[22] = 32'h007585b3; // add a1,a1,t2
        image[23] = 32'h00b42a23; // sw a1,20(s0)
        image[24] = 32'h00a42c23; // sw a0,24(s0)
        image[25] = 32'h00c42e23; // sw a2,28(s0)
        image[26] = 32'h00a00293; // addi t0,x0,10
        image[27] = 32'h00000313; // addi t1,x0,0
        image[28] = 32'h00530333; // loop: add t1,t1,t0
        image[29] = 32'h02642023; // sw t1,32(s0)
        image[30] = 32'hfff28293; // addi t0,t0,-1
        image[31] = 32'hfe029ae3; // bne t0,x0,loop; t1 = 55
        image[32] = 32'h038000ef; // jal ra,function
        image[33] = 32'h02a42223; // sw a0,36(s0)
        image[34] = 32'h0067a023; // sw t1,0(a5); device word 0
        image[35] = 32'h0007a603; // lw a2,0(a5); device load
        image[36] = 32'h02c42423; // sw a2,40(s0)
        image[37] = 32'h800004b7; // lui s1,0x80000
        image[38] = 32'h0a048493; // addi s1,s1,after_ecall; s1 = after_ecall
        image[39] = 32'h00000073; // ecall
        image[40] = 32'h02042383; // after_ecall: lw t2,32(s0)
        image[41] = 32'h02742623; // sw t2,44(s0)
        image[42] = 32'h00000013; // compressed_call: addi x0,x0,0; jal ra,compressed with C
        image[43] = 32'h30047073; // csrrci x0,mstatus,8
        image[44] = 32'h30401073; // csrrw x0,mie,x0
        image[45] = 32'h10500073; // wfi; terminal: mie == 0
        image[46] = 32'h00730513; // function: addi a0,t1,7
        image[47] = 32'h00008067; // jalr x0,0(ra)
        image[128] = 32'h34202773; // handler: csrrs a4,mcause,x0
        image[129] = 32'h00e1a023; // sw a4,0(gp); log mcause
        image[130] = 32'h00418193; // addi gp,gp,4
        image[131] = 32'h00074663; // blt a4,x0,interrupt; mcause bit 31: interrupt
        image[132] = 32'h34149073; // csrrw x0,mepc,s1; an exception resumes at s1
        image[133] = 32'h30200073; // mret
        image[134] = 32'h01f77713; // interrupt: andi a4,a4,31
        image[135] = 32'h400006b7; // lui a3,0x40000
        image[136] = 32'h00d70733; // add a4,a4,a3
        image[137] = 32'h0e0728a3; // sw x0,241(a4); DEVICE_BASE + 0xf1 + cause: ACK_SOFT, ACK_TIMER or ACK_EXTERNAL
        image[138] = 32'h30200073; // mret
        image[192] = 32'h050d4515; // compressed: c.li a0,5; c.addi a0,3
        image[193] = 32'h95aa85aa; // c.mv a1,a0; c.add a1,a0
        image[194] = 32'h5810d80c; // c.sw a1,48(s0); c.lw a2,48(s0)
        image[195] = 32'h06130001; // c.nop; padding; addi a2,a2,1; spans two 8-byte beats (low half)
        image[196] = 32'ha0110016; // (high half of addi a2,a2,1); c.j compressed_skip
        image[197] = 32'h2a230001; // c.nop; skipped; compressed_skip: sw a2,52(s0) (low half)
        image[198] = 32'h806702c4; // (high half of sw a2,52(s0)); jalr x0,0(ra) (low half)
        image[199] = 32'h00000000; // (high half of jalr x0,0(ra))
        if (core_uarch_pkg::C_EXTENSION) begin
            image[42] = 32'h258000ef; // compressed_call: jal ra,compressed
            golden[12] = 32'd16;
            golden[13] = 32'd17;
        end

        device_initial = '{default: 32'h0};
        instruction_latency = 0;
        data_latency = 0;
        run();
        baseline = records;
        for (int fetch_delay = 0; fetch_delay <= 5; fetch_delay++) begin
            for (int data_delay = 0; data_delay <= 5; data_delay++) begin
                instruction_latency = fetch_delay;
                data_latency = data_delay;
                run();
                compare($sformatf("instruction %0d data %0d", fetch_delay, data_delay));
            end
        end

        instruction_latency = 2;
        data_latency = 2;
        fetch_hold_address = 32'h80000070; // loop
        fetch_hold_cycles = 200;
        run();
        compare("loop lookup held");
        if (!fetch_hold_served) begin
            $fatal(1, "latency: the loop's lookup was never held");
        end

        fetch_hold_cycles = 0;
        data_hold_address = RAM_BASE + 32'h800;
        data_hold_cycles = 200;
        run();
        compare("first store held");
        if (!data_hold_served) begin
            $fatal(1, "latency: the first store was never held");
        end

        data_hold_address = DEVICE_BASE;
        run();
        compare("device load held");
        if (!data_hold_served) begin
            $fatal(1, "latency: the device access was never held");
        end

        data_hold_cycles = 0;
        if (core_uarch_pkg::M_EXTENSION) begin
            reset_sweep();
        end

        $display("CASE latency: %0d runs equal the zero-latency run; %0d resets, %0d with a divide and a load waiting", runs,
            resets, busy_resets);
        finish();
    end
