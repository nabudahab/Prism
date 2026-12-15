// Interrupts at the boundary. Three sweeps raise one source on every cycle
// of the program: external with the first RAM load held for 30 cycles, soft
// with the device load's beat held for 30, and timer with the device load
// itself held for 30, so the source rises while an access or a lookup is
// outstanding. The handler logs mcause and acknowledges the source with a
// device store before MRET. A final program raises all three while
// mstatus.MIE is clear and then sets it.
// Each run must leave the results of the run without an interrupt, take the
// interrupt at most once (lsq performs a device store before younger
// instructions retire, so the acknowledgement lowers the source before MRET),
// and log the raised cause. directed_env checks that an interrupt is entered
// only when enabled, that mepc continues the retirement stream, and that the
// device accesses performed are exactly the retired ones, so an interrupt
// never repeats or drops the held device load. The final program must take
// MEI, MSI and MTI in that order (privileged specification, mip priority).
// With M another sweep raises external on every cycle of a divide followed by
// a RAM load, which may read the port before the divide retires. An interrupt
// taken at the divide discards that read: the load must retire exactly once,
// after MRET. The sweep must hold interrupts at the divide both before the
// load's first read and after it, so it crosses the first cycle in which the
// load could start. The load can also issue behind the CSR write that sets
// mstatus.MIE; that write discards it, and its read does not count.
// Included by directed_env.sv with CASE="interrupt" and USE_TILE = 0.
// Run: make sim source/core_tiles/minor/core.toml BENCH=datapath_tb CASE=directed

    int runs = 0;
    int taken = 0;
    logic [31:0] causes [3]; // mcause of each sweep's source
    int before_read = 0; // interrupts at the divide with no earlier read of the load
    int after_read = 0; // interrupts at the divide with the load's first read completed

    task automatic divide_sweep(input int latency);
        int length;
        clear_image();
        image[0] = 32'h800002b7; // lui t0,0x80000
        image[1] = 32'h20028293; // addi t0,t0,0x200; handler at RAM_BASE + 0x200
        image[2] = 32'h30529073; // csrrw x0,mtvec,t0
        image[3] = 32'h80001437; // lui s0,0x80001
        image[4] = 32'h80040413; // addi s0,s0,-2048; s0 = RAM_BASE + 0x800: data
        image[5] = 32'h800011b7; // lui gp,0x80001
        image[6] = 32'hc0018193; // addi gp,gp,-1024; gp = RAM_BASE + 0xc00: trap log
        image[7] = 32'h000012b7; // lui t0,0x1
        image[8] = 32'h88828293; // addi t0,t0,-1912; t0 = 0x888: MEIE | MTIE | MSIE
        image[9] = 32'h30429073; // csrrw x0,mie,t0
        image[10] = 32'h06400513; // addi a0,x0,100
        image[11] = 32'h00700593; // addi a1,x0,7
        image[12] = 32'h30046073; // csrrsi x0,mstatus,8; mstatus.MIE = 1
        image[13] = 32'h02b54333; // divide: div t1,a0,a1; 14
        image[14] = 32'h00042383; // load: lw t2,0(s0); 0x40
        image[15] = 32'h00730633; // add a2,t1,t2
        image[16] = 32'h00c42223; // sw a2,4(s0)
        image[17] = 32'hb02027f3; // csrrs a5,minstret,x0; compared with the retired count
        image[18] = 32'h30047073; // csrrci x0,mstatus,8
        image[19] = 32'h30401073; // csrrw x0,mie,x0
        image[20] = 32'h10500073; // wfi; terminal: mie == 0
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
        image[512] = 32'h40;
        instruction_latency = 0;
        data_latency = latency;
        irq_cycle = -1;
        run();
        length = cycle;
        for (int rise = 1; rise <= length; rise++) begin
            int loads;
            int entry;
            int reads;
            irq_cycle = rise;
            run();
            runs++;
            loads = 0;
            entry = -1;
            reads = 0;
            foreach (records[index]) begin
                if (records[index].trap) begin
                    entry = index;
                end
                else if (records[index].pc == 32'h80000038) begin // load
                    loads++;
                    if (records[index].rd_value != 32'h40) begin
                        $fatal(1, "interrupt behind a divide at cycle %0d: the load returned %08x", rise,
                            records[index].rd_value);
                    end
                end
            end

            if (interrupts > 1 || loads != 1 || memory[513] != 32'd78 ||
                    (interrupts == 1 && memory[768] != 32'h8000000b)) begin
                $fatal(1, "interrupt behind a divide at cycle %0d: %0d interrupts, %0d loads, sum %0d, cause %08x", rise,
                    interrupts, loads, memory[513], memory[768]);
            end

            if (entry >= 0 && records[entry].pc == 32'h80000034) begin // divide
                // The CSR write retires directly before the divide.
                if (entry == 0 || records[entry-1].pc != 32'h80000030) begin
                    $fatal(1, "interrupt behind a divide at cycle %0d: the record before the divide's is %08x", rise,
                        entry == 0 ? 32'b0 : records[entry-1].pc);
                end

                // A read sent no later than the CSR write's retirement
                // completes within latency + 1 cycles of it; the refetched
                // load starts later.
                foreach (port_loads[index]) begin
                    if (port_loads[index].cycle > record_cycle[entry-1] + latency + 1 &&
                            port_loads[index].cycle < record_cycle[entry]) begin
                        reads++;
                    end
                end

                if (reads == 0) begin
                    before_read++;
                end
                else begin
                    after_read++;
                end
            end
        end

        irq_cycle = -1;
    endtask

    // Sweep key: 0 external with the RAM load held, 1 soft with the device
    // load's beat held, 2 timer with the device load held.
    task automatic sweep(input int source, input int length);
        for (int rise = 1; rise <= length; rise++) begin
            irq_cycle = source == 0 ? rise : -1;
            soft_cycle = source == 1 ? rise : -1;
            timer_cycle = source == 2 ? rise : -1;
            run();
            runs++;
            if (memory[512] != 32'h40 || memory[513] != 32'h45 || memory[514] != 32'd1 || memory[515] != 32'h145 ||
                    device[1] != 32'h145) begin
                $fatal(1, "interrupt source %0d at cycle %0d: results %08x %08x %08x %08x, device %08x", source, rise,
                    memory[512], memory[513], memory[514], memory[515], device[1]);
            end

            if (interrupts > 1 || (interrupts == 1 &&
                    memory[768] != causes[source])) begin
                $fatal(1, "interrupt source %0d at cycle %0d: %0d interrupts, cause %08x", source, rise, interrupts,
                    memory[768]);
            end

            taken += interrupts;
        end
    endtask

    initial begin
        int length;
        causes = '{32'h8000000b, 32'h80000003, 32'h80000007};
        clear_image();
        image[0] = 32'h800002b7; // lui t0,0x80000
        image[1] = 32'h20028293; // addi t0,t0,0x200; handler at RAM_BASE + 0x200
        image[2] = 32'h30529073; // csrrw x0,mtvec,t0
        image[3] = 32'h80001437; // lui s0,0x80001
        image[4] = 32'h80040413; // addi s0,s0,-2048; s0 = RAM_BASE + 0x800: data
        image[5] = 32'h800011b7; // lui gp,0x80001
        image[6] = 32'hc0018193; // addi gp,gp,-1024; gp = RAM_BASE + 0xc00: trap log
        image[7] = 32'h400007b7; // lui a5,0x40000; a5 = DEVICE_BASE
        image[8] = 32'h000012b7; // lui t0,0x1
        image[9] = 32'h88828293; // addi t0,t0,-1912; t0 = 0x888: MEIE | MTIE | MSIE
        image[10] = 32'h30429073; // csrrw x0,mie,t0
        image[11] = 32'h30046073; // csrrsi x0,mstatus,8; mstatus.MIE = 1
        image[12] = 32'h00042283; // lw t0,0(s0); held in the external sweep
        image[13] = 32'h00528293; // addi t0,t0,5
        image[14] = 32'h00542223; // sw t0,4(s0)
        image[15] = 32'h0007a303; // device_load: lw t1,0(a5); held in the timer sweep
        image[16] = 32'h00530333; // add t1,t1,t0
        image[17] = 32'h0067a223; // sw t1,4(a5)
        image[18] = 32'h00400393; // addi t2,x0,4
        image[19] = 32'h00742423; // loop: sw t2,8(s0)
        image[20] = 32'hfff38393; // addi t2,t2,-1
        image[21] = 32'hfe039ce3; // bne t2,x0,loop
        image[22] = 32'h00642623; // sw t1,12(s0)
        image[23] = 32'h30047073; // csrrci x0,mstatus,8
        image[24] = 32'h30401073; // csrrw x0,mie,x0
        image[25] = 32'h10500073; // wfi; terminal: mie == 0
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
        image[512] = 32'h40;
        device_initial = '{default: 32'h0};
        device_initial[0] = 32'h100;
        instruction_latency = 1;
        data_latency = 1;
        run();
        length = cycle + 40;

        data_hold_address = RAM_BASE + 32'h800;
        data_hold_cycles = 30;
        sweep(0, length);
        data_hold_cycles = 0;
        instruction_latency = 0;
        data_latency = 0;
        fetch_hold_address = 32'h8000003c; // device_load
        fetch_hold_cycles = 30;
        sweep(1, length);
        fetch_hold_cycles = 0;
        instruction_latency = 2;
        data_latency = 2;
        data_hold_address = DEVICE_BASE;
        data_hold_cycles = 30;
        sweep(2, length);
        data_hold_cycles = 0;
        if (taken == 0) begin
            $fatal(1, "interrupt: no sweep run took its interrupt");
        end

        irq_cycle = -1;
        soft_cycle = -1;
        timer_cycle = -1;
        clear_image();
        image[0] = 32'h800002b7; // lui t0,0x80000
        image[1] = 32'h20028293; // addi t0,t0,0x200; handler at RAM_BASE + 0x200
        image[2] = 32'h30529073; // csrrw x0,mtvec,t0
        image[3] = 32'h80001437; // lui s0,0x80001
        image[4] = 32'h80040413; // addi s0,s0,-2048; s0 = RAM_BASE + 0x800: data
        image[5] = 32'h800011b7; // lui gp,0x80001
        image[6] = 32'hc0018193; // addi gp,gp,-1024; gp = RAM_BASE + 0xc00: trap log
        image[7] = 32'h400007b7; // lui a5,0x40000; a5 = DEVICE_BASE
        image[8] = 32'h000012b7; // lui t0,0x1
        image[9] = 32'h88828293; // addi t0,t0,-1912; t0 = 0x888: MEIE | MTIE | MSIE
        image[10] = 32'h30429073; // csrrw x0,mie,t0
        image[11] = 32'h01400293; // addi t0,x0,20
        image[12] = 32'hfff28293; // spin: addi t0,t0,-1
        image[13] = 32'hfe029ee3; // bne t0,x0,spin; all three sources rise meanwhile
        image[14] = 32'h30046073; // csrrsi x0,mstatus,8; mstatus.MIE = 1
        image[15] = 32'h00000013; // addi x0,x0,0
        image[16] = 32'h00000013; // addi x0,x0,0
        image[17] = 32'h00000013; // addi x0,x0,0
        image[18] = 32'h00000013; // addi x0,x0,0
        image[19] = 32'h30047073; // csrrci x0,mstatus,8
        image[20] = 32'h30401073; // csrrw x0,mie,x0
        image[21] = 32'h10500073; // wfi; terminal: mie == 0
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
        for (int delay = 0; delay <= 3; delay += 3) begin
            instruction_latency = delay;
            data_latency = delay;
            irq_cycle = 2;
            soft_cycle = 2;
            timer_cycle = 2;
            run();
            if (interrupts != 3 || memory[768] != 32'h8000000b || memory[769] != 32'h80000003 ||
                    memory[770] != 32'h80000007) begin
                $fatal(1, "interrupt priority latency %0d: %0d interrupts, causes %08x %08x %08x", delay, interrupts,
                    memory[768], memory[769], memory[770]);
            end
        end

        irq_cycle = -1;
        soft_cycle = -1;
        timer_cycle = -1;
        if (core_uarch_pkg::M_EXTENSION) begin
            divide_sweep(0);
            divide_sweep(1);
            divide_sweep(6);
            if (before_read == 0 || after_read == 0) begin
                $fatal(1, "interrupt: %0d interrupts at the divide before the load's first read, %0d after it",
                    before_read, after_read);
            end
        end

        $display("CASE interrupt: %0d sweep runs, %0d interrupts taken; MEI, MSI, MTI in priority order", runs, taken);
        $display("CASE interrupt: at the divide, %0d interrupts before the load's first read, %0d after it",
            before_read, after_read);
        finish();
    end
