// access_wait case of execute_tb: a store whose data and base registers have
// different writers in flight enters the memory unit only behind the younger
// one, the base writer.
//
// Program: lead ADDIs, addi x3, lw x1, div x2, fences FENCEs, mul x7 (the store
// data), two ADDIs, addi x5 (the base) and sw x7, 0(x5); without M an ADD takes
// the place of the DIV and of the MUL. The D-cache outlasts the issue of the
// FENCEs, which fill the in-flight queue behind the load: with room = 0 it is
// full behind the two ADDIs, so the base writer and the store issue as the load
// and the DIV retire; with room = 1 the base writer takes the last entry and
// the store issues as they retire.
// The FENCEs leave one by one, with everything behind them done. The two ADDIs
// between the writers then use up the commits of at least one cycle, so the
// data writer leaves a cycle or more before the base writer, and a store that
// waits for anything older than the base writer enters the memory unit then.
// Checked in every run: the store's request comes no earlier than the commit of
// either writer, and the commit records. With MEM_SRC_LAT >= INT_OP_LAT, two
// integer units and both limits 2 the base writer and the store must issue
// together into the full queue for either tag parity.
// Run: make sim source/core_tiles/minor/core.toml BENCH=execute_tb
localparam word_t STORE_ADDRESS = 32'd64;

task automatic run_access_wait();
    uop_t ops [$];
    string name;
    int data_index; // of the data writer; two ADDIs, the base writer and the store follow
    int together [2]; // runs that issued the base writer and the store together into a full queue, by the store's tag parity

    together = '{default: 0};
    for (int lead = 0; lead < 2; lead++) begin
        for (int room = 0; room < 2; room++) begin // free entries behind the two ADDIs
            ops = {};
            for (int i = 0; i < lead; i++) begin
                ops.push_back(alu_ri(ALU_ADD, 10 + i, 0, word_t'(i)));
            end
            ops.push_back(alu_ri(ALU_ADD, 3, 0, 32'h35));
            ops.push_back(load(ACCESS_WORD, 1'b0, 1, 0, 32'd16));
            ops.push_back(M_EXTENSION ? divide(DIV_UNSIGNED, 2, 3, 3) : alu_rr(ALU_ADD, 2, 3, 3));
            for (int i = 0; i < INFLIGHT_DEPTH - 5 - room; i++) begin
                ops.push_back(no_cost(KIND_FENCE));
            end
            data_index = ops.size();
            ops.push_back(M_EXTENSION ? multiply(MUL_LOW, 7, 3, 3) : alu_rr(ALU_ADD, 7, 3, 3));
            ops.push_back(alu_ri(ALU_ADD, 8, 3, 32'd1));
            ops.push_back(alu_ri(ALU_ADD, 9, 3, 32'd2));
            ops.push_back(alu_ri(ALU_ADD, 5, 0, STORE_ADDRESS));
            ops.push_back(store(ACCESS_WORD, 7, 5, 32'd0));

            clear_program();
            foreach (ops[i]) begin
                place(pc_at(i), ops[i]);
            end
            mem_latency = INFLIGHT_DEPTH + 35;
            // The base writer and the store arrive as one group, before the load returns.
            arrive_at[pc_at(data_index + 3)] = mem_latency / 2;
            start_program();
            name = $sformatf("access wait %0d.%0d", lead, room);
            run_until(pc_at(ops.size()), name);
            expect_request_after({name, " data"}, STORE_ADDRESS, pc_at(data_index));
            expect_request_after({name, " base"}, STORE_ADDRESS, pc_at(data_index + 3));
            if (issue_cycle[pc_at(data_index + 4)] == issue_cycle[pc_at(data_index + 3)] &&
                    issue_count[pc_at(data_index + 4)] == INFLIGHT_DEPTH) begin
                together[issue_tag[pc_at(data_index + 4)][0]]++;
            end
        end
    end
    for (int parity = 0; parity < 2; parity++) begin
        expect_coverage($sformatf("access wait, base writer and store issued together into a full queue, parity %0d",
            parity), together[parity], MEM_SRC_LAT >= INT_OP_LAT && INT_UNITS > 1 && ISSUE_LIMIT == 2 && COMMIT_LIMIT == 2,
            "MEM_SRC_LAT at least INT_OP_LAT, two integer units, and ISSUE_LIMIT and COMMIT_LIMIT 2");
    end
endtask
