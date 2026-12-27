// Flat instruction memory feeds mixed-width programs under C with hits, misses and faults
// on either word of a split fetch, and FENCE, FENCE.I and WFI at PC = 2 mod 4 with
// a driven MSIP wake. Compare retirement against the expected records.
// Without C, check the illegal-instruction trap.
// Run: make sim source/core_tiles/base/core.toml BENCH=datapath_tb CASE=directed

            bit done = 1'b0;

            logic clk = 0;
            logic n_rst = 0;
            logic soft_irq = 0; // MSIP source; wakes WFI while mstatus.MIE stays clear
            logic wake_on_sleep = 0; // raise MSIP only once the first WFI sleeps
            always #5 begin
                if (!done) begin
                    clk = !clk;
                end
            end
            icache_if fetch();
            dcache_if data();
            datapath #(.EXTENSIONS(EXTENSIONS)) DUT(.clk(clk), .n_rst(n_rst), .icache(fetch), .dcache(data),
                .soft_irq(soft_irq), .timer_irq(1'b0), .external_irq(1'b0));
            typedef struct packed {
                logic [31:0] pc;
                logic [31:0] pc_after;
                logic [4:0] rd; // x0 when the record writes no register
                logic [31:0] rd_value;
            } expected_record_t;
            logic [15:0] memory[0:1023]; // unified code and data, byte addresses 0x000-0x7ff
            logic [31:0] data_word;
            logic [31:0] data_mask; // the access's bytes, low-justified
            logic [31:0] lane_mask; // the access's bytes within data_word
            logic [1:0][31:0] fault_word; // word-aligned fetch addresses that fault
            logic [1:0] fault_armed;
            logic [1:0] fault_seen; // the armed word has faulted; another lookup disarms it
            logic [1:0] fault_used; // slots the program arms
            logic slow_fetch = 0; // one lookup in three misses
            logic halted; // the terminal WFI has drained
            logic [1:0] fetch_phase = 0;
            expected_record_t expected[$];

            // A faulting word keeps faulting until a lookup of another word,
            // as icache_if.vh retains a failed line.
            assign fetch.read_data = {memory[{fetch.address[10:2], 1'b1}], memory[{fetch.address[10:2], 1'b0}]};
            assign fetch.read_beat = {memory[{fetch.address[10:3], 2'b11}],
                memory[{fetch.address[10:3], 2'b10}], memory[{fetch.address[10:3], 2'b01}],
                memory[{fetch.address[10:3], 2'b00}]};
            assign fetch.access_fault = fetch.read_enable &&
                ((fault_armed[0] && fetch.address == fault_word[0]) ||
                (fault_armed[1] && fetch.address == fault_word[1]));
            assign fetch.hit = fetch.read_enable && !fetch.access_fault && (!slow_fetch || fetch_phase != 0);
            assign fetch.invalidate_done = fetch.invalidate;
            assign data_word = {memory[{data.address[10:2], 1'b1}], memory[{data.address[10:2], 1'b0}]};
            assign data_mask = data.size == ACCESS_BYTE ? 32'hff :
                data.size == ACCESS_HALF ? 32'hffff : 32'hffffffff;
            assign lane_mask = data_mask << (8 * data.address[1:0]);
            assign data.read_data = (data_word >> (8 * data.address[1:0])) & data_mask;
            assign data.hit = data.read_enable || data.write_enable;
            assign data.access_fault = 1'b0;
            assign data.writeback_failed = 1'b0;
            assign data.writeback_failed_line = '0;
            assign data.lock_wait = 1'b0;
            assign data.snooped = 1'b0;
            assign data.snooped_address = '0;
            assign data.clean_done = data.clean;
            assign data.flushed = data.halt;
            assign halted = data.halt;

            always @(posedge clk) begin
                if (n_rst) begin
                    fetch_phase <= fetch_phase == 2 ? 2'd0 : fetch_phase + 2'd1;
                    if (fetch.read_enable && fetch.address[1:0] != 0) begin
                        $fatal(1, "Fetch address %h is not word-aligned", fetch.address);
                    end

                    for (int slot = 0; slot < 2; slot++) begin
                        if (fault_armed[slot] && fetch.read_enable) begin
                            if (fetch.address == fault_word[slot]) begin
                                fault_seen[slot] <= 1'b1;
                            end
                            else if (fault_seen[slot]) begin
                                fault_armed[slot] <= 1'b0;
                            end
                        end
                    end

                    if (wake_on_sleep && DUT.wfi_sleeping && DUT.csrFile.state.mie != 0) begin
                        soft_irq <= 1'b1;
                    end

                    if (data.write_enable) begin
                        {memory[{data.address[10:2], 1'b1}], memory[{data.address[10:2], 1'b0}]} <=
                            (data_word & ~lane_mask) | ((data.write_data << (8 * data.address[1:0])) & lane_mask);
                    end
                end
            end

            // Each retirement must match the next expected record. Its
            // instruction field holds the raw encoding at its PC: a 16-bit
            // parcel zero-extended, or both halves of a 32-bit instruction.
            always @(negedge clk) begin
                #1;
                if (n_rst && DUT.retired.valid && !DUT.retired.trap) begin
                    automatic expected_record_t record;
                    automatic logic [15:0] parcel = memory[DUT.retired.pc[10:1]];
                    automatic logic [31:0] raw = parcel[1:0] == 2'b11 ?
                        {memory[DUT.retired.pc[10:1] + 1], parcel} : {16'b0, parcel};
                    if (expected.size() == 0) begin
                        $fatal(1, "Unexpected retirement at %h", DUT.retired.pc);
                    end
                    record = expected.pop_front();
                    if (DUT.retired.pc != record.pc || DUT.retired.instruction != raw ||
                            DUT.retired.pc_after != record.pc_after ||
                            DUT.retired.rd != record.rd ||
                            (record.rd != 0 && DUT.retired.rd_value != record.rd_value)) begin
                        $fatal(1, "Retired pc=%h instruction=%h pc_after=%h x%0d=%h; expected pc=%h instruction=%h pc_after=%h x%0d=%h",
                            DUT.retired.pc, DUT.retired.instruction, DUT.retired.pc_after,
                            DUT.retired.rd, DUT.retired.rd_value, record.pc, raw, record.pc_after,
                            record.rd, record.rd_value);
                    end
                end
            end

            task automatic place16(input logic [31:0] address, input logic [15:0] encoding);
                memory[address[10:1]] = encoding;
            endtask

            task automatic place32(input logic [31:0] address, input logic [31:0] encoding);
                memory[address[10:1]] = encoding[15:0];
                memory[address[10:1] + 1] = encoding[31:16];
            endtask

            task automatic expect_record(input logic [31:0] pc, input logic [31:0] pc_after,
                    input logic [4:0] rd, input logic [31:0] rd_value);
                expected.push_back({pc, pc_after, rd, rd_value});
            endtask

            task automatic clear_memory();
                for (int i = 0; i < 1024; i++) begin
                    memory[i] = 16'h0000;
                end
                fault_armed = '0;
                fault_seen = '0;
                fault_used = '0;
            endtask

            // Reset, run the loaded program to its terminal WFI and require
            // every expected record and every armed fault.
            task automatic run_program(input string name);
                repeat (2) begin
                    @(negedge clk);
                end
                #2;
                n_rst = 1;
                wait (halted);
                @(negedge clk);
                #2;
                if (expected.size() != 0 || fault_seen != fault_used) begin
                    $fatal(1, "%s: %0d records left, faults armed=%b seen=%b", name, expected.size(),
                        fault_used, fault_seen);
                end
                $display("CASE %s", name);
                n_rst = 0;
            endtask

            initial begin
                if (C_EXTENSION) begin
                    // Mixed widths with 32-bit instructions straddling words at
                    // 0x002, 0x00a, 0x016, 0x02a, 0x042 and 0x046; jumps,
                    // returns and branches to 2-byte-aligned targets; compressed
                    // loads and stores. Records are Spike's for this program.
                    // Trial 0 hits every lookup; trial 1 misses one in three.
                    for (int trial = 0; trial < 2; trial++) begin
                        slow_fetch = trial == 1;
                        clear_memory();
                        place16(32'h000, 16'h4405); // c.li s0,1
                        place32(32'h002, 32'h12300493); // addi s1,zero,291
                        place16(32'h006, 16'h0409); // c.addi s0,2
                        place16(32'h008, 16'h0001); // c.addi zero,0
                        place32(32'h00a, 32'h40000113); // addi sp,zero,1024
                        place16(32'h00e, 16'h0808); // c.addi4spn a0,sp,16
                        place16(32'h010, 16'hc140); // c.sw s0,4(a0)
                        place16(32'h012, 16'h414c); // c.lw a1,4(a0)
                        place16(32'h014, 16'h95a6); // c.add a1,s1
                        place32(32'h016, 32'h00b52623); // sw a1,12(a0)
                        place16(32'h01a, 16'hc42e); // c.swsp a1,8(sp)
                        place16(32'h01c, 16'h4622); // c.lwsp a2,8(sp)
                        place16(32'h01e, 16'h86b2); // c.mv a3,a2
                        place16(32'h020, 16'h0692); // c.slli a3,0x4
                        place16(32'h022, 16'h8285); // c.srli a3,0x1
                        place16(32'h024, 16'h6749); // c.lui a4,0x12
                        place16(32'h026, 16'h6105); // c.addi16sp sp,32
                        place16(32'h028, 16'h0001); // c.addi zero,0
                        place32(32'h02a, 32'h032000ef); // jal ra,0x5c
                        place16(32'h02e, 16'h280d); // c.jal 0x60
                        place16(32'h030, 16'he019); // c.bnez s0,0x36
                        place16(32'h032, 16'h479d); // c.li a5,7
                        place16(32'h034, 16'h47a1); // c.li a5,8
                        place16(32'h036, 16'hc001); // c.beqz s0,0x36
                        place32(32'h038, 32'h00840563); // beq s0,s0,0x42
                        place32(32'h03c, 32'h00900793); // addi a5,zero,9
                        place16(32'h040, 16'h47a9); // c.li a5,10
                        place32(32'h042, 32'h00000297); // auipc t0,0x0
                        place32(32'h046, 32'h00c28367); // jalr t1,12(t0)
                        place16(32'h04a, 16'h47ad); // c.li a5,11
                        place16(32'h04c, 16'h47b1); // c.li a5,12
                        place16(32'h04e, 16'ha011); // c.j 0x52
                        place16(32'h050, 16'h47b5); // c.li a5,13
                        place16(32'h052, 16'h839a); // c.mv t2,t1
                        place32(32'h054, 32'h30405073); // csrrwi zero,mie,0
                        place32(32'h058, 32'h10500073); // wfi
                        place16(32'h05c, 16'h0411); // c.addi s0,4
                        place16(32'h05e, 16'h8082); // c.jr ra
                        place16(32'h060, 16'h0421); // c.addi s0,8
                        place16(32'h062, 16'h8286); // c.mv t0,ra
                        place16(32'h064, 16'h9282); // c.jalr t0
                        expect_record(32'h000, 32'h002, 5'd8, 32'h00000001);
                        expect_record(32'h002, 32'h006, 5'd9, 32'h00000123);
                        expect_record(32'h006, 32'h008, 5'd8, 32'h00000003);
                        expect_record(32'h008, 32'h00a, 5'd0, 32'h00000000);
                        expect_record(32'h00a, 32'h00e, 5'd2, 32'h00000400);
                        expect_record(32'h00e, 32'h010, 5'd10, 32'h00000410);
                        expect_record(32'h010, 32'h012, 5'd0, 32'h00000000);
                        expect_record(32'h012, 32'h014, 5'd11, 32'h00000003);
                        expect_record(32'h014, 32'h016, 5'd11, 32'h00000126);
                        expect_record(32'h016, 32'h01a, 5'd0, 32'h00000000);
                        expect_record(32'h01a, 32'h01c, 5'd0, 32'h00000000);
                        expect_record(32'h01c, 32'h01e, 5'd12, 32'h00000126);
                        expect_record(32'h01e, 32'h020, 5'd13, 32'h00000126);
                        expect_record(32'h020, 32'h022, 5'd13, 32'h00001260);
                        expect_record(32'h022, 32'h024, 5'd13, 32'h00000930);
                        expect_record(32'h024, 32'h026, 5'd14, 32'h00012000);
                        expect_record(32'h026, 32'h028, 5'd2, 32'h00000420);
                        expect_record(32'h028, 32'h02a, 5'd0, 32'h00000000);
                        expect_record(32'h02a, 32'h05c, 5'd1, 32'h0000002e);
                        expect_record(32'h05c, 32'h05e, 5'd8, 32'h00000007);
                        expect_record(32'h05e, 32'h02e, 5'd0, 32'h00000000);
                        expect_record(32'h02e, 32'h060, 5'd1, 32'h00000030);
                        expect_record(32'h060, 32'h062, 5'd8, 32'h0000000f);
                        expect_record(32'h062, 32'h064, 5'd5, 32'h00000030);
                        expect_record(32'h064, 32'h030, 5'd1, 32'h00000066);
                        expect_record(32'h030, 32'h036, 5'd0, 32'h00000000);
                        expect_record(32'h036, 32'h038, 5'd0, 32'h00000000);
                        expect_record(32'h038, 32'h042, 5'd0, 32'h00000000);
                        expect_record(32'h042, 32'h046, 5'd5, 32'h00000042);
                        expect_record(32'h046, 32'h04e, 5'd6, 32'h0000004a);
                        expect_record(32'h04e, 32'h052, 5'd0, 32'h00000000);
                        expect_record(32'h052, 32'h054, 5'd7, 32'h0000004a);
                        expect_record(32'h054, 32'h058, 5'd0, 32'h00000000);
                        expect_record(32'h058, 32'h05c, 5'd0, 32'h00000000);
                        run_program(trial == 0 ? "C sequencing, straddled fetch and 2-byte-aligned targets" :
                            "C sequencing with fetch misses");
                    end
                    slow_fetch = 0;

                    // FENCE, FENCE.I and a resumed WFI at PC = 2 mod 4 continue at
                    // PC+4, which is also 2 mod 4. With mstatus.MIE clear, MSIP
                    // wakes WFI without a trap. Trial 0 holds MSIP pending before
                    // WFI; trial 1 raises it once WFI sleeps.
                    for (int trial = 0; trial < 2; trial++) begin
                        clear_memory();
                        soft_irq = trial == 0;
                        wake_on_sleep = trial == 1;
                        place16(32'h000, 16'h4405); // c.li s0,1
                        place32(32'h002, 32'h0ff0000f); // fence iorw,iorw
                        place16(32'h006, 16'h0409); // c.addi s0,2
                        place16(32'h008, 16'h0001); // c.addi zero,0
                        place32(32'h00a, 32'h0000100f); // fence.i
                        place16(32'h00e, 16'h0411); // c.addi s0,4
                        place32(32'h010, 32'h30446073); // csrrsi zero,mie,8
                        place16(32'h014, 16'h0001); // c.addi zero,0
                        place32(32'h016, 32'h10500073); // wfi
                        place16(32'h01a, 16'h0421); // c.addi s0,8
                        place32(32'h01c, 32'h30405073); // csrrwi zero,mie,0
                        place32(32'h020, 32'h10500073); // wfi
                        expect_record(32'h000, 32'h002, 5'd8, 32'h00000001);
                        expect_record(32'h002, 32'h006, 5'd0, 32'h00000000);
                        expect_record(32'h006, 32'h008, 5'd8, 32'h00000003);
                        expect_record(32'h008, 32'h00a, 5'd0, 32'h00000000);
                        expect_record(32'h00a, 32'h00e, 5'd0, 32'h00000000);
                        expect_record(32'h00e, 32'h010, 5'd8, 32'h00000007);
                        expect_record(32'h010, 32'h014, 5'd0, 32'h00000000);
                        expect_record(32'h014, 32'h016, 5'd0, 32'h00000000);
                        expect_record(32'h016, 32'h01a, 5'd0, 32'h00000000);
                        expect_record(32'h01a, 32'h01c, 5'd8, 32'h0000000f);
                        expect_record(32'h01c, 32'h020, 5'd0, 32'h00000000);
                        expect_record(32'h020, 32'h024, 5'd0, 32'h00000000);
                        run_program(trial == 0 ? "C fence, fence.i and pending-wake WFI at PC = 2 mod 4" :
                            "C WFI woken from sleep at PC = 2 mod 4");
                        soft_irq = 0;
                        wake_on_sleep = 0;
                    end

                    // ECALL, a reserved 16-bit encoding, C.EBREAK and EBREAK; the
                    // handler reads mcause/mtval/mepc, then skips the trapping
                    // instruction by its length. Records are Spike's, except that
                    // Base reports MTVAL zero for a breakpoint.
                    clear_memory();
                    place32(32'h000, 32'h10000293); // addi t0,zero,256
                    place32(32'h004, 32'h30529073); // csrrw zero,mtvec,t0
                    place16(32'h008, 16'h0001); // c.addi zero,0
                    place32(32'h00a, 32'h00000073); // ecall
                    place16(32'h00e, 16'h4002); // c.lwsp zero,0(sp): reserved, rd = x0
                    place16(32'h010, 16'h9002); // c.ebreak
                    place16(32'h012, 16'h0001); // c.addi zero,0
                    place32(32'h014, 32'h00100073); // ebreak
                    place32(32'h018, 32'h30405073); // csrrwi zero,mie,0
                    place32(32'h01c, 32'h10500073); // wfi
                    place32(32'h100, 32'h34202573); // csrrs a0,mcause,zero
                    place32(32'h104, 32'h343025f3); // csrrs a1,mtval,zero
                    place32(32'h108, 32'h34102673); // csrrs a2,mepc,zero
                    place32(32'h10c, 32'h00065683); // lhu a3,0(a2)
                    place32(32'h110, 32'h0036f693); // andi a3,a3,3
                    place32(32'h114, 32'h00300713); // addi a4,zero,3
                    place32(32'h118, 32'h00260613); // addi a2,a2,2
                    place32(32'h11c, 32'h00e69463); // bne a3,a4,0x124
                    place32(32'h120, 32'h00260613); // addi a2,a2,2
                    place32(32'h124, 32'h34161073); // csrrw zero,mepc,a2
                    place32(32'h128, 32'h30200073); // mret
                    expect_record(32'h000, 32'h004, 5'd5, 32'h00000100);
                    expect_record(32'h004, 32'h008, 5'd0, 32'h00000000);
                    expect_record(32'h008, 32'h00a, 5'd0, 32'h00000000);
                    expect_record(32'h100, 32'h104, 5'd10, 32'h0000000b);
                    expect_record(32'h104, 32'h108, 5'd11, 32'h00000000);
                    expect_record(32'h108, 32'h10c, 5'd12, 32'h0000000a);
                    expect_record(32'h10c, 32'h110, 5'd13, 32'h00000073);
                    expect_record(32'h110, 32'h114, 5'd13, 32'h00000003);
                    expect_record(32'h114, 32'h118, 5'd14, 32'h00000003);
                    expect_record(32'h118, 32'h11c, 5'd12, 32'h0000000c);
                    expect_record(32'h11c, 32'h120, 5'd0, 32'h00000000);
                    expect_record(32'h120, 32'h124, 5'd12, 32'h0000000e);
                    expect_record(32'h124, 32'h128, 5'd0, 32'h00000000);
                    expect_record(32'h128, 32'h00e, 5'd0, 32'h00000000);
                    expect_record(32'h100, 32'h104, 5'd10, 32'h00000002);
                    expect_record(32'h104, 32'h108, 5'd11, 32'h00004002);
                    expect_record(32'h108, 32'h10c, 5'd12, 32'h0000000e);
                    expect_record(32'h10c, 32'h110, 5'd13, 32'h00004002);
                    expect_record(32'h110, 32'h114, 5'd13, 32'h00000002);
                    expect_record(32'h114, 32'h118, 5'd14, 32'h00000003);
                    expect_record(32'h118, 32'h11c, 5'd12, 32'h00000010);
                    expect_record(32'h11c, 32'h124, 5'd0, 32'h00000000);
                    expect_record(32'h124, 32'h128, 5'd0, 32'h00000000);
                    expect_record(32'h128, 32'h010, 5'd0, 32'h00000000);
                    expect_record(32'h100, 32'h104, 5'd10, 32'h00000003);
                    expect_record(32'h104, 32'h108, 5'd11, 32'h00000000); // Base: breakpoint mtval is zero
                    expect_record(32'h108, 32'h10c, 5'd12, 32'h00000010);
                    expect_record(32'h10c, 32'h110, 5'd13, 32'h00009002);
                    expect_record(32'h110, 32'h114, 5'd13, 32'h00000002);
                    expect_record(32'h114, 32'h118, 5'd14, 32'h00000003);
                    expect_record(32'h118, 32'h11c, 5'd12, 32'h00000012);
                    expect_record(32'h11c, 32'h124, 5'd0, 32'h00000000);
                    expect_record(32'h124, 32'h128, 5'd0, 32'h00000000);
                    expect_record(32'h128, 32'h012, 5'd0, 32'h00000000);
                    expect_record(32'h012, 32'h014, 5'd0, 32'h00000000);
                    expect_record(32'h100, 32'h104, 5'd10, 32'h00000003);
                    expect_record(32'h104, 32'h108, 5'd11, 32'h00000000); // Base: breakpoint mtval is zero
                    expect_record(32'h108, 32'h10c, 5'd12, 32'h00000014);
                    expect_record(32'h10c, 32'h110, 5'd13, 32'h00000073);
                    expect_record(32'h110, 32'h114, 5'd13, 32'h00000003);
                    expect_record(32'h114, 32'h118, 5'd14, 32'h00000003);
                    expect_record(32'h118, 32'h11c, 5'd12, 32'h00000016);
                    expect_record(32'h11c, 32'h120, 5'd0, 32'h00000000);
                    expect_record(32'h120, 32'h124, 5'd12, 32'h00000018);
                    expect_record(32'h124, 32'h128, 5'd0, 32'h00000000);
                    expect_record(32'h128, 32'h018, 5'd0, 32'h00000000);
                    expect_record(32'h018, 32'h01c, 5'd0, 32'h00000000);
                    expect_record(32'h01c, 32'h020, 5'd0, 32'h00000000);
                    run_program("C trap mepc, mtval and MRET to 2-byte-aligned PCs");

                    // Injected fetch faults on each word of a straddling
                    // instruction: 0x00a reached sequentially faults on its
                    // second word, 0x00c; 0x01a reached by c.j faults on its
                    // first word, 0x018. Records follow Spike's conventions.
                    clear_memory();
                    place32(32'h000, 32'h10000293); // addi t0,zero,256
                    place32(32'h004, 32'h30529073); // csrrw zero,mtvec,t0
                    place16(32'h008, 16'h0001); // c.addi zero,0
                    place32(32'h00a, 32'h00500413); // addi s0,zero,5
                    place32(32'h00e, 32'h00600493); // addi s1,zero,6
                    place16(32'h012, 16'ha021); // c.j 0x1a
                    place32(32'h014, 32'h00700693); // addi a3,zero,7
                    place16(32'h018, 16'h0001); // c.addi zero,0
                    place32(32'h01a, 32'h00800713); // addi a4,zero,8
                    place32(32'h01e, 32'h30405073); // csrrwi zero,mie,0
                    place32(32'h022, 32'h10500073); // wfi
                    place32(32'h100, 32'h34202573); // csrrs a0,mcause,zero
                    place32(32'h104, 32'h343025f3); // csrrs a1,mtval,zero
                    place32(32'h108, 32'h34102673); // csrrs a2,mepc,zero
                    place32(32'h10c, 32'h00460613); // addi a2,a2,4
                    place32(32'h110, 32'h34161073); // csrrw zero,mepc,a2
                    place32(32'h114, 32'h30200073); // mret
                    expect_record(32'h000, 32'h004, 5'd5, 32'h00000100);
                    expect_record(32'h004, 32'h008, 5'd0, 32'h00000000);
                    expect_record(32'h008, 32'h00a, 5'd0, 32'h00000000);
                    expect_record(32'h100, 32'h104, 5'd10, 32'h00000001); // mcause: instruction access fault
                    expect_record(32'h104, 32'h108, 5'd11, 32'h0000000c); // mtval: the faulting second word
                    expect_record(32'h108, 32'h10c, 5'd12, 32'h0000000a); // mepc: the instruction
                    expect_record(32'h10c, 32'h110, 5'd12, 32'h0000000e);
                    expect_record(32'h110, 32'h114, 5'd0, 32'h00000000);
                    expect_record(32'h114, 32'h00e, 5'd0, 32'h00000000);
                    expect_record(32'h00e, 32'h012, 5'd9, 32'h00000006);
                    expect_record(32'h012, 32'h01a, 5'd0, 32'h00000000);
                    expect_record(32'h100, 32'h104, 5'd10, 32'h00000001);
                    expect_record(32'h104, 32'h108, 5'd11, 32'h0000001a); // mtval: the instruction
                    expect_record(32'h108, 32'h10c, 5'd12, 32'h0000001a);
                    expect_record(32'h10c, 32'h110, 5'd12, 32'h0000001e);
                    expect_record(32'h110, 32'h114, 5'd0, 32'h00000000);
                    expect_record(32'h114, 32'h01e, 5'd0, 32'h00000000);
                    expect_record(32'h01e, 32'h022, 5'd0, 32'h00000000);
                    expect_record(32'h022, 32'h026, 5'd0, 32'h00000000);
                    fault_word = {32'h018, 32'h00c};
                    fault_armed = 2'b11;
                    fault_used = 2'b11;
                    run_program("C fetch faults on a straddling instruction's words");
                end
                else begin
                    // Without C, a 16-bit encoding is an illegal instruction.
                    clear_memory();
                    place32(32'h000, 32'h10000293); // addi t0,zero,256
                    place32(32'h004, 32'h30529073); // csrrw zero,mtvec,t0
                    place32(32'h008, 32'h00014501); // c.li a0,0 parcel; illegal without C
                    place32(32'h00c, 32'h30405073); // csrrwi zero,mie,0
                    place32(32'h010, 32'h10500073); // wfi
                    place32(32'h100, 32'h34202573); // csrrs a0,mcause,zero
                    place32(32'h104, 32'h343025f3); // csrrs a1,mtval,zero
                    place32(32'h108, 32'h34102673); // csrrs a2,mepc,zero
                    place32(32'h10c, 32'h00460613); // addi a2,a2,4
                    place32(32'h110, 32'h34161073); // csrrw zero,mepc,a2
                    place32(32'h114, 32'h30200073); // mret
                    expect_record(32'h000, 32'h004, 5'd5, 32'h00000100);
                    expect_record(32'h004, 32'h008, 5'd0, 32'h00000000);
                    // The word at 0x008 is illegal.
                    expect_record(32'h100, 32'h104, 5'd10, 32'h00000002); // mcause: illegal instruction
                    expect_record(32'h104, 32'h108, 5'd11, 32'h00004501); // mtval: the 16-bit encoding
                    expect_record(32'h108, 32'h10c, 5'd12, 32'h00000008);
                    expect_record(32'h10c, 32'h110, 5'd12, 32'h0000000c);
                    expect_record(32'h110, 32'h114, 5'd0, 32'h00000000);
                    expect_record(32'h114, 32'h00c, 5'd0, 32'h00000000);
                    expect_record(32'h00c, 32'h010, 5'd0, 32'h00000000);
                    expect_record(32'h010, 32'h014, 5'd0, 32'h00000000);
                    run_program("16-bit encoding illegal without C");
                end
                done = 1'b1;
            end

            initial begin
                #200000;
                if (!done) begin
                    $fatal(1, "compressed_execution timeout");
                end
            end
