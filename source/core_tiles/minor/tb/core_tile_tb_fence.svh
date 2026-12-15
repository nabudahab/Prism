// A program calls a routine, rewrites the routine's first instruction through
// the D-cache, runs FENCE and FENCE.I, and calls it again; an external
// interrupt rises on every cycle of the run, at two latency settings. The
// second call must run the rewritten instruction, and the FENCE record must
// retire after the dirty line reached RAM (Minor's FENCE cleans the D-cache).
// directed_env checks precise interrupt entry around both fences.
// Included by directed_env.sv with CASE="fence".
// Run: make sim configs/minor.toml BENCH=core_tile_tb CASE=directed

    int fence_seen = 0;

    // At the FENCE record, backing RAM already holds the rewritten word.
    always @(negedge clk) begin
        #3;
        if (n_rst && records.size() > fence_seen) begin
            for (int index = fence_seen; index < records.size(); index++) begin
                if (!records[index].trap && records[index].instruction == 32'h0ff0000f &&
                        memory[160] != 32'h05500613) begin
                    $fatal(1, "fence: FENCE retired before the rewritten line reached RAM");
                end
            end
            fence_seen = records.size();
        end
        else if (!n_rst) begin
            fence_seen = 0;
        end
    end

    initial begin
        int length;
        image = '{default: 32'h00000013}; // addi x0,x0,0
        device_initial = '{default: 32'h0};
        image[0] = 32'h800002b7; // lui t0,0x80000; handler at RAM_BASE + 0x200
        image[1] = 32'h20028293; // addi t0,t0,0x200
        image[2] = 32'h30529073; // csrrw x0,mtvec,t0
        image[3] = 32'h000012b7; // lui t0,0x1
        image[4] = 32'h88028293; // addi t0,t0,-1920; t0 = 0x880: MEIE | MTIE
        image[5] = 32'h30429073; // csrrw x0,mie,t0
        image[6] = 32'h30046073; // csrrsi x0,mstatus,8; mstatus.MIE = 1
        image[7] = 32'h800004b7; // lui s1,0x80000; s1 = RAM_BASE
        image[8] = 32'h260000ef; // jal ra,site; site runs from the I-cache
        image[9] = 32'h30c4a023; // sw a2,0x300(s1)
        image[10] = 32'h3804a283; // lw t0,0x380(s1); t0 = the replacement instruction
        image[11] = 32'h2854a023; // sw t0,0x280(s1); rewrite site in the D-cache
        image[12] = 32'h0ff0000f; // fence; cleans the D-cache
        image[13] = 32'h0000100f; // fence.i; site must now hold the replacement
        image[14] = 32'h248000ef; // jal ra,site; site runs from the I-cache
        image[15] = 32'h30c4a223; // sw a2,0x304(s1)
        image[16] = 32'h30047073; // csrrci x0,mstatus,8
        image[17] = 32'h30401073; // csrrw x0,mie,x0
        image[18] = 32'h10500073; // wfi; terminal: mie == 0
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
        image[160] = 32'h01100613; // site: addi a2,x0,0x11
        image[161] = 32'h00008067; // jalr x0,0(ra)
        image[224] = 32'h05500613; // addi a2,x0,0x55; the replacement, at RAM_BASE + 0x380
        for (int latency = 2; latency <= 6; latency += 4) begin
            instruction_latency = latency;
            data_latency = latency;
            irq_cycle = -1;
            run();
            length = cycle;
            for (int irq = 1; irq <= length; irq++) begin
                irq_cycle = irq;
                run();
                if (memory[192] != 32'h11 || memory[193] != 32'h55) begin
                    $fatal(1, "fence latency %0d irq %0d: first call %h, second call %h", latency, irq,
                        memory[192], memory[193]);
                end
            end
        end

        $display("CASE fence: FENCE.I ran the rewritten instruction under every interrupt cycle");
        finish();
    end
