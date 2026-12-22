// The terminal WFI directly after eight RAM stores and a device store, at
// data latencies 0, 1, 4 and 9, flushed delays 0, 1, 7 and 30 cycles after
// halt and instruction latencies 0 and 3; then with the lookup after the WFI
// held for 50 cycles, and with the last store held for 40.
// The terminal scan (dcache_if.vh) writes back only completed stores and
// excludes accesses, so directed_env checks in every run that halt rises
// only once every retired store has completed, that no access or probe
// is presented while halt is high and halt stays high, that lookups stop
// for good once halt is high with none enabled, and that nothing is
// requested after flushed. The case requires the stored values and that the
// WFI is the last record.
// Included by directed_env.sv with CASE="halt" and USE_TILE = 0.
// Run: make sim source/core_tiles/minor/core.toml BENCH=datapath_tb CASE=directed

    int runs = 0;
    int data_delays [4];
    int flush_delays [4];

    task automatic expect_stores(input string setting);
        runs++;
        if (memory[512] != 32'h00002211 || memory[513] != 32'h22 || memory[514] != 32'h00110022 ||
                memory[515] != 32'h22 || memory[516] != 32'h11 || memory[517] != 32'h11 || device[1] != 32'h22) begin
            $fatal(1, "halt %s: stored words %08x %08x %08x %08x %08x %08x, device %08x", setting, memory[512],
                memory[513], memory[514], memory[515], memory[516], memory[517], device[1]);
        end

        if (records.size() == 0 || !records[records.size() - 1].halt || halt_cycle < 0) begin
            $fatal(1, "halt %s: the WFI is not the last record, or halt never rose", setting);
        end
    endtask

    initial begin
        clear_image();
        image[0] = 32'h800002b7; // lui t0,0x80000
        image[1] = 32'h20028293; // addi t0,t0,0x200; handler at RAM_BASE + 0x200
        image[2] = 32'h30529073; // csrrw x0,mtvec,t0
        image[3] = 32'h80001437; // lui s0,0x80001
        image[4] = 32'h80040413; // addi s0,s0,-2048; s0 = RAM_BASE + 0x800: data
        image[5] = 32'h800011b7; // lui gp,0x80001
        image[6] = 32'hc0018193; // addi gp,gp,-1024; gp = RAM_BASE + 0xc00: trap log
        image[7] = 32'h400007b7; // lui a5,0x40000; a5 = DEVICE_BASE
        image[8] = 32'h01100293; // addi t0,x0,0x11
        image[9] = 32'h00542023; // sw t0,0(s0)
        image[10] = 32'h02200313; // addi t1,x0,0x22
        image[11] = 32'h00642223; // sw t1,4(s0)
        image[12] = 32'h00640423; // sb t1,8(s0)
        image[13] = 32'h00541523; // sh t0,10(s0)
        image[14] = 32'h00642623; // sw t1,12(s0)
        image[15] = 32'h00542823; // sw t0,16(s0)
        image[16] = 32'h006400a3; // sb t1,1(s0); the same word as the first store
        image[17] = 32'h0067a223; // sw t1,4(a5); device word 1
        image[18] = 32'h00542a23; // sw t0,20(s0); the last store, held in one variant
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
        device_initial = '{default: 32'h0};
        data_delays = '{0, 1, 4, 9};
        flush_delays = '{0, 1, 7, 30};
        foreach (data_delays[data_index]) begin
            foreach (flush_delays[flush_index]) begin
                for (int fetch_delay = 0; fetch_delay <= 3; fetch_delay += 3) begin
                    data_latency = data_delays[data_index];
                    flush_delay = flush_delays[flush_index];
                    instruction_latency = fetch_delay;
                    run();
                    expect_stores($sformatf("data %0d flush %0d instruction %0d", data_latency, flush_delay,
                        fetch_delay));
                end
            end
        end

        instruction_latency = 1;
        flush_delay = 3;
        fetch_hold_address = 32'h80000058; // the beat after the WFI
        fetch_hold_cycles = 50;
        for (int data_delay = 0; data_delay <= 4; data_delay += 4) begin
            data_latency = data_delay;
            run();
            expect_stores($sformatf("lookup after the WFI held, data %0d", data_delay));
        end

        fetch_hold_cycles = 0;
        data_latency = 1;
        data_hold_address = RAM_BASE + 32'h814;
        data_hold_cycles = 40;
        run();
        expect_stores("last store held");
        if (!data_hold_served) begin
            $fatal(1, "halt: the last store was never held");
        end

        data_hold_cycles = 0;
        $display("CASE halt: %0d runs", runs);
        finish();
    end
