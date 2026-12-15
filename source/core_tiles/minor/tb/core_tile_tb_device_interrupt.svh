// An external interrupt rises on every cycle from reset release to the end of a
// sequence of device stores and a device load (SYS-01: an interrupt in the
// cycle a device access starts). Each run is checked by directed_env: the
// performed device accesses equal the retired ones in order, so no access is
// performed twice or without retiring, and mepc continues the retirement
// stream. The case also requires final device contents and that the sweep
// reached both outcomes: the handler before the first device store and after it.
// Included by directed_env.sv with CASE="device_interrupt".
// Run: make sim configs/minor.toml BENCH=core_tile_tb CASE=directed


    initial begin
        int length;
        int handler_first;
        int handler_later;
        image = '{default: 32'h00000013}; // addi x0,x0,0
        device_initial = '{default: 32'h0};
        device_initial[4] = 32'h12345678;
        image[0] = 32'h800002b7; // lui t0,0x80000; handler at RAM_BASE + 0x200
        image[1] = 32'h20028293; // addi t0,t0,0x200
        image[2] = 32'h30529073; // csrrw x0,mtvec,t0
        image[3] = 32'h000012b7; // lui t0,0x1
        image[4] = 32'h88028293; // addi t0,t0,-1920; t0 = 0x880: MEIE | MTIE
        image[5] = 32'h30429073; // csrrw x0,mie,t0
        image[6] = 32'h30046073; // csrrsi x0,mstatus,8; mstatus.MIE = 1
        image[7] = 32'h40000437; // lui s0,0x40000; s0 = DEVICE_BASE
        image[8] = 32'h00100313; // addi t1,x0,1
        image[9] = 32'h00200393; // addi t2,x0,2
        image[10] = 32'h00300513; // addi a0,x0,3
        image[11] = 32'h00642023; // first_store: sw t1,0(s0); first device store
        image[12] = 32'h00742223; // sw t2,4(s0)
        image[13] = 32'h01042583; // lw a1,16(s0); device load
        image[14] = 32'h00a42423; // sw a0,8(s0)
        image[15] = 32'h00b42623; // sw a1,12(s0)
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
        run();
        length = cycle;
        handler_first = 0;
        handler_later = 0;
        for (int latency = 1; latency <= 4; latency += 3) begin
            data_latency = latency;
            for (int irq = 1; irq <= length + 20; irq++) begin
                irq_cycle = irq;
                run();
                if (device[0] != 1 || device[1] != 2 || device[2] != 3 ||
                        device[3] != 32'h12345678) begin
                    $fatal(1, "device_interrupt irq %0d: device words %h %h %h %h", irq, device[0],
                        device[1], device[2], device[3]);
                end

                if (interrupts != 0 && performed[0].address == 32'h400000fc) begin
                    handler_first++;
                end
                else if (interrupts != 0) begin
                    handler_later++;
                end
            end
        end

        if (handler_first == 0 || handler_later == 0) begin
            $fatal(1, "device_interrupt: handler before the first device store in %0d runs, after in %0d",
                handler_first, handler_later);
        end

        $display("CASE device_interrupt: %0d runs with the handler first, %0d after a device access",
            handler_first, handler_later);
        finish();
    end
