// random case of lsq_tb: at least RANDOM_COMMITS committed micro-ops drawn from ALU
// micro-ops, mispredicted branches, loads and stores of every size and
// alignment (RAM words shared enough to forward and overlap partly, the
// faulting line, device registers, uninstalled RAM, misaligned addresses)
// and fences that hold, drain and clean the cache. One RAM access in five
// waits up to six cycles. The case then drains, compares memory, and ends
// with the terminal halt. With two transfers entries or more, commits go on, up
// to RANDOM_COMMITS_MOST, until two squashed accesses have left together and an
// access was pushed ahead of a squashed one's discard, and the case fails if
// either never happens. It also fails if no access was answered at once in a
// cycle that dropped squashed accesses. With DEFERS it also fails unless two
// accesses were deferred at once, a completion shared its edge with a hit and,
// when an access can wait behind the port, next_* gave both kinds of answer.
// Included by lsq_tb_fixture (lsq_tb.sv) with CASE="random".
// Run: make sim source/core_tiles/minor/core.toml BENCH=lsq_tb
localparam int RANDOM_COMMITS = 4000;
localparam int RANDOM_COMMITS_MOST = 16000;

function automatic op_t random_op();
    int pick;
    int region;
    int depends;
    op_kind_t kind;
    access_size_t size;
    word_t address;
    pick = $urandom_range(99);
    if (pick < 22) begin
        kind = OP_ALU;
    end
    else if (pick < 26) begin
        kind = OP_BRANCH;
    end
    else if (pick < 60) begin
        kind = OP_LOAD;
    end
    else if (pick < 99) begin
        kind = OP_STORE;
    end
    else begin
        kind = OP_FENCE;
    end

    case ($urandom_range(2))
        0: begin
            size = ACCESS_BYTE;
        end

        1: begin
            size = ACCESS_HALF;
        end

        default: begin
            size = ACCESS_WORD;
        end
    endcase

    region = $urandom_range(99);
    if (region < 78 || (region < 84 && kind == OP_STORE)) begin
        address = RAM + word_t'(4 * $urandom_range(RAM_WINDOW / 4 - 1));
    end
    else if (region < 84) begin
        address = FAULT_LINE + word_t'(4 * $urandom_range(3));
    end
    else if (region < 94) begin
        address = DEVICE + word_t'(4 * $urandom_range(3));
    end
    else if (region < 96 && HAS_ABSENT) begin
        address = ABSENT;
    end
    else begin
        address = RAM + word_t'(4 * $urandom_range(RAM_WINDOW / 4 - 1) + 1 + $urandom_range(2));
    end

    if (region < 96) begin
        if (size == ACCESS_BYTE) begin
            address = address + word_t'($urandom_range(3));
        end
        else if (size == ACCESS_HALF) begin
            address = address + word_t'(2 * $urandom_range(1));
        end
    end

    case ($urandom_range(9))
        0, 1, 2, 3: begin
            depends = -1;
        end

        4, 5, 6: begin
            depends = 1;
        end

        default: begin
            depends = 2;
        end
    endcase
    return make_op(kind, -1, address, size, 1'($urandom), 32'($urandom), 1 + $urandom_range(3), depends);
endfunction

initial begin : run_case
    int start;
    int seen;
    int seen_at;

    start_case(400000);
    miss_percent = 20;
    miss_delay = 6;
    start = committed_ops;
    seen = committed_ops;
    seen_at = cycle;
    while (committed_ops < start + RANDOM_COMMITS || ((bulk_drops == 0 || pushes_between == 0) && TRANSFERS > 1 &&
            committed_ops < start + RANDOM_COMMITS_MOST)) begin
        // Issue takes at most one micro-op per cycle, so one waiting
        // micro-op keeps it supplied.
        if (pending_ops.size() == 0) begin
            pending_ops.push_back(random_op());
        end
        @(posedge clk);
        if (committed_ops != seen) begin
            seen = committed_ops;
            seen_at = cycle;
        end
        check(cycle - seen_at < 3000, $sformatf("no commit since %0d: %s", seen_at, queue_state()));
    end
    run_to_drain();
    check_memory();

    hold_request = 1'b1;
    while (!(hold && drained)) begin
        @(posedge clk);
    end
    halt_request = 1'b1;
    while (!flushed) begin
        @(posedge clk);
    end
    if (DEFERS) begin
        check(deferred_pairs != 0 && shared_edges != 0 && next_hits != 0 && next_deferrals != 0,
            $sformatf("not reached: deferred pairs %0d, shared edges %0d, next hits %0d, next deferrals %0d",
            deferred_pairs, shared_edges, next_hits, next_deferrals));
    end
    check(bulk_drops != 0 || TRANSFERS == 1, "two squashed accesses never left together");
    check(immediate_drops != 0, "no access answered at once beside dropped squashed accesses");
    check(pushes_between != 0 || TRANSFERS == 1, "no access was pushed ahead of a squashed one's discard");
    $display("lsq_tb trial %0d random: %0d drops of two, %0d immediate answers beside a drop, %0d pushes ahead of a discard",
        TRIAL, bulk_drops, immediate_drops, pushes_between);
    end_case();
end
