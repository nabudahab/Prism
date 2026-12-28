`include "dcache_if.vh"
`include "dcache_uarch_pkg.vh"
`include "memory_map_pkg.vh"

package coherence_fixture_pkg;
    import riscv_pkg::*;
    import coherence_pkg::*;
    import dcache_uarch_pkg::*;

    typedef logic [8 * LINE_BYTES - 1:0] line_t;
    typedef logic [1:0] line_id_t;
    typedef logic [LINE_OFFSET_W-3:0] word_index_t;
    localparam int WORDS = LINE_BYTES / 4;
    typedef struct packed {
        logic access;
        logic clean;
        logic lock;
        logic store;
        line_id_t line;
        word_index_t word_index;
    } hart_choice_t;

    function automatic word_t address_of(input line_id_t id);
        return memory_map_pkg::RAM_BASE +
            ((word_t'(id[1]) | (word_t'(id[0]) << DIDX_W)) << LINE_OFFSET_W);
    endfunction

    function automatic line_id_t line_of(input word_t address);
        return line_id_t'({address[LINE_OFFSET_W], address[LINE_OFFSET_W + DIDX_W]});
    endfunction

    function automatic word_index_t word_of(input word_t address);
        return address[LINE_OFFSET_W-1:2];
    endfunction
endpackage

// The driver holds each access through completion and probes immediately
// before enabling it. A locked store holds lock and address until it drains.
module coherence_hart #(
    parameter int DATA_BITS = 2,
    parameter bit TWO_SETS = 0
) (
    input logic clk,
    input logic n_rst,
    input coherence_fixture_pkg::hart_choice_t choice,
    input logic [DATA_BITS-1:0] store_data,
    dcache_if.hart hart
);
    import riscv_pkg::*;
    import core_memory_pkg::*;
    import coherence_fixture_pkg::*;

    if (dcache_uarch_pkg::STORE_QUEUE_SIZE != 1) begin : check_queue_depth
        $error("The coherence reference tracks one queued store per cache");
    end

    typedef enum logic [2:0] {
        HART_IDLE, HART_LOCK, HART_ACCESS, HART_RELEASE, HART_CLEAN
    } hart_state_t;
    hart_state_t hart_state;
    word_t next_hart_address;
    word_t access_address;
    word_t access_data;
    logic access_write;
    logic access_locked;
    logic begin_access;
    logic begin_clean;

    assign next_hart_address = address_of({TWO_SETS && choice.line[1], choice.line[0]}) |
        (word_t'(choice.word_index) << 2);
    assign begin_clean = hart_state == HART_IDLE && choice.clean;
    assign begin_access = hart_state == HART_IDLE && choice.access && !begin_clean;
    assign hart.probe_accept = n_rst && ((begin_access && !choice.lock) ||
        (hart_state == HART_LOCK && !hart.lock_wait));
    assign hart.probe_address = hart_state == HART_LOCK ? access_address : next_hart_address;
    assign hart.probe_size = ACCESS_WORD;
    assign hart.address = access_address;
    assign hart.write_data = access_data;
    assign hart.size = ACCESS_WORD;
    assign hart.read_enable = n_rst && hart_state == HART_ACCESS && !access_write;
    assign hart.write_enable = n_rst && hart_state == HART_ACCESS && access_write;
    assign hart.lock = n_rst && access_locked;
    assign hart.clean = n_rst && hart_state == HART_CLEAN;
    assign hart.halt = 0;
    assign hart.defer_ready = 0;
    assign hart.access_id = 0;
    assign hart.next_enable = 0;
    assign hart.next_write = 0;
    assign hart.next_address = '0;
    assign hart.next_size = ACCESS_WORD;
    assign hart.next_write_data = '0;

    always_ff @(posedge clk) begin
        if (!n_rst) begin
            hart_state <= HART_IDLE;
            access_locked <= 0;
        end
        else begin
            case (hart_state)
                HART_IDLE: begin
                    if (begin_clean) begin
                        hart_state <= HART_CLEAN;
                    end
                    else if (begin_access) begin
                        hart_state <= choice.lock ? HART_LOCK : HART_ACCESS;
                        access_locked <= choice.lock;
                        access_address <= next_hart_address;
                        access_write <= choice.lock || choice.store;
                        access_data <= word_t'(store_data);
                    end
                end

                HART_LOCK: begin
                    if (!hart.lock_wait) begin
                        hart_state <= HART_ACCESS;
                    end
                end

                HART_ACCESS: begin
                    if (hart.hit || hart.access_fault) begin
                        hart_state <= access_locked ? HART_RELEASE : HART_IDLE;
                    end
                end

                HART_RELEASE: begin
                    if (hart.lock_wait) begin
                        access_locked <= 0;
                        hart_state <= HART_IDLE;
                    end
                end

                HART_CLEAN: begin
                    if (hart.clean_done) begin
                        hart_state <= HART_IDLE;
                    end
                end

                default: begin
                end
            endcase
        end
    end

endmodule
