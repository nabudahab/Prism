// An external interrupt rises on every cycle of a sequence that clears and sets
// mstatus.MIE, returns through MRET with MIE restored, sleeps in a WFI with MIE
// set, and passes a WFI with MIE clear. A timer interrupt 30 cycles after each
// WFI ends a sleep that the external one did not. directed_env checks that
// every interrupt entry has MIE and its mie bit set in the retirement-order
// model, that mepc continues the stream, and that a sleeping core has
// performed its retired device store. The case checks that the main sequence
// ran each ADDI once (s1 = 8).
// Included by directed_env.sv with CASE="interrupt_enable".
// Run: make sim configs/minor.toml BENCH=core_tile_tb CASE=directed


    initial begin
        int length;
        int taken;
        image = '{default: 32'h00000013}; // addi x0,x0,0
        device_initial = '{default: 32'h0};
        image[0] = 32'h800002b7; // lui t0,0x80000; handler at RAM_BASE + 0x200
        image[1] = 32'h20028293; // addi t0,t0,0x200
        image[2] = 32'h30529073; // csrrw x0,mtvec,t0
        image[3] = 32'h000012b7; // lui t0,0x1
        image[4] = 32'h88028293; // addi t0,t0,-1920; t0 = 0x880: MEIE | MTIE
        image[5] = 32'h30429073; // csrrw x0,mie,t0
        image[6] = 32'h30046073; // csrrsi x0,mstatus,8; mstatus.MIE = 1
        image[7] = 32'h40000437; // lui s0,0x40000; s0 = DEVICE_BASE
        image[8] = 32'h00000493; // addi s1,x0,0
        image[9] = 32'h30047073; // csrrci x0,mstatus,8
        image[10] = 32'h00148493; // addi s1,s1,1
        image[11] = 32'h30046073; // csrrsi x0,mstatus,8
        image[12] = 32'h00148493; // addi s1,s1,1
        image[13] = 32'h00148493; // addi s1,s1,1
        image[14] = 32'h30047073; // csrrci x0,mstatus,8
        image[15] = 32'h00148493; // addi s1,s1,1
        image[16] = 32'h30046073; // csrrsi x0,mstatus,8
        image[17] = 32'h00000073; // ecall; MRET returns with MIE = 1
        image[18] = 32'h00148493; // addi s1,s1,1
        image[19] = 32'h02942023; // sw s1,32(s0); device store drained before the sleep ends
        image[20] = 32'h10500073; // wfi; sleeps: MIE = 1
        image[21] = 32'h00148493; // addi s1,s1,1
        image[22] = 32'h30047073; // csrrci x0,mstatus,8
        image[23] = 32'h10500073; // wfi; MIE = 0: an enabled pending source ends it without a trap
        image[24] = 32'h00148493; // addi s1,s1,1
        image[25] = 32'h30046073; // csrrsi x0,mstatus,8
        image[26] = 32'h00148493; // addi s1,s1,1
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
        run();
        length = cycle;
        taken = 0;
        for (int irq = 1; irq <= length; irq++) begin
            irq_cycle = irq;
            run();
            if (registers[9] != 8 || device[8] != 5) begin
                $fatal(1, "interrupt_enable irq %0d: s1 = %0d, device word 8 = %0d", irq, registers[9],
                    device[8]);
            end
            taken += interrupts;
        end

        $display("CASE interrupt_enable: %0d runs, %0d interrupts taken", length, taken);
        finish();
    end
