// Redirects while a lookup is outstanding. A BNE that depends on a load
// ends its beat: it is taken on the first pass and falls through on the
// second. A JALR to a loaded target ends another beat, whose fall-through
// never executes. Each variant holds the first lookup of one fall-through
// beat for 60 cycles, makes it fault, or both, at instruction latencies 0 to 2
// and data latencies 1 and 3. A lookup whose address changes before its
// answer leaves its refill to drain before the next lookup starts
// (icache_if.vh: one refill at a time, and a result completes only a
// matching lookup).
// The case requires the architectural results: the fall-through of the BNE
// executes once, as its second pass, and traps there when its beat faults;
// the JALR's fall-through never executes and its fault never traps. For each
// of the two jumps it requires a run in which a refill was outstanding when
// the jump retired, and it requires a wrong-path lookup answered with
// access_fault, so both situations occur.
// Included by directed_env.sv with CASE="redirect" and USE_TILE = 0.
// Run: make sim source/core_tiles/minor/core.toml BENCH=datapath_tb CASE=directed

    int runs = 0;
    int left = 0; // lookups left before their answer, over every run
    int outstanding [2]; // runs with a refill outstanding as the BNE / JALR retired
    int wrong_path_faults = 0; // faulted lookups in runs whose fault never traps

    initial begin
        string setting;
        clear_image();
        image[0] = 32'h800002b7; // lui t0,0x80000
        image[1] = 32'h20028293; // addi t0,t0,0x200; handler at RAM_BASE + 0x200
        image[2] = 32'h30529073; // csrrw x0,mtvec,t0
        image[3] = 32'h80001437; // lui s0,0x80001
        image[4] = 32'h80040413; // addi s0,s0,-2048; s0 = RAM_BASE + 0x800: data
        image[5] = 32'h800011b7; // lui gp,0x80001
        image[6] = 32'hc0018193; // addi gp,gp,-1024; gp = RAM_BASE + 0xc00: trap log
        image[7] = 32'h400007b7; // lui a5,0x40000; a5 = DEVICE_BASE
        image[8] = 32'h800004b7; // lui s1,0x80000
        image[9] = 32'h0a048493; // addi s1,s1,part_b; s1 = part_b: resume after a fault in fall
        image[10] = 32'h00042283; // lw t0,0(s0); t0 = 1 on the first pass
        image[11] = 32'h04029a63; // branch: bne t0,x0,taken; last word of its beat
        image[12] = 32'h00150513; // fall: addi a0,a0,1
        image[13] = 32'h00a42223; // sw a0,4(s0)
        image[14] = 32'h0680006f; // jal x0,part_b
        image[32] = 32'h00000293; // taken: addi t0,x0,0
        image[33] = 32'h00158593; // addi a1,a1,1
        image[34] = 32'h00b42423; // sw a1,8(s0)
        image[35] = 32'hfa1ff06f; // jal x0,branch; the branch falls through on the second pass
        image[40] = 32'h00c42303; // part_b: lw t1,12(s0); t1 = target
        image[41] = 32'h00030067; // jump: jalr x0,0(t1); last word of its beat
        image[42] = 32'h00160613; // fall_b: addi a2,a2,1
        image[43] = 32'h00c42823; // sw a2,16(s0)
        image[44] = 32'h0380006f; // jal x0,after
        image[56] = 32'h00300393; // target: addi t2,x0,3
        image[57] = 32'h00742a23; // sw t2,20(s0)
        image[58] = 32'h30047073; // after: csrrci x0,mstatus,8
        image[59] = 32'h30401073; // csrrw x0,mie,x0
        image[60] = 32'h10500073; // wfi; terminal: mie == 0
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
        image[512] = 32'd1;
        image[515] = 32'h800000e0; // target
        device_initial = '{default: 32'h0};
        outstanding = '{0, 0};
        // Variant key: bit 0 holds, bit 1 faults; bit 2 selects fall_b, else fall.
        for (int variant = 1; variant < 8; variant++) begin
            if (variant == 4) begin
                continue;
            end

            for (int fetch_delay = 0; fetch_delay <= 2; fetch_delay++) begin
                for (int data_delay = 1; data_delay <= 3; data_delay += 2) begin
                    automatic logic [31:0] beat = variant[2] ? 32'h800000a8 : 32'h80000030; // fall_b or fall
                    automatic bit traps = variant[1] && !variant[2];
                    setting = $sformatf("variant %0d instruction %0d data %0d", variant, fetch_delay, data_delay);
                    instruction_latency = fetch_delay;
                    data_latency = data_delay;
                    fetch_hold_address = beat;
                    fetch_hold_cycles = variant[0] ? 60 : 0;
                    fetch_fault_base = beat;
                    fetch_fault_limit = variant[1] ? beat + 8 : beat;
                    watch_pc = variant[2] ? 32'h800000a4 : 32'h8000002c; // jump or branch
                    run();
                    runs++;
                    left += abandoned_lookups;
                    if (watch_hits != 0) begin
                        outstanding[variant[2]]++;
                    end

                    if (variant[1] && variant[2]) begin
                        wrong_path_faults += fetch_faults;
                    end

                    if (memory[513] != (traps ? 32'd0 : 32'd1) || memory[514] != 32'd1 || memory[516] != 32'd0 ||
                            memory[517] != 32'd3) begin
                        $fatal(1, "redirect %s: results %0d %0d %0d %0d", setting, memory[513], memory[514],
                            memory[516], memory[517]);
                    end

                    if (exceptions != (traps ? 1 : 0)) begin
                        $fatal(1, "redirect %s: %0d exceptions", setting, exceptions);
                    end

                    if (traps && (memory[768] != 32'd1 || last_mepc != beat)) begin
                        $fatal(1, "redirect %s: trap cause %0d at %08x", setting, memory[768], last_mepc);
                    end
                end
            end
        end

        if (outstanding[0] == 0 || outstanding[1] == 0 || wrong_path_faults == 0) begin
            $fatal(1, "redirect: runs with a refill outstanding at the BNE %0d, at the JALR %0d; %0d wrong-path faults",
                outstanding[0], outstanding[1], wrong_path_faults);
        end

        $display("CASE redirect: %0d runs; a refill outstanding at the BNE in %0d, at the JALR in %0d; %0d lookups left before their answer; %0d wrong-path faults",
            runs, outstanding[0], outstanding[1], left, wrong_path_faults);
        finish();
    end
