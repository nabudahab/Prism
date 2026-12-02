`ifndef DCACHE_QUEUE_CHECK_VH
`define DCACHE_QUEUE_CHECK_VH
// Compare EX-captured queue matches with the held MEM access. The checker
// reads the private queue directly so it is independent of its probe registers.
`define DCACHE_QUEUE_CHECK(DUT, REQUEST, DEPTH, CLK, RESET) \
    if (DEPTH > 0) begin : queue_reference \
        function automatic riscv_pkg::word_t enabled_bytes( \
            input core_memory_pkg::access_size_t size, \
            input logic [1:0] offset \
        ); \
            case (size) \
                core_memory_pkg::ACCESS_BYTE: begin \
                    return 32'hff << (8 * offset); \
                end \
 \
                core_memory_pkg::ACCESS_HALF: begin \
                    return 32'hffff << (8 * offset); \
                end \
 \
                default: begin \
                    return '1; \
                end \
            endcase \
        endfunction \
        logic expected_overlap; \
        logic expected_covered; \
        always_comb begin \
            riscv_pkg::word_t access_bytes; \
            riscv_pkg::word_t entry_bytes; \
            access_bytes = enabled_bytes(REQUEST.size, REQUEST.address[1:0]); \
            expected_overlap = 1'b0; \
            expected_covered = 1'b0; \
            for (int slot = 0; slot < DEPTH; slot++) begin \
                entry_bytes = enabled_bytes(DUT.queue.pending_stores.entries[slot].size, \
                    DUT.queue.pending_stores.entries[slot].address[1:0]); \
                if (DUT.queue.pending_stores.valid[slot] && \
                        DUT.queue.pending_stores.entries[slot].address[31:2] == REQUEST.address[31:2] && \
                        |(entry_bytes & access_bytes)) begin \
                    expected_overlap = 1'b1; \
                    expected_covered = (access_bytes & ~entry_bytes) == '0; \
                end \
            end \
        end \
        always @(posedge CLK) begin \
            if (RESET && DUT.active && !DUT.uncached) begin \
                assert (DUT.queue_overlap == expected_overlap && \
                    (!expected_overlap || DUT.queue_covered == expected_covered)) \
                else begin \
                    $fatal(1, "Queue probe at %08x got=%b/%b expected=%b/%b read/write=%b%b push/pop=%b%b capture=%b", \
                        REQUEST.address, DUT.queue_overlap, DUT.queue_covered, expected_overlap, expected_covered, \
                        REQUEST.read_enable, REQUEST.write_enable, DUT.queue_push, DUT.queue_pop, REQUEST.probe_accept); \
                end \
            end \
        end \
    end
`endif
