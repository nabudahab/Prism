`ifndef SYSTEM_UNIT_SV
`define SYSTEM_UNIT_SV
`include "riscv_pkg.vh"
`include "core_uarch_pkg.vh"
`include "pipeline_pkg.vh"
`include "trap_causes_pkg.vh"
`include "csr_file.sv"

// Privileged side of Minor: the machine CSRs (csr_file), trap entry, MRET,
// interrupt selection, WFI, FENCE and FENCE.I, on clk with asynchronous
// active-low n_rst. HART_ID is mhartid.
//
// request is the first current-stream system micro-op of execute's commit
// window. response answers it whether or not request.valid is high: it is
// combinational from the request's kind, CSR address, csr_legal and
// instruction, retired_before (CSR read value only) and registers, never from
// request.valid or request.operand, so execute can decide its commit loop
// from the answer in the cycle it asks. request.valid commits the request:
// execute raises it only in a cycle in which that micro-op commits if
// response.done is high, and holds the request stable until done. A CSR write,
// the MRET status update and the start of the terminal stop follow
// request.valid and happen on the rising edge that ends the done cycle,
// exactly once. A fence starts its sequence on the edge that ends its first
// request cycle, leaving IDLE; its done cycle is the sequence's last, RELEASE.
//   CSR, ECALL, EBREAK, MRET, WFI: done in the request cycle.
//   FENCE: hold_memory rises in the cycle after the request. From the
//     following cycle, once memory_drained is high, the D-cache is cleaned
//     (dcache_if clean/clean_done), so committed stores reach memory for
//     non-coherent readers; done comes in the cycle after clean_done, in
//     which clean is low.
//   FENCE.I: as FENCE, with hold_fetch too; the clean waits for fetch_idle
//     as well and is followed by an I-cache invalidation (icache_if
//     invalidate/invalidate_done) before the release cycle with done.
// hold_fetch, hold_memory, dcache_clean, icache_invalidate and dcache_halt
// come from registers, so the front end and the memory unit may start a
// line request or an access in the request cycle itself. The sequence
// trusts fetch_idle and memory_drained only after the holds have been high
// for a cycle, so such a start is seen in progress and waited for.
// retired_before is the number of instructions that retire in the request
// cycle ahead of the request; a minstret read, and the value a minstret
// write starts from, include them.
//
// trap.valid enters a trap on the rising edge that ends its cycle (mepc,
// mcause, mtval, mstatus). trap_target is mtvec (direct mode); it and the
// interrupt outputs come from registers. interrupt_pending means mstatus.MIE
// is set and an enabled interrupt is pending; it is low while a fence
// sequence or the terminal stop runs, so started maintenance always finishes.
// wake_pending ignores mstatus.MIE: an enabled pending interrupt ends a WFI
// sleep whether or not it is taken.
// retire_count is the number of instructions that retire this cycle,
// including no-cost micro-ops and excluding trap entries.
//
// With the +FINISH_ON_WFI plusarg (simulation only), a WFI committed with
// mie == 0 is the terminal stop: the response carries halt, fetch and memory
// are held from the next cycle, and dcache_halt rises once memory_drained,
// trusted from the cycle after that, and stays high until reset.
module system_unit #(
    parameter logic [31:0] HART_ID = 32'd0
) (
    input  logic clk,
    input  logic n_rst,

    input  pipeline_pkg::system_request_t request,
    input  logic [$clog2(core_uarch_pkg::COMMIT_LIMIT+1)-1:0] retired_before,
    output pipeline_pkg::system_response_t response,
    input  pipeline_pkg::trap_request_t trap,
    output riscv_pkg::word_t trap_target,
    output logic interrupt_pending,
    output logic [7:0] interrupt_cause, // mcause[7:0] of the interrupt to take
    output logic wake_pending,
    input  logic [$clog2(core_uarch_pkg::COMMIT_LIMIT+1)-1:0] retire_count,

    output logic hold_fetch, // the front end starts no new line request
    input  logic fetch_idle, // no line request outstanding
    output logic hold_memory, // the memory unit starts no new access; committed stores keep draining
    input  logic memory_drained, // store buffer empty and no D-cache access in progress

    // Synchronous, level-sensitive machine interrupt sources.
    input  logic soft_irq,
    input  logic timer_irq,
    input  logic external_irq,

    output logic icache_invalidate,
    input  logic icache_invalidate_done,
    output logic dcache_clean,
    input  logic dcache_clean_done,
    output logic dcache_halt,
    input  logic writeback_failed,
    input  riscv_pkg::word_t writeback_failed_line
);
    import riscv_pkg::*;
    import core_uarch_pkg::*;
    import pipeline_pkg::*;

    // FENCE and FENCE.I sequence. HOLD is the first cycle with the holds
    // high, in which fetch_idle and memory_drained may still miss a start of
    // the request cycle. DRAIN waits for the memory unit (and for FENCE.I the
    // front end) to go quiet; CLEAN and INVALIDATE (FENCE.I only)
    // hold one maintenance request each until its acknowledgement; RELEASE
    // has both requests low and completes the fence.
    typedef enum logic [2:0] {
        FENCE_IDLE,
        FENCE_HOLD,
        FENCE_DRAIN,
        FENCE_CLEAN,
        FENCE_INVALIDATE,
        FENCE_RELEASE
    } fence_state_t;

    fence_state_t fence_state;
    logic sequence_fence_i; // the running sequence belongs to a FENCE.I
    // The fence that owns the sequence stopped being the request after its
    // maintenance started. RELEASE then completes no fence: the clean may
    // have missed stores older than a later one.
    logic fence_abandoned;
    logic halting; // the terminal WFI committed; set until reset
    logic halt_trusted; // halting has held memory for a cycle; memory_drained is reliable
    logic finish_on_wfi;

    word_t csr_read_value;
    word_t mtvec;
    word_t mepc;
    word_t mie;
    logic global_interrupt_enable;
    word_t enabled_pending;
    logic csr_wake_pending;
    logic csr_irq_ready;

    logic csr_request;
    logic csr_write;
    logic mret;
    logic wfi_request;
    logic fence_request;
    logic fence_i_request;
    logic terminal_wfi;
    logic fence_quiet; // the sequence's units are idle for maintenance
    logic sequence_kind; // the request has the kind of the fence that owns the running sequence
    logic sequence_request; // the fence that owns the running sequence is the request

`ifndef SYNTHESIS
    // Program harnesses pass +FINISH_ON_WFI; hardware builds never stop.
    initial begin
        finish_on_wfi = $test$plusargs("FINISH_ON_WFI");
    end
`else
    assign finish_on_wfi = 1'b0;
`endif

    assign csr_request = request.valid && request.kind == KIND_CSR;
    assign mret = request.valid && request.kind == KIND_MRET;
    assign wfi_request = request.valid && request.kind == KIND_WFI;
    assign fence_request = request.valid && request.kind == KIND_FENCE;
    assign fence_i_request = request.valid && request.kind == KIND_FENCE_I;

    assign csr_write = csr_request && request.csr_legal && request.csr_write;
    assign terminal_wfi = finish_on_wfi && mie == '0;
    assign fence_quiet = memory_drained && (fetch_idle || !sequence_fence_i);
    assign sequence_kind = request.kind == (sequence_fence_i ? KIND_FENCE_I : KIND_FENCE);
    assign sequence_request = request.valid && sequence_kind;

    csr_file #(
        .HART_ID(HART_ID)
    ) csrs (
        .clk(clk),
        .n_rst(n_rst),
        .read_address(request.csr_address),
        .read_retired_before(retired_before),
        .read_value(csr_read_value),
        .write_enable(csr_write),
        .write_address(request.csr_address),
        .write_op(request.csr_op),
        .write_operand(request.operand),
        .trap_enter(trap.valid),
        .trap_pc(trap.pc),
        .trap_cause({trap.interrupt, 23'b0, trap.cause}),
        .trap_value(trap.tval),
        .mret(mret),
        .retire_count(retire_count),
        .soft_irq(soft_irq),
        .timer_irq(timer_irq),
        .external_irq(external_irq),
        .writeback_failed(writeback_failed),
        .writeback_failed_line(writeback_failed_line),
        .mtvec(mtvec),
        .mepc(mepc),
        .mie(mie),
        .global_interrupt_enable(global_interrupt_enable),
        .enabled_pending(enabled_pending),
        .wake_pending_out(csr_wake_pending),
        .irq_ready_out(csr_irq_ready)
    );

    assign trap_target = mtvec;
    assign wake_pending = csr_wake_pending;
    assign interrupt_pending = csr_irq_ready &&
        fence_state == FENCE_IDLE && !halting;

    // Priority: write-back error, external, software, timer.
    always_comb begin
        if (enabled_pending[MIP_WBEIP_BIT]) begin
            interrupt_cause = trap_causes_pkg::IRQ_WRITEBACK_ERROR[7:0];
        end
        else if (enabled_pending[MIP_MEIP_BIT]) begin
            interrupt_cause = trap_causes_pkg::IRQ_EXTERNAL[7:0];
        end
        else if (enabled_pending[MIP_MSIP_BIT]) begin
            interrupt_cause = trap_causes_pkg::IRQ_SOFTWARE[7:0];
        end
        else begin
            interrupt_cause = trap_causes_pkg::IRQ_TIMER[7:0];
        end
    end

    always_comb begin
        response = '0;
        case (request.kind)
            // An illegal access traps with the encoding as mtval and writes
            // nothing.
            KIND_CSR: begin
                response.done = 1'b1;
                response.value = csr_read_value;
                if (!request.csr_legal) begin
                    response.exception = 1'b1;
                    response.cause = trap_causes_pkg::ILLEGAL_INSTRUCTION[7:0];
                    response.tval = request.instruction;
                end
            end

            KIND_ECALL: begin
                response.done = 1'b1;
                response.exception = 1'b1;
                response.cause = trap_causes_pkg::ENVIRONMENT_CALL[7:0];
            end

            KIND_EBREAK: begin
                response.done = 1'b1;
                response.exception = 1'b1;
                response.cause = trap_causes_pkg::BREAKPOINT[7:0];
            end

            KIND_MRET: begin
                response.done = 1'b1;
                response.redirect = 1'b1;
                response.target = mepc;
            end

            // A WFI with an enabled interrupt already pending completes
            // without sleeping.
            KIND_WFI: begin
                response.done = 1'b1;
                response.halt = terminal_wfi;
                response.suspend = !terminal_wfi && !wake_pending;
            end

            // A sequence reaches RELEASE only while the fence that started it
            // has been the request on every cycle (fence_abandoned records a
            // departure after the maintenance started).
            KIND_FENCE, KIND_FENCE_I: begin
                response.done = fence_state == FENCE_RELEASE && sequence_kind && !fence_abandoned;
            end

            default: begin
            end
        endcase
    end

`ifndef SYNTHESIS
    // Only a read may name a read-only address (bits [11:10] = 2'b11).
    logic csr_access_legal;

    assign csr_access_legal = csr_implemented(request.csr_address) &&
        !(request.csr_write && request.csr_address[11:10] == 2'b11);

    always @(posedge clk or negedge n_rst) begin
        if (n_rst && csr_request && request.csr_legal != csr_access_legal) begin
            $fatal(1, "system_unit: csr_legal is %0d for CSR %03x with csr_write %0d", request.csr_legal,
                request.csr_address, request.csr_write);
        end
    end
`endif

    assign dcache_clean = fence_state == FENCE_CLEAN;
    assign icache_invalidate = fence_state == FENCE_INVALIDATE;
    assign hold_fetch = (fence_state != FENCE_IDLE && sequence_fence_i) || halting;
    assign hold_memory = fence_state != FENCE_IDLE || halting;

    always_ff @(posedge clk or negedge n_rst) begin : fence_sequence
        if (!n_rst) begin
            fence_state <= FENCE_IDLE;
            sequence_fence_i <= 1'b0;
            fence_abandoned <= 1'b0;
        end
        else begin
            case (fence_state)
                FENCE_IDLE: begin
                    fence_abandoned <= 1'b0;
                    sequence_fence_i <= fence_i_request;
                    if (fence_request || fence_i_request) begin
                        fence_state <= FENCE_HOLD;
                    end
                end

                // In HOLD and DRAIN nothing has started, so a departed
                // request (an interrupt taken in the request cycle) ends the
                // sequence.
                FENCE_HOLD: begin
                    fence_state <= sequence_request ? FENCE_DRAIN : FENCE_IDLE;
                end

                FENCE_DRAIN: begin
                    if (!sequence_request) begin
                        fence_state <= FENCE_IDLE;
                    end
                    else if (fence_quiet) begin
                        fence_state <= FENCE_CLEAN;
                    end
                end

                FENCE_CLEAN: begin
                    if (!sequence_request) begin
                        fence_abandoned <= 1'b1;
                    end
                    if (dcache_clean_done) begin
                        fence_state <= sequence_fence_i ? FENCE_INVALIDATE : FENCE_RELEASE;
                    end
                end

                FENCE_INVALIDATE: begin
                    if (!sequence_request) begin
                        fence_abandoned <= 1'b1;
                    end
                    if (icache_invalidate_done) begin
                        fence_state <= FENCE_RELEASE;
                    end
                end

                FENCE_RELEASE: begin
                    fence_state <= FENCE_IDLE;
                end

                default: begin
                    fence_state <= FENCE_IDLE;
                end
            endcase
        end
    end

    // The terminal record publishes before the scan; committed stores reach
    // the cache first, because the scan covers only stores the cache holds.
    always_ff @(posedge clk or negedge n_rst) begin : terminal_stop
        if (!n_rst) begin
            halting <= 1'b0;
            halt_trusted <= 1'b0;
            dcache_halt <= 1'b0;
        end
        else begin
            if (wfi_request && terminal_wfi) begin
                halting <= 1'b1;
            end
            halt_trusted <= halting;
            if (halt_trusted && memory_drained) begin
                dcache_halt <= 1'b1;
            end
        end
    end
endmodule
`endif // SYSTEM_UNIT_SV
