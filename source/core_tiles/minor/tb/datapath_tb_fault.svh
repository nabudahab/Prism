// Faults on each port at instruction and data latencies 0, 1 and 3. The
// program loads and stores a RAM word, reads MWBERR after a FENCE, loads a
// device word, jumps to two faulting 8-byte beats and then jumps from the beat
// before them; the handler logs mcause and resumes at s1, past the faulting
// instruction and the one after it. Configuration A faults the RAM word,
// configuration B the device word; the fetch beats fault in both. With C a
// separate program jumps to a 32-bit instruction whose high half lies in a
// faulting beat.
// A load or fetch that completes with access_fault traps instead of retiring
// (dcache_if.vh, icache_if.vh), so the case requires the trap records'
// causes and mepc (the faulting instruction, or the spanning instruction's
// first byte), an unchanged rd, no retirement from a faulting beat and no
// trap for the wrong-path lookups after the last jump. lsq retires a RAM
// store before its access and drops one that faults, reporting its line on
// writeback_failed, so the faulting RAM store retires without a trap, leaves
// RAM unchanged and sets MWBERR to its line with VALID. directed_env checks
// that the stores and device accesses completed are exactly the retired ones.
// With M a last program branches on a quotient past a faulting RAM load, which
// the port answers after 1 to 40 cycles. An instruction that does not retire
// leaves no effect, so no run may trap, change mepc, mcause, mtval or the
// load's rd, or retire from the wrong path, also when the fault arrives after
// the branch has retired and before the first instruction at its target.
// Included by directed_env.sv with CASE="fault" and USE_TILE = 0.
// Run: make sim source/core_tiles/minor/core.toml BENCH=datapath_tb CASE=directed

    logic [31:0] trap_pcs [3]; // expected trap records, in order
    logic [31:0] trap_causes [3];
    int trap_count;
    logic [31:0] words [5]; // expected result words from RAM_BASE + 0x800
    // MWBERR after the lost store: its line with VALID.
    localparam logic [31:0] LOST_RECORD = ((RAM_BASE + 32'h900) & ~((32'd1 << coherence_pkg::LINE_OFFSET_W) - 1)) |
        32'h1;

    // The run's trap records must be trap_count records with trap_pcs and
    // trap_causes, each logged by the handler.
    task automatic expect_traps(input string setting);
        int index;
        index = 0;
        foreach (records[position]) begin
            if (records[position].trap) begin
                if (index >= trap_count || records[position].pc != trap_pcs[index] ||
                        records[position].cause != trap_causes[index] || memory[768 + index] != trap_causes[index]) begin
                    $fatal(1, "fault %s: trap %0d at %08x cause %0d (logged %0d)", setting, index, records[position].pc,
                        records[position].cause, memory[768 + index]);
                end
                index++;
            end
            else if (records[position].pc >= fetch_fault_base && records[position].pc < fetch_fault_limit) begin
                $fatal(1, "fault %s: %08x retired from a faulting beat", setting, records[position].pc);
            end
        end

        if (index != trap_count) begin
            $fatal(1, "fault %s: %0d traps, expected %0d", setting, index, trap_count);
        end
    endtask

    task automatic expect_words(input string setting);
        foreach (words[index]) begin
            if (memory[512 + index] != words[index]) begin
                $fatal(1, "fault %s: result word %0d is %08x, expected %08x", setting, index, memory[512 + index],
                    words[index]);
            end
        end
    endtask

    int runs = 0;
    int delays [3];
    int late_faults = 0; // runs whose wrong-path fault arrived between the branch and its target

    task automatic squashed_fault();
        clear_image();
        image[0] = 32'h800002b7; // lui t0,0x80000
        image[1] = 32'h20028293; // addi t0,t0,0x200; handler at RAM_BASE + 0x200
        image[2] = 32'h30529073; // csrrw x0,mtvec,t0
        image[3] = 32'h80001437; // lui s0,0x80001
        image[4] = 32'h80040413; // addi s0,s0,-2048; s0 = RAM_BASE + 0x800: data
        image[5] = 32'h800011b7; // lui gp,0x80001
        image[6] = 32'hc0018193; // addi gp,gp,-1024; gp = RAM_BASE + 0xc00: trap log
        image[7] = 32'h800004b7; // lui s1,0x80000
        image[8] = 32'h06848493; // addi s1,s1,0x68; s1 = target
        image[9] = 32'h123452b7; // lui t0,0x12345
        image[10] = 32'h34129073; // csrrw x0,mepc,t0; the trap CSRs hold 0x12345000 unless the load traps
        image[11] = 32'h34229073; // csrrw x0,mcause,t0
        image[12] = 32'h34329073; // csrrw x0,mtval,t0
        image[13] = 32'h05a00613; // addi a2,x0,0x5a
        image[14] = 32'h06400513; // addi a0,x0,100
        image[15] = 32'h00700593; // addi a1,x0,7
        image[16] = 32'h02b54333; // div t1,a0,a1
        image[17] = 32'h02031263; // branch: bne t1,x0,target; waits for the quotient, predicted not taken
        image[18] = 32'h10042603; // lw a2,256(s0); RAM_BASE + 0x900: wrong path, faults
        image[19] = 32'h00160613; // addi a2,a2,1
        image[26] = 32'h00160693; // target: addi a3,a2,1; 0x5b unless the wrong path wrote a2
        image[27] = 32'h00d42023; // sw a3,0(s0)
        image[28] = 32'h341022f3; // csrrs t0,mepc,x0
        image[29] = 32'h00542223; // sw t0,4(s0)
        image[30] = 32'h342022f3; // csrrs t0,mcause,x0
        image[31] = 32'h00542423; // sw t0,8(s0)
        image[32] = 32'h343022f3; // csrrs t0,mtval,x0
        image[33] = 32'h00542623; // sw t0,12(s0)
        image[34] = 32'h30047073; // csrrci x0,mstatus,8
        image[35] = 32'h30401073; // csrrw x0,mie,x0
        image[36] = 32'h10500073; // wfi; terminal: mie == 0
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
        fetch_fault_limit = 0;
        data_fault_base = RAM_BASE + 32'h900;
        data_fault_limit = RAM_BASE + 32'h904;
        data_hold_address = RAM_BASE + 32'h900;
        data_latency = 0;
        foreach (delays[index]) begin
            for (int wait_cycles = 1; wait_cycles <= 40; wait_cycles++) begin
                automatic string setting = $sformatf("squashed load instruction %0d data %0d", delays[index], wait_cycles);
                int branch_cycle;
                int target_cycle;
                instruction_latency = delays[index];
                data_hold_cycles = wait_cycles;
                run();
                trap_count = 0;
                expect_traps(setting);
                words = '{32'h5b, 32'h12345000, 32'h12345000, 32'h12345000, 32'h0};
                expect_words(setting);
                foreach (records[position]) begin
                    if (records[position].pc == 32'h80000044) begin // branch
                        branch_cycle = record_cycle[position];
                        target_cycle = record_cycle[position + 1];
                        if (records[position + 1].pc != 32'h80000068) begin // target
                            $fatal(1, "fault %s: %08x retired after the branch", setting, records[position + 1].pc);
                        end
                    end
                end

                foreach (port_loads[position]) begin
                    if (port_loads[position].fault && port_loads[position].cycle >= branch_cycle &&
                            port_loads[position].cycle < target_cycle) begin
                        late_faults++;
                    end
                end

                runs++;
            end
        end

        data_hold_cycles = 0;
        if (late_faults == 0) begin
            $fatal(1, "fault: no wrong-path fault arrived between the branch and its target");
        end
    endtask

    initial begin
        string setting;
        device_initial = '{default: 32'h0};
        device_initial[8] = 32'h0000d00d;
        delays = '{0, 1, 3};
        foreach (delays[fetch_index]) begin
            foreach (delays[data_index]) begin
                automatic int fetch_delay = delays[fetch_index];
                automatic int data_delay = delays[data_index];
                clear_image();
                image[0] = 32'h800002b7; // lui t0,0x80000
                image[1] = 32'h20028293; // addi t0,t0,0x200; handler at RAM_BASE + 0x200
                image[2] = 32'h30529073; // csrrw x0,mtvec,t0
                image[3] = 32'h80001437; // lui s0,0x80001
                image[4] = 32'h80040413; // addi s0,s0,-2048; s0 = RAM_BASE + 0x800: data
                image[5] = 32'h800011b7; // lui gp,0x80001
                image[6] = 32'hc0018193; // addi gp,gp,-1024; gp = RAM_BASE + 0xc00: trap log
                image[7] = 32'h400007b7; // lui a5,0x40000; a5 = DEVICE_BASE
                image[8] = 32'h04d00513; // addi a0,x0,77
                image[9] = 32'h800004b7; // lui s1,0x80000
                image[10] = 32'h03448493; // addi s1,s1,resume_load; s1 = resume_load
                image[11] = 32'h10042503; // load_fault: lw a0,256(s0); RAM_BASE + 0x900: faults in configuration A
                image[12] = 32'h06300513; // addi a0,x0,99
                image[13] = 32'h00a42023; // resume_load: sw a0,0(s0)
                image[14] = 32'h03700293; // addi t0,x0,55
                image[15] = 32'h10542023; // store_fault: sw t0,256(s0); RAM_BASE + 0x900: lost in configuration A
                image[16] = 32'h00542223; // sw t0,4(s0)
                image[17] = 32'h0ff0000f; // fence; drains the store buffer
                image[18] = 32'h7c002673; // csrrs a2,0x7c0,x0; a2 = MWBERR
                image[19] = 32'h00c42823; // sw a2,16(s0)
                image[20] = 32'h800004b7; // lui s1,0x80000
                image[21] = 32'h06048493; // addi s1,s1,resume_device; s1 = resume_device
                image[22] = 32'h0207a583; // device_fault: lw a1,32(a5); DEVICE_BASE + 0x20: faults in configuration B
                image[23] = 32'h00b42423; // sw a1,8(s0)
                image[24] = 32'h800004b7; // resume_device: lui s1,0x80000
                image[25] = 32'h06c48493; // addi s1,s1,resume_fetch; s1 = resume_fetch
                image[26] = 32'h0980006f; // jal x0,fault_line; the faulting beats
                image[27] = 32'h00542623; // resume_fetch: sw t0,12(s0)
                image[28] = 32'h08c0006f; // jal x0,line_end
                image[63] = 32'h0140006f; // line_end: jal x0,after_line; the next beats fault and lie on the wrong path
                image[68] = 32'h30047073; // after_line: csrrci x0,mstatus,8
                image[69] = 32'h30401073; // csrrw x0,mie,x0
                image[70] = 32'h10500073; // wfi; terminal: mie == 0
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
                image[576] = 32'h0000abcd;
                instruction_latency = fetch_delay;
                data_latency = data_delay;
                fetch_fault_base = 32'h80000100; // fault_line
                fetch_fault_limit = 32'h80000110; // after_line
                data_fault_base = RAM_BASE + 32'h900;
                data_fault_limit = RAM_BASE + 32'h904;
                setting = $sformatf("A instruction %0d data %0d", fetch_delay, data_delay);
                run();
                trap_pcs = '{32'h8000002c, 32'h80000100, 32'h0};
                trap_causes = '{32'd5, 32'd1, 32'd0};
                trap_count = 2;
                expect_traps(setting);
                words = '{32'd77, 32'd55, 32'h0000d00d, 32'd55, LOST_RECORD};
                expect_words(setting);
                if (memory[576] != 32'h0000abcd || lost_stores != 1) begin
                    $fatal(1, "fault %s: the faulting store wrote RAM or was not lost once (%0d)", setting, lost_stores);
                end

                data_fault_base = DEVICE_BASE + 32'h20;
                data_fault_limit = DEVICE_BASE + 32'h24;
                setting = $sformatf("B instruction %0d data %0d", fetch_delay, data_delay);
                run();
                trap_pcs = '{32'h80000058, 32'h80000100, 32'h0};
                trap_causes = '{32'd5, 32'd1, 32'd0};
                trap_count = 2;
                expect_traps(setting);
                words = '{32'd99, 32'd55, 32'd0, 32'd55, 32'd0};
                expect_words(setting);
                runs += 2;
            end

            if (core_uarch_pkg::C_EXTENSION) begin
                automatic int fetch_delay = delays[fetch_index];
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
                image[9] = 32'h02c48493; // addi s1,s1,resume; s1 = resume
                image[10] = 32'h0d60006f; // jal x0,spanning
                image[11] = 32'h30047073; // resume: csrrci x0,mstatus,8
                image[12] = 32'h30401073; // csrrw x0,mie,x0
                image[13] = 32'h10500073; // wfi; terminal: mie == 0
                image[63] = 32'h05130001; // c.nop; padding; spanning: addi a0,x0,1; its high half lies in the faulting beat (low half)
                image[64] = 32'h00000010; // (high half of addi a0,x0,1)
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
                data_fault_limit = 0;
                fetch_fault_base = 32'h80000100; // the beat after spanning's low half
                fetch_fault_limit = 32'h80000108;
                setting = $sformatf("spanning instruction %0d", fetch_delay);
                run();
                trap_pcs = '{32'h800000fe, 32'h0, 32'h0};
                trap_causes = '{32'd1, 32'd0, 32'd0};
                trap_count = 1;
                expect_traps(setting);
                runs++;
            end
        end

        if (core_uarch_pkg::M_EXTENSION) begin
            squashed_fault();
        end

        $display("CASE fault: %0d runs, %0d with a wrong-path fault between the branch and its target", runs, late_faults);
        finish();
    end
