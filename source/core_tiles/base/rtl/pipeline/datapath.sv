`include "riscv_pkg.vh"
`include "core_uarch_pkg.vh"
`include "datapath_packets_pkg.vh"
`include "alu_if.vh"
`include "branch_pred_if.vh"
`include "control_if.vh"
`include "branch_control_if.vh"
`include "datapath_report_pkg.vh"
`include "dcache_if.vh"
`include "coherence_pkg.vh"
`include "memory_map_pkg.vh"
`include "forward_if.vh"
`include "hazard_if.vh"
`include "icache_if.vh"
`include "multiplier_if.vh"
`include "divider_if.vh"
`include "register_file_if.vh"
`include "trap_causes_pkg.vh"
`include "csr_file_if.vh"

// Pipeline units use the component include paths.
`include "imm_gen.sv"
`include "register_file.sv"
`include "csr_file.sv"
`include "alu.sv"
`include "multiplier.sv"
`include "divider.sv"
`include "amo_alu.sv"
`include "reservation_set.sv"
`include "control.sv"
`include "compressed_control.sv"
`include "forwarding.sv"
`include "hazard.sv"
`include "branch_pred.sv"
`include "pipeline_register.sv"
`include "datapath_reporter.sv"

// Single-issue IF/ID/EX/MEM/WB pipeline with private cache ports (icache_if.vh,
// dcache_if.vh). Pipeline, GPR and CSR state updates use rising clk.
// Asynchronous active-low n_rst clears occupancy and selects PC_INIT;
// HART_ID supplies the read-only machine hart ID.
// core_uarch_pkg owns the ISA; EXTENSIONS must equal its derived mask. With C,
// PC_INIT must be even and IF delivers 16- and 32-bit instructions from the
// word-aligned I-cache lookup at pc (fetch alignment below).
// The divider (divider_if.vh) forms DIV_BITS quotient bits per cycle and skips
// leading zero groups; build_idex marks a divide that directly follows one with
// the same sources and signedness for reuse. EX/MEM owns the selected divide
// magnitude/sign; MEM applies sign correction from that packet.
// With A, MEM runs each SC and AMO under a D-cache line lock (dcache_if.vh):
// an AMO reads, then writes amo_alu's result (rs2 for AMOSWAP), and an SC
// writes only while its LR reservation holds. The atomic leaves MEM once its
// write has reached the line.
// A synchronous fault travels with its instruction to MEM and traps there, so
// every older instruction has left MEM first. An instruction with the SYSTEM
// opcode leaves ID only once EX, MEM and WB are empty, so a CSR instruction
// and MRET read committed CSR state.
module datapath #(
    parameter riscv_pkg::word_t PC_INIT = '0,
    parameter logic [31:0] HART_ID = 32'd0,
    parameter logic [25:0] EXTENSIONS = core_uarch_pkg::ISA_EXTENSIONS
) (
    input  logic clk,
    input  logic n_rst,
    icache_if.hart icache,
    dcache_if.hart dcache,

    // Synchronous, level-sensitive machine interrupt sources.
    input logic soft_irq,
    input logic timer_irq,
    input logic external_irq
);
    if (EXTENSIONS != core_uarch_pkg::ISA_EXTENSIONS) begin : inconsistent_uarch
        $error("EXTENSIONS is derived from core_uarch_pkg; edit that package instead");
    end
    if (!(core_uarch_pkg::AMO_ALU_CYCLES inside {0, 1})) begin : unsupported_amo_alu_cycles
        $error("AMO_ALU_CYCLES=%0d must be 0 or 1", core_uarch_pkg::AMO_ALU_CYCLES);
    end
    if (core_uarch_pkg::C_EXTENSION && PC_INIT[0]) begin : misaligned_reset_pc
        $error("PC_INIT=%0h must be 2-byte aligned with C", PC_INIT);
    end
    import riscv_pkg::*;
    import core_uarch_pkg::*;
    import datapath_packets_pkg::*;
    // Stage map (the *_r packet is the current occupant; *_n prepares its
    // successor), with the blocks and signals that own each stage in brackets:
    // IF: PC, I-cache lookup, 16-bit parcel alignment with C, prediction,
    //     source-use predecode -> IF/ID instruction, prediction, source-use
    //     flags and fetch fault; with C also register indices.
    //     [parcel_fetch, detect_fetch_exception, compressed_predecode,
    //     select_next_pc, build_ifid]
    // ID: decode of both instruction widths, RF/CSR snapshot, hazards, bypass
    //     grants, PC-relative target -> ID/EX. [compressed_decode,
    //     decode_csr_wait, build_idex]
    // EX: forwarded ALU results, CSR write value, branch resolution, alignment
    //     and atomic address faults and tag probe; selected divide
    //     magnitude/sign -> EX/MEM packet, product -> multiplier register.
    //     [detect_execute_exception, zmmul, divide, calculate_write,
    //     predictor_feedback, build_exmem]
    // MEM: held D-cache access, FENCE issue or FENCE.I maintenance, product half or EX/MEM
    //     packet divide sign correction, final WB mux -> MEM/WB; trap entry
    //     for the fault its packet carries or its access raises. With A, an
    //     AMO or SC holds its line lock across its accesses, amo_alu forms
    //     an AMO's write value and reservation_set holds LR's reservation set.
    //     [fence_maintenance, memory_fault_register, atomics, format_load,
    //     register_trap_request, build_memwb]
    // WB: GPR/CSR commit and one retirement event, including MRET.
    //     [select_wb_result, retire_fire, mret_accept]
    // Interrupts and WFI: interrupt_priority, irq_accept, wait_for_interrupt.
    // Payload loads and valid-bit actions are separate; invalid payload fields
    // are don't-care. Stall sources and the priority between same-edge stage
    // actions are above flow_for; PC priority is above select_pc_load.
    localparam word_t NOP_INSTR = 32'h00000013;
    pipeline_packet_t exmem_r;
    logic atomic_hold; // A locked atomic keeps MEM without an enabled access.
    logic atomic_locked; // MEM's atomic needs the line lock.

    word_t pc;
    word_t next_pc; // Branch recovery or predicted/sequential fetch candidate; pc_ffs owns priority.
    word_t branch_target_ex;
    execute_result_t execute_result;
    operand_values_t resolved_operands; // Current EX operands after the registered bypass selections.
    register_indices_t decoded_registers;
    register_indices_t read_registers;
    register_write_t wb_write;
    word_t writeback_data;
    bypass_source_t mem_bypass; // EX/MEM architectural result available to the current EX consumer.
    bypass_source_t wb_bypass; // MEM/WB architectural result available before that producer drains.
    csr_write_t wb_csr_source; // MEM/WB CSR write qualified for this commit edge.
    logic data_request_active;
    logic front_end_squash; // An EX redirect or FENCE.I restart discards younger fetch/decode.
    logic front_end_stop; // FENCE.I, MRET or simulation completion blocks younger fetch/decode.
    logic wfi_in_ex;
    logic wfi_in_mem;
    logic wfi_start; // WFI is consumed from MEM; save its sequential successor as the resume PC.
    logic wfi_sleeping; // Set after surviving WFI consumption; cleared by wake or trap/return.
    logic wfi_hold; // WFI in EX/MEM or sleeping holds fetch and discards younger decode work.
    logic wfi_wake;
    logic fence_i_in_ex;
    logic fence_in_mem;
    logic fence_i_in_mem;
    logic fence_resume; // FENCE.I consumes its MEM slot and refetches its successor.
    logic fence_pending; // Maintenance outlives an ordinary FENCE's MEM packet.
    logic fence_hold_ex; // A younger access or fence waits in EX.
    logic early_access; // One RAM access may take the port before the clean starts.
    (* max_fanout = 64 *) logic mem_fire; // Current MEM occupant is consumed; gates WB capture and terminal/fence/WFI effects.
    logic mem_fire_without_data; // mem_fire for an occupant without a data access, such as a fence or WFI.
    logic mem_stall; // MEM waits for a data access, atomic lock or FENCE.I.
    exception_t fetch_fault; // The lookup at pc faults; its packet carries the fault to MEM.
    exception_t execute_fault; // EX's fault for MEM: its packet's, an alignment fault or an atomic address fault.
    exception_t memory_fault; // The MEM occupant's data access completed with access_fault.
    exception_t exmem_exception; // EX/MEM packet exception, including memory_fault.
    logic memory_trap; // MEM's occupant carries a fault and waits for trap entry.
    typedef enum logic [2:0] {
        FENCE_IDLE, FENCE_ACCESS, FENCE_CLEAN, FENCE_INVALIDATE, FENCE_RELEASE, FENCE_DONE
    } fence_state_t;
    fence_state_t fence_state;
    word_t imm_id;

    // One instruction packet per pipeline boundary.
    // All branches resolve in EX and the single memory instruction owns the port.
    pipeline_packet_t ifid_r;
    pipeline_packet_t ifid_n;
    pipeline_packet_t idex_r;
    pipeline_packet_t idex_payload;
    logic idex_occupied;
    pipeline_packet_t idex_n;
    pipeline_packet_t exmem_n;
    pipeline_packet_t memwb_r;
    pipeline_packet_t memwb_n;

    instruction_t idinstruction; // NOP-substituted decode view used to form register indices.

    logic branch_mispredict; // Resolved EX instruction needs recovery when it advances.
    logic branch_alignment_fault; // EX's taken target is misaligned; never set with C.

    // Payload readiness/loads and architectural consumption are distinct.
    // max_fanout replicates the final gate of each wide capture enable per
    // register group; the enables select on dcache.hit below the flow cases.
    (* max_fanout = 64 *) logic ifid_payload_en; // Early payload capture; ifid_action separately decides occupancy.
    (* max_fanout = 64 *) logic pc_timing_en;
    logic ifid_en; // Fetch is accepted into occupied IF/ID and may advance the fetch PC.
    (* max_fanout = 64 *) logic idex_en; // EX can accept a decode replacement; independent of decode validity.
    (* max_fanout = 64 *) logic exmem_en; // MEM can accept the next EX payload, including an invalid bubble.
    logic memwb_en; // A surviving MEM packet transfers to WB exactly once.
    logic data_complete;
    logic wb_fresh; // MEM/WB loaded at the preceding rising edge; qualifies commit once.
    logic retire_fire; // One surviving WB occupant commits at the closing rising edge.
    logic decode_csr_wait; // A SYSTEM instruction waits for older work, or ID waits for an interrupt-control write.
    logic fetch_ready; // I-cache produces a hit or a retained fault response.
    logic ex_ready; // MEM capacity plus interrupt, fence and divide permission.
    logic mem_ready; // MEM slot is empty or its current packet is consumed on this edge.
    logic decode_advance; // Decode packet leaves IF/ID; hazard logic may insert a bubble in ID/EX.
    logic ex_fire; // Current EX occupant is consumed; gates predictor update and branch redirect.
    logic redirect_ex;
    logic trap_request_valid; // Stable until the shared CSR-entry and redirect edge.
    logic mret_in_ex;
    logic mret_in_mem;
    logic mret_in_wb;
    logic mret_hold; // A return drains through WB while younger work is discarded.
    logic mret_accept; // The WB return commits status and redirects on this edge.
    stage_action_t ifid_action;
    stage_action_t idex_action;
    stage_action_t exmem_action;
    stage_action_t memwb_action;

    // A data fence leaves MEM in order and transfers the obligation to clean
    // to this FSM. Only FENCE.I keeps its MEM slot and discards younger fetches.
    assign fence_i_in_ex = idex_r.valid && idex_r.control.fence_i;
    assign fence_in_mem = exmem_r.valid && exmem_r.control.fence;
    assign fence_i_in_mem = exmem_r.valid && exmem_r.control.fence_i;
    assign fence_pending = fence_state != FENCE_IDLE;
    assign dcache.clean = fence_state == FENCE_CLEAN;
    assign icache.invalidate = fence_state == FENCE_INVALIDATE;
    assign fence_resume = fence_i_in_mem && fence_state == FENCE_DONE && mem_fire_without_data;

    // IDLE accepts one marker. ACCESS finishes an admitted successor before
    // CLEAN takes the exclusive data port. FENCE.I adds INVALIDATE and waits
    // in MEM through RELEASE and DONE. No redirect cancels an issued clean.
    always_ff @(posedge clk or negedge n_rst) begin : fence_maintenance
        if (!n_rst) begin
            fence_state <= FENCE_IDLE;
        end
        else begin
            case (fence_state)
                FENCE_IDLE: begin
                    if (fence_i_in_mem) begin
                        fence_state <= FENCE_CLEAN;
                    end
                    else if (fence_in_mem && mem_fire) begin
                        if (ex_fire && early_access) begin
                            fence_state <= FENCE_ACCESS;
                        end
                        else begin
                            fence_state <= FENCE_CLEAN;
                        end
                    end
                end

                // A fault ends the access too. Its trap waits for the clean.
                FENCE_ACCESS: begin
                    if (dcache.hit || dcache.access_fault) begin
                        fence_state <= FENCE_CLEAN;
                    end
                end

                // A second fence cannot enter MEM while this request owns the port.
                FENCE_CLEAN: begin
                    if (dcache.clean_done) begin
                        fence_state <= fence_i_in_mem ? FENCE_INVALIDATE : FENCE_RELEASE;
                    end
                end

                FENCE_INVALIDATE: begin
                    if (icache.invalidate_done) begin
                        fence_state <= FENCE_RELEASE;
                    end
                end

                // Give the cache a full cycle to drop its acknowledgement.
                FENCE_RELEASE: begin
                    fence_state <= fence_i_in_mem ? FENCE_DONE : FENCE_IDLE;
                end

                FENCE_DONE: begin
                    if (mem_fire_without_data) begin
                        fence_state <= FENCE_IDLE;
                    end
                end

                default: begin
                    fence_state <= FENCE_IDLE;
                end
            endcase
        end
    end

    control_if        ctif(); // Instruction decoder
    branch_control_if bctif(); // Base resolves in EX
    register_file_if #(
        .REGISTER_COUNT(REGISTER_COUNT),
        .DATA_WIDTH(WORD_W),
        .ADDRESS_WIDTH(REG_W)
    ) rfif();
    csr_file_if     csrfif();
    alu_if          aluif();
    forward_if      id_fif();
    hazard_if       hif();
    branch_pred_if  bpif();
    logic address_misaligned;
    register_file #(
        .REGISTER_COUNT(REGISTER_COUNT),
        .DATA_WIDTH(WORD_W),
        .ADDRESS_WIDTH(REG_W),
        .CONSTANT_MASK(REGISTER_COUNT'(1)), // x0 is wired to zero.
        .RESET_MODE("async"),
        .FORWARD_WRITES(1'b1),
        .WRITE_ENABLE_LOW_IN_RESET(1'b1) // wb_fresh clears asynchronously and qualifies every write.
    ) registerFile(.clk(clk), .n_rst(n_rst), .rfif(rfif));
    csr_file #(.HART_ID(HART_ID), .EXTENSIONS(EXTENSIONS)) csrFile(.clk(clk), .n_rst(n_rst), .csrfif(csrfif));
    branch_pred   branch_predictor_inst(.clk(clk), .n_rst(n_rst), .bpif(bpif));
    forwarding  forwarding_decode_inst(id_fif);
    hazard hazard_inst(.hif(hif));
    control #(.M_EXTENSION(M_EXTENSION)) control_inst(.cif(ctif));
    branch_control branch_control_inst(.cif(bctif));
    alu alu_inst(.aluif(aluif));
    // A 16-bit instruction's immediate comes from compressed_control instead.
    word_t decode_imm;
    imm_gen img_inst(.instr(ifid_r.instruction.encoding.raw), .imm_ext(decode_imm));
    datapath_report_pkg::retirement_t retired;
    logic verification_wfi_stop; // Opt-in simulation completion after masked WFI and WB drain.
`ifndef SYNTHESIS

    // +FINISH_ON_WFI makes a surviving sleeping WFI with mie==0 terminal in
    // simulation. The harness opts in before reset and waits for cache cleanup;
    // Hardware builds use ordinary resumable WFI and disable this observer.
    bit finish_on_wfi;
    initial finish_on_wfi = $test$plusargs("FINISH_ON_WFI");
    assign verification_wfi_stop = finish_on_wfi && wfi_sleeping &&
        !memwb_r.valid && !(|csrfif.mie_value);
`else
    wire finish_on_wfi = 1'b0;
    assign verification_wfi_stop = 1'b0;
`endif

    // IF
    // Classify raw cache words in parallel with tag/availability checks.
    // Predictions may be speculative for unavailable words; only qualified
    // instructions can affect normal next-PC selection or enter IF/ID.
    instruction_t fetch_instr; // The instruction at fetch_pc, starting at bit 0
    word_t fetch_pc; // PC of the instruction this lookup delivers
    logic fetch_compressed; // fetch_instr[15:0] is a 16-bit parcel; bits [31:16] are don't-care
    logic straddle_start; // The lookup holds only a 32-bit instruction's low half
    logic parcel_pending; // The low half of the instruction at pc-2 is buffered
    logic fetch_pending_next; // A sequential advance leaves the next instruction's low half buffered
    word_t fetch_successor; // pc after a sequential advance of this lookup
    logic pc_load;
    logic predicted_taken; // An accepted fetch follows a taken prediction
    logic fetch_sequential; // pc_load takes fetch_successor
    logic fetch_hold; // pc_load keeps pc

    // Fetch alignment with C. pc is the lookup address: the I-cache reads
    // pc's word, and fetch_pc is the PC of the instruction delivered from it,
    // normally pc. A 32-bit instruction that starts in the word's upper parcel
    // continues in the next word. When that parcel follows the instruction
    // delivered from the same word, the sequential advance buffers it, moves
    // pc to the next word and sets parcel_pending (fetch_pc = pc-2), so the
    // straddle costs no cycle. A redirect that lands on it (pc[1] set) spends
    // its first lookup buffering the parcel (straddle_start). Every redirect
    // clears parcel_pending. A fetch fault reports mepc = fetch_pc and
    // mtval = pc, the address of the first parcel the failed word supplies.
    generate
        if (C_EXTENSION) begin : parcel_fetch
            logic [1:0][15:0] parcel_buffer;
            logic buffer_slot; // parcel_buffer entry holding the pending low half
            // Selected from registers before the lookup returns, so the
            // alignment below adds one LUT level after the I-cache word.
            (* keep = "true" *) logic [15:0] pending_parcel;
            logic load_slot; // Entry that captures this lookup's upper parcel
            logic upper_full; // The word's upper parcel starts a 32-bit instruction
            logic step_word; // The sequential advance moves pc by 4

            // A slot captures the upper parcel on every edge, except the slot
            // holding the pending low half. A pending instruction is always
            // 32-bit, and pc then names its second word.
            assign load_slot = parcel_pending ? !buffer_slot : buffer_slot;
            assign pending_parcel = parcel_buffer[buffer_slot];
            assign fetch_pc = parcel_pending ? {pc[31:2] - 30'd1, 2'b10} : pc;

            always_comb begin : align_parcel
                if (parcel_pending) begin
                    fetch_instr.raw = {icache.read_data[15:0], pending_parcel};
                end
                else if (pc[1]) begin
                    fetch_instr.raw = {icache.read_data[15:0], icache.read_data[31:16]};
                end
                else begin
                    fetch_instr.raw = icache.read_data;
                end
            end
            assign fetch_compressed = fetch_instr.raw[1:0] != 2'b11;
            assign upper_full = icache.read_data[17:16] == 2'b11;
            assign straddle_start = !parcel_pending && pc[1] && upper_full;

            // With pc[1] clear, pc moves to the next word when the lower
            // half starts a 32-bit instruction that fills this word, or when
            // the upper parcel starts a 32-bit instruction, which the advance
            // buffers. Otherwise pc moves to the next parcel. The advance
            // leaves a buffered low half whenever the upper parcel starts a
            // 32-bit instruction and is not the second half of this word's
            // own instruction.
            assign step_word = !pc[1] && (upper_full || (!parcel_pending && icache.read_data[1:0] == 2'b11));
            assign fetch_successor = step_word ? pc + 32'd4 : pc + 32'd2;
            assign fetch_pending_next = upper_full &&
                (parcel_pending || pc[1] || icache.read_data[1:0] != 2'b11);

            always_ff @(posedge clk) begin : capture_parcel
                parcel_buffer[load_slot] <= icache.read_data[31:16];
            end

            // pc_ffs below loads pc on the same edges. Only a sequential
            // advance keeps a buffered parcel; a hold keeps the state, and
            // every other PC source is a redirect.
            always_ff @(posedge clk or negedge n_rst) begin : parcel_state
                if (!n_rst) begin
                    parcel_pending <= 1'b0;
                    buffer_slot <= 1'b0;
                end
                else if (pc_load && fetch_sequential) begin
                    parcel_pending <= fetch_pending_next;
                    buffer_slot <= load_slot;
                end
                else if (pc_load && !fetch_hold) begin
                    parcel_pending <= 1'b0;
                end
            end
        end
        else begin : word_fetch
            assign fetch_instr.raw = icache.read_data;
            assign fetch_pc = pc;
            assign fetch_compressed = 1'b0;
            assign straddle_start = 1'b0;
            assign parcel_pending = 1'b0;
            assign fetch_pending_next = 1'b0;
            assign fetch_successor = icache.address + 32'd4;
        end
    endgenerate

    // Inspect the raw PC before cache word alignment. If both faults assert,
    // the later access-fault assignment supplies cause/mtval for this fetch.
    // With C every PC is even: branch and jump offsets are even, JALR clears
    // bit 0, and MEPC, MTVEC and PC_INIT are aligned.
    always_comb begin : detect_fetch_exception
        fetch_fault = '0;
        if (!C_EXTENSION && icache.read_enable && |pc[1:0]) begin
            fetch_fault.valid = 1'b1;
            fetch_fault.cause = trap_causes_pkg::INSTRUCTION_MISALIGNED[7:0];
            fetch_fault.mtval = pc;
        end
        if (icache.read_enable && icache.access_fault) begin
            fetch_fault.valid = 1'b1;
            fetch_fault.cause = trap_causes_pkg::INSTRUCTION_ACCESS_FAULT[7:0];
            fetch_fault.mtval = pc;
        end
    end

    // IF predecodes what ID's dependency check reads from registers: the
    // source registers the instruction reads (source_use) and, with C, the
    // register indices, which a 16-bit instruction's expansion renames. ID
    // decodes everything else from the registered encoding.
    source_use_t fetch_reads;
    register_indices_t fetch_registers; // With C, the indices of fetch_instr
    generate
        if (C_EXTENSION) begin : compressed_predecode
            compressed_pkg::compressed_decode_t fetch_fields;
            source_use_t compressed_reads; // Sources the parcel's expansion reads
            compressed_control #(.E_EXTENSION(E_EXTENSION)) fetch_compressed_control(
                .parcel(fetch_instr.raw[15:0]), .decode(fetch_fields));

            always_comb begin : compressed_source_use
                case (fetch_fields.opcode)
                    compressed_pkg::COMPRESSED_OP_IMM, compressed_pkg::COMPRESSED_LOAD,
                    compressed_pkg::COMPRESSED_JALR: begin
                        compressed_reads = '{rs1: 1'b1, rs2: 1'b0};
                    end

                    compressed_pkg::COMPRESSED_OP, compressed_pkg::COMPRESSED_STORE,
                    compressed_pkg::COMPRESSED_BRANCH: begin
                        compressed_reads = '{rs1: 1'b1, rs2: 1'b1};
                    end

                    // c.lui, c.j and c.jal
                    default: begin
                        compressed_reads = '{rs1: 1'b0, rs2: 1'b0};
                    end
                endcase
            end
            assign fetch_reads = fetch_compressed ? compressed_reads : source_use(fetch_instr);
            assign fetch_registers = fetch_compressed
                ? '{rd: fetch_fields.rd, rs1: fetch_fields.rs1, rs2: fetch_fields.rs2}
                : '{rd: fetch_instr.r.rd, rs1: fetch_instr.r.rs1, rs2: fetch_instr.r.rs2};
        end
        else begin : word_predecode
            assign fetch_reads = source_use(fetch_instr);
            assign fetch_registers = '0;
        end
    endgenerate

    // Predictor lookup uses the current fetch address and unqualified
    // instruction. With C, fetch_pc gives the instruction's own PC.
    assign bpif.fetch = '{pc: C_EXTENSION ? fetch_pc : icache.address,
        instruction: fetch_instr};

    // EX trains the predictor when the branch advances. The predictor trains
    // JAL and BTYPE opcodes; a 16-bit jump or branch reports its expansion's.
    always_comb begin : predictor_feedback
        bpif.feedback = branch_feedback(idex_r, branch_target_ex, bctif.pcSRC,
            ex_fire && idex_r.valid && !idex_r.exception.valid);
        if (C_EXTENSION && idex_r.control.branch.kind != CMP_NONE) begin
            bpif.feedback.opcode = BTYPE;
        end
        else if (C_EXTENSION && idex_r.control.branch.unconditional && !idex_r.control.is_jalr) begin
            bpif.feedback.opcode = JAL;
        end
    end

    // straddle_start delivers no instruction, so its prediction is unused.
    assign predicted_taken = !icache.access_fault && bpif.prediction.action == BRANCH && !straddle_start;

    // CONTINUE recovers to EX's sequential PC; BRANCH uses the resolved
    // target. A mispredict overrides fetch prediction here; pc_ffs below gives
    // registered trap/return/serialization priority. The selection ignores
    // whether EX advances, so the late MEM completion reaches only the PC
    // enable. A fetch accepted while the mispredicted branch waits in EX
    // already uses the recovery PC; the redirect on the branch's advance
    // discards that fetch and refetches the same PC. An advancing EX control
    // transfer loads the PC without a fetch; when it was predicted
    // correctly, the PC keeps its value. A faulting lookup also keeps the PC:
    // its packet carries the fault to MEM, and the lookups repeated behind it
    // deliver copies that the trap discards.
    always_comb begin : select_next_pc
        if (branch_mispredict) begin
            case (bctif.pcSRC)
                CONTINUE: begin
                    next_pc = idex_r.instruction.sequential_pc;
                end

                BRANCH: begin
                    next_pc = branch_target_ex;
                end

                default: begin
                    next_pc = pc;
                end
            endcase
        end
        else if (!ifid_en || fetch_fault.valid) begin
            next_pc = pc;
        end
        else if (predicted_taken) begin
            next_pc = bpif.prediction.target;
        end
        else begin
            next_pc = fetch_successor;
        end
    end

    // PC-relative targets are added in ID and registered separately from the
    // general ALU. JALR uses its own forwarded-base + immediate adder in EX.
    word_t jalr_sum;
    assign jalr_sum = resolved_operands.rs1_data + idex_r.imm;
    assign branch_target_ex = idex_r.control.is_jalr
        ? {jalr_sum[31:1], 1'b0} : idex_r.branch.target;

    // The predictor predicts BTYPE/JAL. JALR always recovers in EX using its
    // forwarded base+immediate target, with bit 0 cleared by the JALR rule.
    // A packet that arrives with a fault never redirects: its trap in MEM
    // discards whatever was fetched behind it.
    assign branch_mispredict = idex_r.valid && !idex_r.exception.valid &&
        (idex_r.control.is_jalr ||
        bctif.prediction_wrong);
`ifndef SYNTHESIS

    // Unconditional JALR recovery relies on a sequential fetch prediction.
    // A predictor that supplies JALR targets must also compare resolved targets.
    always @(posedge clk) if (n_rst && idex_r.valid && idex_r.control.is_jalr) begin
        assert (idex_r.instruction.prediction.action == CONTINUE)
        else begin
            $fatal(1, "JALR prediction requires target-aware redirect detection");
        end
    end
`endif
    word_t completed_load;
    logic selected_load_unsigned;
    assign dcache.size = exmem_r.control.memory.size;
    assign selected_load_unsigned = exmem_r.control.memory.unsigned_load;

    always_comb begin : format_load
        completed_load = dcache.read_data;
        case (dcache.size)
            ACCESS_BYTE: begin
                completed_load = selected_load_unsigned
                    ? {24'b0, dcache.read_data[7:0]} : {{24{dcache.read_data[7]}}, dcache.read_data[7:0]};
            end

            ACCESS_HALF: begin
                completed_load = selected_load_unsigned
                    ? {16'b0, dcache.read_data[15:0]} : {{16{dcache.read_data[15]}}, dcache.read_data[15:0]};
            end

            default: begin
            end
        endcase
    end
    assign data_complete = dcache.hit && data_request_active;

    // A data access that completes with access_fault becomes the MEM slot's
    // exception, like a fault its packet brought from an earlier stage: the
    // occupant stays resident without a cache request until trap entry. A
    // faulted occupant never fires, so nothing younger passes it and only
    // its own trap redirect empties the slot and clears the fault.
    always_ff @(posedge clk or negedge n_rst) begin : memory_fault_register
        if (!n_rst) begin
            memory_fault <= '0;
        end
        else if (trap_request_valid || !exmem_r.valid) begin
            memory_fault.valid <= 1'b0;
        end
        else if (dcache.access_fault && data_request_active) begin
            memory_fault.valid <= 1'b1;
            memory_fault.cause <= exmem_r.control.memory.write
                ? trap_causes_pkg::STORE_ACCESS_FAULT[7:0] : trap_causes_pkg::LOAD_ACCESS_FAULT[7:0];
            memory_fault.mtval <= exmem_r.result.alu_out;
        end
    end
    assign exmem_exception = memory_fault.valid ? memory_fault : exmem_r.exception;
    assign memory_trap = exmem_r.valid && exmem_exception.valid;
    assign icache.read_enable  = !front_end_stop && !wfi_hold;
    assign icache.address = {pc[31:2], 2'b00};
    assign icache.defer_ready = 1'b0;

    // ID
    // ID decodes the registered encoding. With C, compressed_control decodes
    // a 16-bit instruction beside control, and decode_compressed selects one
    // decode. Both clear the controls of an instruction that faults here;
    // build_idex puts decode_fault in the packet for MEM.
    assign ctif.instruction.raw = ifid_r.instruction.encoding.raw;
    decode_control_t decode_control; // Controls of ID's instruction
    exception_t decode_fault; // ID's instruction is illegal, ECALL or EBREAK
    generate
        if (C_EXTENSION) begin : compressed_decode
            compressed_pkg::compressed_decode_t compressed_fields;
            decode_control_t compressed_controls; // Base controls of the parcel's expansion
            logic compressed_exception_valid; // The parcel is illegal or c.ebreak
            logic decode_compressed; // ID's encoding is a 16-bit parcel
            assign decode_compressed = ifid_r.instruction.encoding.raw[1:0] != 2'b11;
            compressed_control #(.E_EXTENSION(E_EXTENSION)) compressed_control_inst(
                .parcel(ifid_r.instruction.encoding.raw[15:0]), .decode(compressed_fields));

            // Each opcode sets the controls control.sv gives its expansion.
            // funct3 and bit 30 name the ALU operation of OP and OP-IMM;
            // the other opcodes set ADD.
            always_comb begin : map_compressed
                compressed_controls = '0;
                compressed_controls.alu.register_a = 1'b1;
                compressed_controls.alu.op = ALU_ADD;
                compressed_controls.writeback.source = ALU_OUT;
                case (compressed_fields.funct3)
                    3'b001: begin
                        compressed_controls.alu.op = ALU_SLL;
                    end

                    3'b100: begin
                        compressed_controls.alu.op = ALU_XOR;
                    end

                    3'b101: begin
                        compressed_controls.alu.op = compressed_fields.alternate ? ALU_SRA : ALU_SRL;
                    end

                    3'b110: begin
                        compressed_controls.alu.op = ALU_OR;
                    end

                    3'b111: begin
                        compressed_controls.alu.op = ALU_AND;
                    end

                    default: begin
                        compressed_controls.alu.op = compressed_fields.alternate ? ALU_SUB : ALU_ADD;
                    end
                endcase
                case (compressed_fields.opcode)
                    compressed_pkg::COMPRESSED_OP_IMM: begin
                        compressed_controls.read_rs1 = 1'b1;
                        compressed_controls.alu.immediate_b = 1'b1;
                        compressed_controls.writeback.write = 1'b1;
                    end

                    compressed_pkg::COMPRESSED_OP: begin
                        compressed_controls.read_rs1 = 1'b1;
                        compressed_controls.read_rs2 = 1'b1;
                        compressed_controls.writeback.write = 1'b1;
                    end

                    compressed_pkg::COMPRESSED_LUI: begin
                        compressed_controls.writeback.source = R_IMMEDIATE;
                        compressed_controls.writeback.write = 1'b1;
                    end

                    compressed_pkg::COMPRESSED_LOAD: begin
                        compressed_controls.memory.read = 1'b1;
                        compressed_controls.read_rs1 = 1'b1;
                        compressed_controls.alu.op = ALU_ADD;
                        compressed_controls.alu.immediate_b = 1'b1;
                        compressed_controls.writeback.source = MEM_DATA;
                        compressed_controls.writeback.write = 1'b1;
                    end

                    compressed_pkg::COMPRESSED_STORE: begin
                        compressed_controls.memory.write = 1'b1;
                        compressed_controls.read_rs1 = 1'b1;
                        compressed_controls.read_rs2 = 1'b1;
                        compressed_controls.alu.op = ALU_ADD;
                        compressed_controls.alu.immediate_b = 1'b1;
                    end

                    compressed_pkg::COMPRESSED_JAL: begin
                        compressed_controls.branch.unconditional = 1'b1;
                        compressed_controls.alu.register_a = 1'b0;
                        compressed_controls.alu.op = ALU_ADD;
                        compressed_controls.alu.immediate_b = 1'b1;
                        compressed_controls.writeback.source = RETURN_ADDRESS;
                        compressed_controls.writeback.write = 1'b1;
                    end

                    compressed_pkg::COMPRESSED_JALR: begin
                        compressed_controls.branch.unconditional = 1'b1;
                        compressed_controls.is_jalr = 1'b1;
                        compressed_controls.read_rs1 = 1'b1;
                        compressed_controls.alu.op = ALU_ADD;
                        compressed_controls.alu.immediate_b = 1'b1;
                        compressed_controls.writeback.source = RETURN_ADDRESS;
                        compressed_controls.writeback.write = 1'b1;
                    end

                    // c.beqz/c.bnez: funct3 bit 0 selects BNE.
                    default: begin
                        compressed_controls.branch.kind = CMP_EQ;
                        compressed_controls.branch.invert = compressed_fields.funct3[0];
                        compressed_controls.read_rs1 = 1'b1;
                        compressed_controls.read_rs2 = 1'b1;
                        compressed_controls.alu.register_a = 1'b0;
                        compressed_controls.alu.op = ALU_ADD;
                        compressed_controls.alu.immediate_b = 1'b1;
                    end
                endcase
                compressed_exception_valid = compressed_fields.illegal || compressed_fields.ebreak;

                // A faulting parcel keeps no architectural effects. x0
                // creates no bypass producer.
                if (compressed_exception_valid) begin
                    compressed_controls = '0;
                end
                compressed_controls.writeback.mem_forwardable = compressed_controls.writeback.write &&
                    compressed_controls.writeback.source != MEM_DATA && compressed_fields.rd != '0;
            end

            always_comb begin : select_decode
                if (decode_compressed) begin
                    decode_control = compressed_controls;
                    decode_fault = '{valid: compressed_exception_valid,
                        cause: trap_causes_pkg::ILLEGAL_INSTRUCTION[7:0],
                        mtval: ifid_r.instruction.encoding.raw};
                    if (compressed_fields.ebreak) begin
                        decode_fault.cause = trap_causes_pkg::BREAKPOINT[7:0];
                        decode_fault.mtval = '0;
                    end
                end
                else begin
                    decode_control = ctif.control;
                    decode_fault = '{valid: ctif.exception_valid, cause: ctif.exception_cause,
                        mtval: ctif.exception_mtval};
                end
            end
            assign imm_id = decode_compressed ? compressed_fields.imm : decode_imm;
        end
        else begin : word_decode
            assign decode_control = ctif.control;
            // Low bits other than 2'b11 mark a 16-bit encoding, which is illegal
            // here. MTVAL reports that encoding without the word's upper half.
            word_t fault_value;
            always_comb begin
                fault_value = ctif.exception_mtval;
                if (ctif.instruction.raw[1:0] != 2'b11) begin
                    fault_value[31:16] = '0;
                end
            end
            assign decode_fault = '{valid: ctif.exception_valid, cause: ctif.exception_cause,
                mtval: fault_value};
            assign imm_id = decode_imm;
        end
    endgenerate
`ifndef SYNTHESIS

    // memory_enable relies on build_exmem clearing a faulting packet's controls.
    always @(posedge clk) if (n_rst && exmem_r.valid && exmem_r.exception.valid) begin
        assert (!exmem_r.control.memory.read && !exmem_r.control.memory.write &&
            !exmem_r.control.memory.atomic)
        else begin
            $fatal(1, "EX/MEM packet carries a fault with memory controls set");
        end
    end

    // The dependency check reads IF's source-use flags, so they must name
    // every register the decoded instruction reads.
    always @(posedge clk) if (n_rst && ifid_r.valid && !ifid_r.exception.valid) begin
        assert ((!decode_control.read_rs1 || ifid_r.control.read_rs1) &&
            (!decode_control.read_rs2 || ifid_r.control.read_rs2))
        else begin
            $fatal(1, "IF source-use predecode misses a register that decode reads");
        end
    end
`endif

    // Hazard classification uses the original IF/ID instruction, before
    // hif.interlock inserts a bubble. This avoids a combinational feedback loop.
    // It reads the source-use flags and indices that IF registered, so the
    // hazard, advance and occupancy decisions start from registers.
    // A failed lookup supplies a fault packet with unspecified instruction
    // bits. It has no register dependencies or SYSTEM ordering requirement.
    logic decode_has_instruction;
    assign decode_has_instruction = ifid_r.valid && !ifid_r.exception.valid;
    assign hif.decode_request = decode_hazard(read_registers, ifid_r.control, decode_has_instruction);
    assign hif.execute_request = load_hazard(idex_r);

    // Insert decode bubbles requested by dependency checks. NOP_INSTR names
    // x0 in every field.
    assign idinstruction.raw = (!ifid_r.valid || hif.interlock) ? NOP_INSTR : ifid_r.instruction.encoding.raw;
    assign decoded_registers = C_EXTENSION
        ? ((!ifid_r.valid || hif.interlock) ? register_indices_t'('0) : ifid_r.registers)
        : '{rd: idinstruction.r.rd, rs1: idinstruction.r.rs1, rs2: idinstruction.r.rs2};

    // Reads have no side effects. Run them from original indices in
    // parallel with dependency checks; only packet validity decides consumption.
    assign read_registers = C_EXTENSION
        ? '{rd: '0, rs1: ifid_r.registers.rs1, rs2: ifid_r.registers.rs2}
        : '{rd: '0, rs1: ifid_r.instruction.encoding.r.rs1, rs2: ifid_r.instruction.encoding.r.rs2};
    assign rfif.read_address[0] = read_registers.rs1;
    assign rfif.read_address[1] = read_registers.rs2;

    // Match ID consumers against the producers after their ID/EX edge.
    // When ID captures, occupied EX/MEM producers advance to MEM/WB.
    // The register-file read overlay captures the departing WB producer.
    // Matching is speculative and runs alongside hazard classification.
    // Do not wait for hif.interlock to mask the indices: a blocked instruction's
    // packet is invalid, so its unused grants need no NOP substitution.
    assign id_fif.registers = read_registers;
    assign id_fif.mem_source = '{
        available: idex_r.valid && idex_r.control.writeback.mem_forwardable,
        destination: idex_r.registers.rd, value: '0};
    assign id_fif.wb_source = '{
        available: exmem_r.valid && exmem_r.control.writeback.write,
        destination: exmem_r.registers.rd, value: '0};

    // Read the held encoding independently of late decode legality. Only a
    // surviving CSR consumer uses the snapshot. That consumer leaves ID with
    // EX, MEM and WB empty (decode_csr_wait), so the snapshot is committed
    // state and holds until its own write.
    assign csrfif.read_request = '{
        enable: 1'b1,
        address: ifid_r.instruction.encoding.system.csr};

    // A return reads the committed mepc in EX and carries it through WB.
    // Holding the front end discards younger work until status and PC commit
    // together.
    assign mret_in_ex = idex_r.valid && idex_r.control.mret;
    assign mret_in_mem = exmem_r.valid && exmem_r.control.mret;
    assign mret_in_wb = memwb_r.valid && memwb_r.control.mret;
    assign mret_hold = mret_in_ex || mret_in_mem || mret_in_wb;
    logic trap_accept; // MEM's fault enters the registered entry request.
    logic mret_request_valid; // WB return owns the shared status/redirect edge.
    word_t mret_request_target; // Target carried by the WB return packet.
    word_t trap_request_pc;
    word_t trap_request_cause;
    word_t trap_request_value;
    logic irq_wait; // Committed MIE and pending enabled source request an interrupt boundary.
    logic irq_hold; // Freeze EX/ID/IF while older MEM/WB drain and through the entry redirect.
    logic irq_accept; // Interrupt boundary is clear of older MEM/WB occupants.
    logic irq_entry_pending; // Keeps EX held after entry clears MIE and until the request redirects.
    word_t irq_enabled;
    word_t irq_pc; // Oldest unexecuted instruction PC, selected EX then ID then fetch.
    word_t irq_cause;

    // WFI owns the boundary after its instruction. Hold/discard younger work
    // as soon as WFI reaches EX, allowing older MEM requests and WB writes to
    // finish. The surviving WFI transfers normally to WB and retires once on
    // its commit edge; waiting never stalls that retirement or the CSR clock.
    // An older fault's trap cancels the wait, while younger speculative
    // faults are discarded and fetched again after wake at WFI's sequential
    // successor.
    assign wfi_in_ex = idex_r.valid && idex_r.control.wfi;
    assign wfi_in_mem = exmem_r.valid && exmem_r.control.wfi;
    assign wfi_start = wfi_in_mem && mem_fire_without_data;
    assign wfi_hold = wfi_in_ex || wfi_in_mem || wfi_sleeping;

    // Source enables control wake; the global enable controls trap entry only.
    // Pending-at-entry WFI can complete without spending a cycle asleep.
    assign wfi_wake = |(irq_enabled & MIE_MACHINE_MASK);

    always_ff @(posedge clk or negedge n_rst) begin : wait_for_interrupt
        if (!n_rst) begin
            wfi_sleeping <= 1'b0;
        end
        else if (trap_request_valid || mret_request_valid) begin
            wfi_sleeping <= 1'b0;
        end
        else if (wfi_start) begin
            wfi_sleeping <= !wfi_wake;
        end
        else if (wfi_wake) begin
            wfi_sleeping <= 1'b0;
        end
    end

    // Interrupt before EX: hold its packet and all younger work, while MEM/WB
    // finish, including a MEM fault's trap. Recheck committed enables after
    // older CSR writers drain. An EX CSR write has not happened and must not
    // supply this trap's mtvec/status. A fault that EX or a younger packet
    // carries has not trapped: the interrupt is taken first, and the
    // instruction faults again when it is fetched after the return.
    // The CSR-owned summary includes same-edge writes, sampled sources and
    // trap/return status updates. Keep the wide enabled mask for cause priority
    // and WFI wake, which ignores global MIE, outside the pipeline hold path.
    assign irq_enabled = csrfif.mie_value & csrfif.mip_value;
    assign irq_wait = csrfif.interrupt_pending &&
        !front_end_stop && !wfi_in_ex && !wfi_in_mem && !trap_request_valid;
    assign irq_hold = irq_wait || irq_entry_pending;
    assign irq_accept = irq_wait && !irq_entry_pending && !exmem_r.valid && !memwb_r.valid &&
        !fence_pending;
    assign irq_pc = idex_r.valid ? idex_r.instruction.pc :
        (ifid_r.valid ? ifid_r.instruction.pc : fetch_pc);

    // mcause[31] marks an interrupt; low cause codes are write-back error=16,
    // machine external=11, software=3 and timer=7. Priority among simultaneous
    // levels is in that order.
    always_comb begin : interrupt_priority
        if (irq_enabled[MIP_WBEIP_BIT]) begin
            irq_cause = trap_causes_pkg::INTERRUPT_BIT | trap_causes_pkg::IRQ_WRITEBACK_ERROR;
        end
        else if (irq_enabled[MIP_MEIP_BIT]) begin
            irq_cause = trap_causes_pkg::INTERRUPT_BIT | trap_causes_pkg::IRQ_EXTERNAL;
        end
        else if (irq_enabled[MIP_MSIP_BIT]) begin
            irq_cause = trap_causes_pkg::INTERRUPT_BIT | trap_causes_pkg::IRQ_SOFTWARE;
        end
        else begin
            irq_cause = trap_causes_pkg::INTERRUPT_BIT | trap_causes_pkg::IRQ_TIMER;
        end
    end

    // Keep the accepted boundary blocked until entry and redirect consume
    // the request together, even if the interrupt source deasserts.
    always_ff @(posedge clk or negedge n_rst) begin
        if (!n_rst) begin
            irq_entry_pending <= 1'b0;
        end
        else if (trap_request_valid) begin
            irq_entry_pending <= 1'b0;
        end
        else if (irq_accept) begin
            irq_entry_pending <= 1'b1;
        end
    end

    // MEM is the one stage that takes a synchronous trap. Every older
    // instruction has left MEM and its pending clean has finished. An older
    // CSR write commits no later than the edge that registers the request;
    // everything younger sits behind the faulted occupant without effects.
    // Interrupts require an empty MEM and WB; irq_hold prevents an EX branch
    // from firing meanwhile.
    // Register an accepted request, then update CSRs, consume the fault and
    // redirect to the committed mtvec together at the next rising edge. The
    // request gate prevents repeated entry before the redirect empties MEM.
    // CSR writes use registered requests and WB packets under csr_file_if.vh.
    assign trap_accept = memory_trap && !trap_request_valid && !fence_pending;
    assign csrfif.trap_enter = trap_request_valid;

    // Metadata samples MEM's fault independently of acceptance. Only
    // trap_request_valid permits CSR entry and redirect on the next edge.
    // An interrupt is accepted with MEM empty, so memory_trap selects the
    // payload source for every accepted request.
    always_ff @(posedge clk or negedge n_rst) begin : register_trap_request
        if (!n_rst) begin
            trap_request_valid <= 1'b0;
            trap_request_pc <= '0;
            trap_request_cause <= '0;
            trap_request_value <= '0;
        end
        else begin
            trap_request_valid <= trap_accept || irq_accept;
            trap_request_pc <= memory_trap ? exmem_r.instruction.pc : irq_pc;
            trap_request_cause <= memory_trap ? {24'b0, exmem_exception.cause} : irq_cause;
            trap_request_value <= memory_trap ? exmem_exception.mtval : word_t'(0);
        end
    end

    assign mret_accept = retire_fire && mret_in_wb;
    assign mret_request_valid = mret_accept;
    assign mret_request_target = memwb_r.branch.target;
    assign csrfif.mret = mret_accept;

    assign csrfif.trap_pc = trap_request_pc;
    assign csrfif.trap_cause = trap_request_cause;
    assign csrfif.trap_value = trap_request_value;

    // The closing WB edge owns architectural writes and reporting. Occupancy
    // and freshness suppress repeated effects from a retained payload.
    assign retire_fire = wb_fresh && memwb_r.valid;
    assign csrfif.retired = retire_fire;

    // Count the resolution once even when an older memory access holds EX.
    // The two request waits can overlap each other and retirement.
    assign csrfif.events.transfer = ex_fire && idex_r.valid && !idex_r.exception.valid &&
        (idex_r.control.is_jalr || idex_r.control.branch.unconditional || idex_r.control.branch.kind != CMP_NONE);
    assign csrfif.events.redirect = redirect_ex;
    assign csrfif.events.fetch_wait = icache.read_enable && !icache.hit && !icache.access_fault;
    assign csrfif.events.data_wait = data_request_active && !dcache.hit && !dcache.access_fault;

    always_comb begin
        csrfif.irq_pending = '0;
        csrfif.irq_pending[MIP_MSIP_BIT] = soft_irq;
        csrfif.irq_pending[MIP_MTIP_BIT] = timer_irq;
        csrfif.irq_pending[MIP_MEIP_BIT] = external_irq;
    end

    // dcache_if.vh supplies a registered report for the next rising-edge
    // CSR update; the cache owns its response capture.
    assign csrfif.writeback_error = dcache.writeback_failed;
    assign csrfif.writeback_error_line = dcache.writeback_failed_line;

    // A CSR instruction that writes MWBERR reads it as it leaves ID; until its
    // WB write, new records wait in the CSR file so a read-and-clear stays
    // atomic. Include ID because its snapshot precedes same-edge CSR updates.
    // A pending fence keeps the younger writer from taking its snapshot.
    // Let the clean's errors reach MWBERR through the release edge.
    // A failed fetch or an illegal decode can resemble a CSR writer. Only
    // decoded writers start a hold, and fault packets never extend it.
    function automatic logic accesses_mwberr(input pipeline_packet_t packet);
        return packet.valid && packet.control.csr.write &&
            packet.instruction.encoding.system.csr == CSR_MWBERR;
    endfunction
    logic decode_csr_write;
    assign decode_csr_write = decode_has_instruction && decode_control.csr.write;
    assign csrfif.writeback_error_hold = (decode_csr_write && !fence_pending &&
        ifid_r.instruction.encoding.system.csr == CSR_MWBERR) ||
        accesses_mwberr(idex_r) || accesses_mwberr(exmem_r) ||
        (accesses_mwberr(memwb_r) && wb_fresh);

    // A set or clear of MCYCLE or MCYCLEH reads as it leaves ID, which it does
    // in the first cycle without older work, and writes in WB. A carry out of
    // the low half in between would pair the written half with a later other half.
    function automatic logic modifies_mcycle(input pipeline_packet_t packet);
        return packet.valid && packet.control.csr.write &&
            packet.instruction.encoding.system.funct3[1] &&
            packet.instruction.encoding.system.csr inside {CSR_MCYCLE, CSR_MCYCLEH};
    endfunction
    assign csrfif.mcycle_hold = (decode_csr_write && !decode_csr_wait &&
        ifid_r.instruction.encoding.system.funct3[1] &&
        ifid_r.instruction.encoding.system.csr inside {CSR_MCYCLE, CSR_MCYCLEH}) ||
        modifies_mcycle(idex_r) || modifies_mcycle(exmem_r) || (modifies_mcycle(memwb_r) && wb_fresh);

    // EX
    // Alignment needs only the low address bits, in parallel with the ALU.
    logic [1:0] address_sum_low;
    logic memory_alignment_fault;
    logic atomic_address_fault; // EX holds an LR, SC or AMO outside installed RAM.
    assign address_sum_low = resolved_operands.rs1_data[1:0] + idex_r.imm[1:0];

    always_comb begin
        address_misaligned = 1'b0;
        case (idex_r.control.memory.size)
            ACCESS_WORD: begin
                address_misaligned = |address_sum_low;
            end

            ACCESS_HALF: begin
                address_misaligned = address_sum_low[0];
            end

            default: begin
                ;
            end
        endcase
    end
    assign memory_alignment_fault =
        (idex_r.control.memory.read || idex_r.control.memory.write) && address_misaligned;
    // With C every target is 2-byte aligned (detect_fetch_exception).
    assign branch_alignment_fault = !C_EXTENSION && bctif.taken &&
        (idex_r.control.is_jalr ? address_sum_low[1] : |idex_r.branch.target[1:0]);
    // Atomics accept only installed RAM, where the D-cache lock and snoops
    // make them atomic. imm_gen gives the atomic opcode a zero immediate, so
    // rs1 is the address and the comparison bypasses the probe adder.
    assign atomic_address_fault = A_EXTENSION && idex_r.control.memory.atomic &&
        !memory_map_pkg::is_reservable(resolved_operands.rs1_data);

    // A fault from fetch or decode passes through. Otherwise EX raises the
    // data alignment fault, then the atomic address fault (Spike checks
    // alignment first), then a branch's taken-target alignment fault. The
    // fault travels to MEM with the packet, so no comparison gates EX
    // readiness or recovery.
    always_comb begin : detect_execute_exception
        execute_fault = idex_r.exception;
        if (!idex_r.exception.valid) begin
            if (memory_alignment_fault) begin
                execute_fault.valid = 1'b1;
                execute_fault.cause = idex_r.control.memory.write
                    ? trap_causes_pkg::STORE_MISALIGNED[7:0]
                    : trap_causes_pkg::LOAD_MISALIGNED[7:0];
                // Loads and stores compute rs1 + imm, so the probe adder
                // supplies the faulting address without the ALU selectors.
                execute_fault.mtval = dcache.probe_address;
            end
            else if (atomic_address_fault) begin
                execute_fault.valid = 1'b1;
                execute_fault.cause = idex_r.control.memory.write
                    ? trap_causes_pkg::STORE_ACCESS_FAULT[7:0]
                    : trap_causes_pkg::LOAD_ACCESS_FAULT[7:0];
                execute_fault.mtval = dcache.probe_address;
            end
            else if (branch_alignment_fault) begin
                execute_fault.valid = 1'b1;
                execute_fault.cause = trap_causes_pkg::INSTRUCTION_MISALIGNED[7:0];
                execute_fault.mtval = branch_target_ex;
            end
        end
    end

    // build_exmem selects every forwardable architectural result in EX, so
    // the MEM bypass reads one register instead of a result multiplexer.
    // Load, multiply and divide consumers wait for WB; mem_forwardable
    // excludes those sources.
    assign mem_bypass = '{available: exmem_r.valid && exmem_r.control.writeback.mem_forwardable,
        destination: exmem_r.registers.rd, value: exmem_r.writeback_value};
    word_t operand_a;
    word_t operand_b;
    assign operand_a = forwarded_operand(
        idex_r.forwarding.rs1, idex_r.operands.rs1_data,
        mem_bypass.value, wb_bypass.value);
    assign operand_b = forwarded_operand(
        idex_r.forwarding.rs2, idex_r.operands.rs2_data,
        mem_bypass.value, wb_bypass.value);
    assign resolved_operands = '{rs1_data: operand_a, rs2_data: operand_b};
    assign aluif.op = idex_r.control.alu.op;
    assign aluif.port_a = idex_r.control.alu.register_a ? operand_a : idex_r.instruction.pc;
    assign aluif.port_b = idex_r.control.alu.immediate_b ? idex_r.imm : operand_b;
    assign execute_result.alu_out = aluif.port_out;

    // Zmmul: the product of the forwarded rs1/rs2 values is captured with the
    // EX/MEM payload, so a held MEM packet keeps its own captured product and
    // only an EX instruction entering MEM replaces it. The product reaches
    // MEM/WB like a load result; hazard_if.vh delays a dependent instruction.
    // Forwarding it from MEM would remove that bubble but puts the multiplier
    // in the bypass loop; see docs/cores.md#multiply-and-divide.
    word_t multiply_result; // MEM-stage product half for the EX/MEM occupant.
    generate
        if (M_EXTENSION) begin : zmmul
            multiplier_if mulif();
            assign mulif.operand_a = operand_a;
            assign mulif.operand_b = operand_b;
            assign mulif.op = idex_r.control.multiply;
            assign mulif.load_enable = exmem_en;
            multiplier multiplier_inst(.clk(clk), .mulif(mulif));
            assign multiply_result = mulif.result;
        end
        else begin : no_zmmul
            // Decode rejects every multiply, so MUL_OUT never reaches MEM.
            assign multiply_result = 'x;
        end
    endgenerate
    // The EX occupant owns the divider request (divider_if.vh). Losing that
    // occupant abandons its operation; a restarted instruction captures anew.
    // divider_if.vh gives when hold releases. build_exmem carries the transfer
    // outputs into the packet; exmem_en captures them with the MEM occupant.
    logic divide_hold;
    generate
        if (M_EXTENSION) begin : divide
            divider_if divif();
            assign divif.request = idex_r.valid && idex_r.control.writeback.source == DIV_OUT;
            assign divif.operand_a = operand_a;
            assign divif.operand_b = operand_b;
            assign divif.op = idex_r.control.divide;
            assign divif.reuse = idex_r.control.divide_reuse;
            assign divif.consume = ex_fire;
            // Use the package default: Verilator 5.020 loses hierarchical enum
            // references when that same package value is also passed explicitly.
            divider divider_inst(.clk(clk), .n_rst(n_rst), .divif(divif));
            assign divide_hold = divif.hold;
            assign execute_result.divide_magnitude = divif.transfer_magnitude;
            assign execute_result.divide_negate = divif.transfer_negate;
        end
        else begin : no_divide
            assign divide_hold = 1'b0;
            assign execute_result.divide_magnitude = 'x;
            assign execute_result.divide_negate = 'x;
        end
    endgenerate
    assign execute_result.store_data = operand_b;
`ifndef SYNTHESIS

    // Independently match current EX producers in simulation. Compare values:
    // a held instruction switches from a live bypass to its saved operand.
    forward_if reference_fif();
    forwarding reference_forwarding_inst(reference_fif);
    word_t reference_a;
    word_t reference_b;
    assign reference_fif.registers = idex_r.registers;
    assign reference_fif.mem_source = mem_bypass;
    assign reference_fif.wb_source = wb_bypass;
    assign reference_a = forwarded_operand(reference_fif.grant_A,
        idex_r.operands.rs1_data, mem_bypass.value, wb_bypass.value);
    assign reference_b = forwarded_operand(reference_fif.grant_B,
        idex_r.operands.rs2_data, mem_bypass.value, wb_bypass.value);

    always @(posedge clk) if (n_rst && idex_r.valid) begin
        assert ($onehot(idex_r.forwarding.rs1) && $onehot(idex_r.forwarding.rs2))
        else begin
            $fatal(1, "Registered forwarding grants are not one-hot");
        end
        assert (resolved_operands.rs1_data === reference_a &&
            resolved_operands.rs2_data === reference_b)
        else begin
            $fatal(1, "Registered forwarding disagrees with EX reference");
        end
    end
`endif

    // ID's snapshot is the CSR's value: the instruction left ID with no
    // older instruction in flight. EX forms the write value from it and the
    // forwarded GPR operand.
    word_t csr_old_value;
    word_t csr_write_value;
    assign csr_old_value = idex_r.control.csr.read ? idex_r.result.csr.read_data : '0;
    assign execute_result.csr = '{read_data: csr_old_value, write_data: csr_write_value};

    always_comb begin : calculate_write
        word_t operand;
        operand = idex_r.control.csr.immediate ? idex_r.result.csr.write_data :
            resolved_operands.rs1_data;
        case (idex_r.control.csr.op)
            CSR_WRITE: begin
                csr_write_value = operand;
            end

            CSR_SET: begin
                csr_write_value = csr_old_value | operand;
            end

            CSR_CLEAR: begin
                csr_write_value = csr_old_value & ~operand;
            end

            default: begin
                csr_write_value = '0;
            end
        endcase
    end

    // Branch resolution and shared data port
    // Resolve branches in EX.
    assign bctif.control = idex_r.valid ? idex_r.control.branch : branch_control_t'('0);
    assign bctif.expected_result = idex_r.branch.expected_result;
    assign bctif.static_error = idex_r.branch.static_error;
    assign bctif.rdat1 = resolved_operands.rs1_data;
    assign bctif.rdat2 = resolved_operands.rs2_data;

    // An advancing load/store prepares its synchronous cache lookup for MEM.
    // Other EX instructions leave the shared read port available for drains.
    // Probe results are consumed in MEM, independently of EX readiness.
    // Memory addresses are always base + immediate. Bypass the generic ALU
    // operand/result selectors, whose non-memory operations do not apply here.
    word_t probe_base;
    word_t probe_offset;
    assign probe_base = resolved_operands.rs1_data;
    assign probe_offset = idex_r.imm;
    assign dcache.probe_address = probe_base + probe_offset;
    assign dcache.probe_size = idex_r.control.memory.size;

    // Only the EX successor on the marker's issue edge can precede the clean.
    // The policy applies to aligned, ordinary accesses to installed RAM.
    // Once clean is asserted even a probe would violate dcache_if.vh.
    logic ex_access;
    assign ex_access = idex_r.control.memory.read || idex_r.control.memory.write;
    assign early_access = fence_in_mem && !fence_i_in_mem && idex_r.valid && ex_access &&
        !idex_r.control.memory.atomic && !execute_fault.valid &&
        memory_map_pkg::is_reservable(dcache.probe_address) &&
        fence_allows_access(exmem_r.instruction.encoding.raw[31:28],
            exmem_r.instruction.encoding.raw[27:24], exmem_r.instruction.encoding.raw[23:20],
            idex_r.control.memory);
    assign fence_hold_ex = idex_r.valid && (fence_in_mem || fence_pending) &&
        (idex_r.control.fence || (ex_access && !early_access));

    // MEM owns all data accesses/cache mutations. build_exmem clears the
    // controls of an instruction that faults before MEM, so it requests no
    // access. memory_fault stops an access that faulted in MEM from
    // re-issuing while it waits for trap entry.
    logic memory_enable; // MEM's occupant may access memory.
    assign memory_enable = exmem_r.valid && !memory_fault.valid;

    // Atomics. LR is an ordinary read that reserves its word on completion.
    // An AMO or SC raises dcache.lock; its accesses wait for lock_wait to
    // fall. The AMO's read completion saves the old word, then the write uses
    // amo_alu's result, or rs2 for AMOSWAP; with AMO_ALU_CYCLES=1 the result
    // first loads MEM's write-data register. The SC registers its reservation
    // check on the first edge with the lock in effect: a failed check drops
    // the lock and the SC leaves without an access. The edge that puts the
    // write's last condition in place also sets atomic_write_permit, so
    // write_enable reads one flag; the lock stays in effect from then until
    // the write completes (dcache_if.vh). After the write completes, MEM
    // waits for lock_wait to rise before the atomic leaves.
    logic load_reserved;
    logic store_conditional;
    logic amo;
    logic reservation_match; // A valid reservation covers MEM's address.
    logic amo_read_done; // The AMO's read has completed; its write is next.
    logic amo_read_completes; // The AMO's read completes on this edge.
    logic amo_value_set; // The AMO's write data is in place after this edge.
    logic atomic_write_permit; // The locked write may run: its data or reservation check is in place.
    logic atomic_written; // The locked write has completed; waiting for lock_wait to rise.
    logic sc_checked; // The SC has checked its reservation under the lock.
    logic sc_reserved; // That check found the reservation; meaningful with sc_checked.
    logic locked_access_ready; // The lock holds and the write has not completed.
    word_t amo_loaded; // Old memory word: the AMO's write operand and its rd value.
    word_t amo_result;
    assign load_reserved = A_EXTENSION && exmem_r.control.memory.atomic && !exmem_r.control.memory.write;
    assign store_conditional = A_EXTENSION && exmem_r.control.memory.atomic && !exmem_r.control.memory.read;
    assign amo = A_EXTENSION && exmem_r.control.memory.atomic && exmem_r.control.memory.read &&
        exmem_r.control.memory.write;
    assign atomic_locked = memory_enable && (amo || (store_conditional && !(sc_checked && !sc_reserved)));
    assign locked_access_ready = !dcache.lock_wait && !atomic_written;
    assign atomic_hold = atomic_locked && !(atomic_written && dcache.lock_wait);
    assign dcache.lock = atomic_locked;
    assign dcache.defer_ready = 1'b0;
    assign dcache.access_id = 1'b0;
    assign dcache.next_enable = 1'b0;
    assign dcache.next_write = 1'b0;
    assign dcache.next_address = '0;
    assign dcache.next_size = core_memory_pkg::ACCESS_WORD;
    assign dcache.next_write_data = '0;
    assign dcache.read_enable = memory_enable && exmem_r.control.memory.read &&
        (!amo || (locked_access_ready && !amo_read_done));
    assign dcache.write_enable = memory_enable && exmem_r.control.memory.write &&
        (!(amo || store_conditional) || atomic_write_permit);
    assign amo_read_completes = amo && dcache.read_enable && dcache.hit;
    assign dcache.address = exmem_r.result.alu_out;

    generate
        if (A_EXTENSION) begin : atomics
            amo_alu amo_alu_inst(.op(exmem_r.control.memory.amo), .loaded(amo_loaded),
                .operand(exmem_r.result.store_data), .result(amo_result));

            if (AMO_ALU_CYCLES == 0) begin : direct_amo_result
                assign amo_value_set = amo_read_completes;
                assign dcache.write_data = amo && exmem_r.control.memory.amo != AMO_SWAP
                    ? amo_result : exmem_r.result.store_data;
            end
            else begin : registered_amo_result
                // MEM's store word: rs2 from EX, which AMOSWAP writes as is,
                // or an ALU AMO's result loaded on the edge after its read.
                // amo_load's terms are registers, so the late exmem_en only
                // enables the capture.
                word_t memory_write_data;
                logic amo_value_loaded; // The ALU result replaced rs2 for this AMO.
                logic amo_load; // Load the ALU result on this edge.
                assign amo_load = amo && amo_read_done && !amo_value_loaded &&
                    exmem_r.control.memory.amo != AMO_SWAP;
                assign amo_value_set = amo_load ||
                    (amo_read_completes && exmem_r.control.memory.amo == AMO_SWAP);

                always_ff @(posedge clk) begin : write_data_capture
                    if (amo_load) begin
                        memory_write_data <= amo_result;
                    end
                    else if (exmem_en) begin
                        memory_write_data <= execute_result.store_data;
                    end
                end

                always_ff @(posedge clk or negedge n_rst) begin : amo_value_flag
                    if (!n_rst) begin
                        amo_value_loaded <= 1'b0;
                    end
                    else if (exmem_en || trap_request_valid || !exmem_r.valid) begin
                        amo_value_loaded <= 1'b0;
                    end
                    else if (amo_load) begin
                        amo_value_loaded <= 1'b1;
                    end
                end
                assign dcache.write_data = memory_write_data;
            end

            // The set is RESERVATION_BYTES around the LR's word; another
            // requester's lookup names a whole bus line (dcache_if.vh). LR
            // reserves when it leaves MEM; SC clears when it leaves, whether
            // or not it wrote.
            reservation_set #(.RESERVATION_BYTES(RESERVATION_BYTES), .INVALIDATE_BYTES(coherence_pkg::LINE_BYTES)) reservation (
                .clk(clk),
                .n_rst(n_rst),
                .reserve(mem_fire && load_reserved),
                .clear(mem_fire && store_conditional),
                .invalidate(dcache.snooped),
                .invalidate_address(dcache.snooped_address),
                .address(exmem_r.result.alu_out),
                .match(reservation_match)
            );

            // The flags belong to the MEM occupant; a new occupant, an
            // emptied slot or a trap redirect clears them. No other requester
            // reaches the line while the lock holds, so the SC's check stays
            // current until its write. atomic_write_permit is high from the
            // edge that sets the AMO's write data or passes the SC's check
            // until the edge that completes the write.
            always_ff @(posedge clk or negedge n_rst) begin : atomic_progress
                if (!n_rst) begin
                    amo_read_done <= 1'b0;
                    atomic_written <= 1'b0;
                    atomic_write_permit <= 1'b0;
                    sc_checked <= 1'b0;
                    sc_reserved <= 1'b0;
                    amo_loaded <= '0;
                end
                else if (exmem_en || trap_request_valid || !exmem_r.valid) begin
                    amo_read_done <= 1'b0;
                    atomic_written <= 1'b0;
                    atomic_write_permit <= 1'b0;
                    sc_checked <= 1'b0;
                end
                else begin
                    if (amo_read_completes) begin
                        amo_read_done <= 1'b1;
                        amo_loaded <= dcache.read_data;
                    end

                    if (amo_value_set) begin
                        atomic_write_permit <= 1'b1;
                    end

                    if (store_conditional && atomic_locked && locked_access_ready && !sc_checked) begin
                        sc_checked <= 1'b1;
                        sc_reserved <= reservation_match;
                        atomic_write_permit <= reservation_match;
                    end

                    if (atomic_locked && dcache.write_enable && dcache.hit) begin
                        atomic_written <= 1'b1;
                        atomic_write_permit <= 1'b0;
                    end
                end
            end
        end
        else begin : no_atomics
            assign dcache.write_data = exmem_r.result.store_data;
            assign amo_value_set = 1'b0;
            assign atomic_write_permit = 1'b0;
            assign amo_result = '0;
            assign reservation_match = 1'b0;
            assign amo_read_done = 1'b0;
            assign atomic_written = 1'b0;
            assign sc_checked = 1'b0;
            assign sc_reserved = 1'b0;
            assign amo_loaded = '0;
        end
    endgenerate

    // WB

    // GPR and CSR writes require the fresh surviving WB occupant. Freshness
    // prevents a held payload from committing twice; the RF suppresses x0.
    always_comb begin : select_wb_result
        wb_write.value = memwb_r.writeback_value;
        wb_write.destination = memwb_r.registers.rd;
        wb_write.enable = retire_fire && memwb_r.control.writeback.write;
    end
    assign rfif.write_enable[0] = wb_write.enable;
    assign rfif.write_address[0] = wb_write.destination;
    assign rfif.write_data[0] = wb_write.value;
    assign writeback_data = wb_write.value;
    assign wb_bypass = '{available: wb_write.enable,
        destination: wb_write.destination, value: wb_write.value};
    assign wb_csr_source = csr_write_request(memwb_r, wb_fresh);
    assign csrfif.write_request = wb_csr_source;

    // The freshness bit aligns the commit edge with its WB packet.
    always_ff @(posedge clk or negedge n_rst) begin
        if (!n_rst) begin
            wb_fresh <= 1'b0;
        end
        else begin
            wb_fresh <= memwb_en;
        end
    end

    // An instruction with the SYSTEM opcode (a CSR instruction, MRET, WFI,
    // ECALL or EBREAK) leaves ID only with EX, MEM and WB empty. Every older
    // CSR write and retirement has then committed, so its CSR read, a
    // counter value and MRET's mepc and status come from the CSR file alone.
    // The opcode is matched in the registered encoding; a 16-bit parcel
    // never carries it. Interrupt-control writes also retain the younger ID
    // occupant until the committed eligibility summary can govern its issue
    // boundary. A faulting packet carries cleared controls.
    function automatic logic writes_interrupt_control(input pipeline_packet_t packet);
        return packet.valid && packet.control.csr.write &&
            packet.instruction.encoding.system.csr inside {CSR_MSTATUS, CSR_MIE, CSR_MWBERR};
    endfunction
    logic decode_system;
    assign decode_system = decode_has_instruction && ifid_r.instruction.encoding.system.opcode == SYSTEM;
    // SYSTEM also waits for background write-back errors and the release edge.
    assign decode_csr_wait = (decode_system && (idex_r.valid || exmem_r.valid || memwb_r.valid || fence_pending)) ||
        writes_interrupt_control(idex_r) || writes_interrupt_control(exmem_r) ||
        writes_interrupt_control(memwb_r);

    // IF/ID
    always_comb begin : build_ifid
        ifid_n          = '0;
        // A straddle_start lookup only buffers its parcel. A faulting lookup
        // delivers its fault whatever its word holds.
        ifid_n.valid    = !straddle_start || fetch_fault.valid;
        ifid_n.exception = fetch_fault;
        ifid_n.instruction.pc = fetch_pc;
        ifid_n.instruction.sequential_pc = fetch_compressed ? fetch_pc + 32'd2 : fetch_pc + 32'd4;
        // A faulting fetch's encoding, prediction, source use and indices
        // are don't-care: build_idex clears its controls.
        ifid_n.instruction.encoding.raw = fetch_compressed ? {16'b0, fetch_instr.raw[15:0]} : fetch_instr.raw;
        ifid_n.instruction.prediction = bpif.prediction;

        // Of the controls, IF/ID holds only the source-use flags.
        ifid_n.control.read_rs1 = fetch_reads.rs1;
        ifid_n.control.read_rs2 = fetch_reads.rs2;
        if (C_EXTENSION) begin
            ifid_n.registers = fetch_registers;
        end
    end

    // ID/EX
    always_comb begin : build_idex
        // Preserve fetch PC/PC+4/encoding/prediction. A fetch fault or this
        // stage's decode fault enters EX as an occupied packet with
        // architectural controls cleared.
        idex_n = ifid_r;
        idex_n.result.divide_magnitude = 'x;
        idex_n.result.divide_negate = 'x;
        if (!ifid_r.exception.valid) begin
            idex_n.exception = decode_fault;
        end
        idex_n.control = '0;
        idex_n.valid = ifid_r.valid && !hif.interlock && !decode_csr_wait;
        // operands is the RF snapshot; forwarding stores one-hot selections
        // for the producer locations after this packet enters EX. imm is the
        // decoded signed immediate, also used by the independent memory probe.
        idex_n.operands = '{rs1_data: rfif.read_data[0], rs2_data: rfif.read_data[1]};
        idex_n.forwarding = '{rs1: id_fif.grant_A, rs2: id_fif.grant_B};
        idex_n.imm = imm_id;
        idex_n.branch.target = ifid_r.instruction.pc + imm_id;
        idex_n.branch.target_mismatch = idex_n.branch.target != ifid_r.instruction.prediction.target;
        idex_n.registers = decoded_registers;

        // Pure payload preparation runs in parallel with dependency checks.
        // Blocked instructions are invalid, so their payload need not become NOP
        // data. Keep only architectural controls behind the hazard mask.
        // expected_result folds predicted direction and branch inversion into
        // the expected raw comparator result. static_error flags invalid
        // prediction encodings or a predicted-taken PC-relative target mismatch.
        idex_n.branch.expected_result =
            ifid_r.instruction.prediction.action[0] ^ decode_control.branch.invert;
        idex_n.branch.static_error =
            ifid_r.instruction.prediction.action[1] ||
            (ifid_r.instruction.prediction.action[0] && idex_n.branch.target_mismatch);

        // ID captures the CSR read; EX resolves pending writes from it.
        idex_n.result.csr.read_data = csrfif.read_response;
        idex_n.result.csr.write_data = decode_control.csr.immediate
            ? {{(WORD_W-REG_W){1'b0}}, ifid_r.instruction.encoding.system.rs1}
            : rfif.read_data[0];
        if (!hif.interlock && !ifid_r.exception.valid) begin
            idex_n.control = decode_control;
            // ID/EX loads only when an occupied EX divide transfers, so this
            // divide follows it directly. An rd outside rs1/rs2 keeps the
            // operand values equal. The comparison feeds only this payload
            // bit, which keeps it off the ID/EX and IF/ID enable paths.
            idex_n.control.divide_reuse = decode_control.writeback.source == DIV_OUT &&
                idex_r.valid && idex_r.control.writeback.source == DIV_OUT &&
                decode_control.divide[0] == idex_r.control.divide[0] &&
                decoded_registers.rs1 == idex_r.registers.rs1 &&
                decoded_registers.rs2 == idex_r.registers.rs2 &&
                idex_r.registers.rd != decoded_registers.rs1 &&
                idex_r.registers.rd != decoded_registers.rs2;
        end
    end

    // Stage-owned results: everything else is carried by the packet copy.
    always_comb begin : build_exmem
        exmem_n = idex_r;
        exmem_n.valid = idex_r.valid && !irq_hold && !divide_hold && !fence_hold_ex;
        // A faulting instruction keeps occupancy so MEM takes its trap, with
        // controls cleared so it makes no access, writes nothing and supplies
        // no forwarded result.
        exmem_n.exception = execute_fault;
        if (execute_fault.valid) begin
            exmem_n.control = '0;
        end
        // result carries ALU address/value, resolved store operand, CSR values
        // and the divider transfer magnitude/sign. operands preserves resolved
        // source data; branch action/target records control flow for retirement.
        exmem_n.result = execute_result;
        exmem_n.operands = resolved_operands;

        // MEM forwards and writes back this value for every source except
        // MEM_DATA, MUL_OUT and DIV_OUT, which build_memwb replaces.
        case (idex_r.control.writeback.source)
            R_IMMEDIATE: begin
                exmem_n.writeback_value = idex_r.imm;
            end

            RETURN_ADDRESS: begin
                exmem_n.writeback_value = idex_r.instruction.sequential_pc;
            end

            CSR: begin
                exmem_n.writeback_value = execute_result.csr.read_data;
            end

            default: begin
                exmem_n.writeback_value = execute_result.alu_out;
            end
        endcase
        exmem_n.branch.target = branch_target_ex;
        exmem_n.branch.action = bctif.pcSRC;
        if (idex_r.control.mret) begin
            exmem_n.branch.target = csrfif.mepc_value;
            exmem_n.branch.action = BRANCH;
        end
    end

    always_comb begin : build_memwb
        memwb_n = exmem_r;
        memwb_n.result.divide_magnitude = 'x;
        memwb_n.result.divide_negate = 'x;
        // A faulting instruction never enters WB.
        memwb_n.exception = '0;
        memwb_n.valid = exmem_r.valid && !exmem_exception.valid;

        // Select before MEM/WB so WB forwarding starts at the value register.
        // Other sources keep the result build_exmem selected in EX.
        case (exmem_r.control.writeback.source)
            // An AMO returns its old word; an SC returns 0 when it wrote.
            MEM_DATA: begin
                if (amo) begin
                    memwb_n.writeback_value = amo_loaded;
                end
                else if (store_conditional) begin
                    memwb_n.writeback_value = {31'b0, !atomic_written};
                end
                else begin
                    memwb_n.writeback_value = completed_load;
                end
            end

            MUL_OUT: begin
                memwb_n.writeback_value = multiply_result;
            end

            // Sign correction uses only the held EX/MEM payload.
            DIV_OUT: begin
                memwb_n.writeback_value = exmem_r.result.divide_negate
                    ? -exmem_r.result.divide_magnitude : exmem_r.result.divide_magnitude;
            end

            default: begin
                memwb_n.writeback_value = exmem_r.writeback_value;
            end
        endcase
    end

    // Backpressure ownership: I-cache readiness gates IF/ID occupancy and the PC only, so
    // older stages drain on a fetch miss. The hazard unit holds IF/ID and bubbles
    // ID/EX for load/multiply/divide-use dependencies. An iterating divide holds
    // EX and occupied decode; reuse and zero divisors permit capture transfer.
    // MEM data waits, FENCE.I and a faulted MEM occupant also hold EX and decode;
    // WB drains independently. Interrupt entry holds EX while MEM/WB drain.
    // Ready describes destination capacity; fire consumes an occupied packet
    // exactly once. Early payload enables are separate from late valid actions.
    assign data_request_active = dcache.read_enable || dcache.write_enable;
    assign mem_stall = (data_request_active && !dcache.hit) || atomic_hold ||
        (fence_i_in_mem && fence_state != FENCE_DONE);
    assign mem_fire_without_data = exmem_r.valid && !(fence_i_in_mem && fence_state != FENCE_DONE) &&
        !exmem_exception.valid;
    assign front_end_stop = dcache.halt ||
        fence_i_in_ex || fence_i_in_mem || mret_hold;
    assign fetch_ready = icache.hit || icache.access_fault;

    // dcache.hit is the last input to backpressure, and only mem_ready and
    // mem_fire depend on it. Every other flow signal is evaluated for both
    // MEM readiness values from early terms, and mem_ready selects one case
    // at the final gate; keep stops synthesis from rebuilding a chain of
    // ready signals behind it.
    typedef struct packed {
        logic ex_ready;
        logic ex_fire;
        logic decode_advance;
        logic ifid_ready;
        logic ifid_en;
        logic ifid_payload_en;
        logic redirect_ex;
        logic pc_timing_en;
        stage_action_t ifid_action;
        stage_action_t idex_action;
        stage_action_t exmem_action;
        stage_action_t memwb_action;
    } flow_t;

    // Every instruction that branch_mispredict can flag: JALR, a branch or
    // jump, or any instruction fetched with a taken or invalid prediction.
    logic ex_may_redirect;
    assign ex_may_redirect = idex_r.control.is_jalr || idex_r.control.branch.kind != CMP_NONE ||
        idex_r.control.branch.unconditional || idex_r.instruction.prediction.action != CONTINUE;

    // Stage actions on one edge, lowest priority first; each row overrides
    // the actions of the rows above it:
    //   accept/stall  ID/EX (when ex_ready) and EX/MEM (when MEM is ready)
    //                 LOAD their *_n packet, or INVALIDATE when it is a
    //                 bubble; otherwise they HOLD. IF/ID LOADs or
    //                 INVALIDATEs only on an accepted fetch (ifid_en), else
    //                 INVALIDATEs when decode takes its packet, else HOLDs.
    //   squash        front_end_squash (an advancing EX redirect or
    //                 fence_resume) INVALIDATEs IF/ID and ID/EX.
    //                 front_end_stop or wfi_hold INVALIDATEs IF/ID, and
    //                 ID/EX's replacement when EX is ready.
    //   mret          mret_request_valid (WB's MRET commit edge) INVALIDATEs
    //                 IF/ID and ID/EX, and EX/MEM when MEM is ready.
    //   trap          trap_request_valid (register_trap_request) INVALIDATEs
    //                 IF/ID, ID/EX and EX/MEM.
    // MEM/WB follows only the accept row and never holds. n_rst clears every
    // occupancy asynchronously. INVALIDATE suppresses the packet's memory,
    // GPR and CSR effects and its normal retirement report; a payload may
    // still load behind the cleared valid bit.
    function automatic flow_t flow_for(input logic mem_ready_value);
        flow_t flow;
        logic front_end_squash_value;
        flow.ex_ready = mem_ready_value && !fence_i_in_mem && !fence_hold_ex &&
            !irq_hold && !divide_hold;
        flow.ex_fire = idex_r.valid && flow.ex_ready;
        flow.decode_advance = flow.ex_ready && ifid_r.valid && !front_end_stop && !wfi_hold &&
            !decode_csr_wait;
        flow.ifid_ready = !ifid_r.valid || (flow.decode_advance && !hif.interlock);

        // fetch_ready includes a faulting response, which enters IF/ID as
        // an occupied packet.
        flow.ifid_en = fetch_ready && flow.ifid_ready && !front_end_stop && !wfi_hold &&
            !trap_request_valid && !irq_hold;

        // Capture on early capacity; fetch readiness and redirects affect
        // occupancy only, keeping the I-cache tag compare off the wide
        // payload enable. A fetch miss captures an unoccupied slot. An
        // occupied decode slot waits until EX permits divide transfer.
        // Empty decode may capture independently so payload and occupancy
        // stay aligned.
        flow.ifid_payload_en = !irq_hold && !wfi_hold && (!ifid_r.valid ||
            (flow.ex_ready && !decode_csr_wait && !hif.interlock));

        // Only an advancing EX branch redirects. Any advancing instruction
        // that could redirect loads the PC, so the misprediction compare
        // reaches only select_next_pc.
        flow.redirect_ex = flow.ex_fire && branch_mispredict;
        flow.pc_timing_en = (flow.ex_fire && ex_may_redirect) || flow.ifid_en;

        // Stage actions follow the priority above this function, using this
        // case's copy of front_end_squash.
        front_end_squash_value = flow.redirect_ex || fence_resume;
        flow.ifid_action = STAGE_HOLD;
        if (flow.ifid_en) begin
            flow.ifid_action = ifid_n.valid ? STAGE_LOAD : STAGE_INVALIDATE;
        end
        else if (flow.decode_advance && !hif.interlock) begin
            flow.ifid_action = STAGE_INVALIDATE;
        end
        if (front_end_squash_value || front_end_stop || wfi_hold) begin
            flow.ifid_action = STAGE_INVALIDATE;
        end
        flow.idex_action = STAGE_HOLD;
        if (flow.ex_ready) begin
            flow.idex_action = idex_n.valid ? STAGE_LOAD : STAGE_INVALIDATE;
        end

        // An EX FENCE.I or WFI survives backpressure until its packet advances.
        // Invalidate only its replacement on that transfer.
        if (front_end_squash_value || ((front_end_stop || wfi_hold) && flow.ex_ready)) begin
            flow.idex_action = STAGE_INVALIDATE;
        end
        flow.exmem_action = STAGE_HOLD;
        if (mem_ready_value) begin
            flow.exmem_action = exmem_n.valid ? STAGE_LOAD : STAGE_INVALIDATE;
        end

        // WB never waits for fetch or memory; its occupant commits once.
        flow.memwb_action = exmem_r.valid && mem_ready_value && memwb_n.valid ? STAGE_LOAD : STAGE_INVALIDATE;

        // The registered return or trap request empties every younger slot,
        // including a replacement captured on this edge. A trap's faulting
        // instruction is the MEM occupant; an interrupt finds MEM empty.
        // WB keeps its normal action.
        if (mret_request_valid) begin
            flow.ifid_action = STAGE_INVALIDATE;
            flow.idex_action = STAGE_INVALIDATE;
            if (mem_ready_value) begin
                flow.exmem_action = STAGE_INVALIDATE;
            end
        end
        if (trap_request_valid) begin
            flow.ifid_action = STAGE_INVALIDATE;
            flow.idex_action = STAGE_INVALIDATE;
            flow.exmem_action = STAGE_INVALIDATE;
        end
        return flow;
    endfunction

    (* keep = "true" *) logic mem_ready_without_hit; // MEM is empty or leaves without a data completion.
    (* keep = "true" *) logic mem_ready_on_hit; // MEM leaves exactly when its data access hits.
    // Indexed by mem_ready.
    (* keep = "true" *) flow_t [1:0] flow_cases;
    flow_t flow;
    // A locked atomic leaves only without an enabled access, after its write
    // has reached the line; its hits complete accesses, not the instruction.
    assign mem_ready_without_hit = !exmem_r.valid ||
        (mem_fire_without_data && !data_request_active && !atomic_hold);
    assign mem_ready_on_hit = mem_fire_without_data && data_request_active && !atomic_locked;
    assign mem_ready = mem_ready_without_hit || (mem_ready_on_hit && dcache.hit);
    assign mem_fire = (mem_fire_without_data && !data_request_active && !atomic_hold) ||
        (mem_ready_on_hit && dcache.hit);
    // always_comb, unlike a continuous assignment, also responds to the
    // signals flow_for reads directly.
    always_comb begin : flow_case_values
        flow_cases[0] = flow_for(1'b0);
        flow_cases[1] = flow_for(1'b1);
    end
    assign flow = mem_ready ? flow_cases[1] : flow_cases[0];
    assign ex_ready = flow.ex_ready;
    assign ex_fire = flow.ex_fire;
    assign decode_advance = flow.decode_advance;
    assign ifid_en = flow.ifid_en;
    assign redirect_ex = flow.redirect_ex;

    // dcache_if.vh: the cache takes a probe only when MEM's access, if any,
    // completes with hit. The probe is EX's advance in the case where MEM
    // leaves, so it needs neither dcache.hit nor mem_ready. A misaligned
    // access, or an atomic outside installed RAM, traps in MEM without a
    // request, so it prepares none.
    assign dcache.probe_accept = flow_cases[1].ex_fire && (mem_ready_without_hit || mem_ready_on_hit) &&
        (idex_r.control.memory.read || idex_r.control.memory.write) && !address_misaligned &&
        !atomic_address_fault;

    // The wide capture enables select on dcache.hit directly, between values
    // prepared for both hit results, so the hit reaches each register group
    // through one gate. They equal the flow selection above; keep stops
    // synthesis from rebuilding them behind mem_ready.
    typedef struct packed {
        logic mem_ready;
        logic ex_ready;
        logic ifid_payload_en;
        logic pc_timing_en;
    } capture_enables_t;
    (* keep = "true" *) capture_enables_t capture_on_hit; // MEM's access, if any, hits.
    (* keep = "true" *) capture_enables_t capture_on_miss; // MEM's access does not hit.
    always_comb begin : prepare_capture_enables
        capture_on_hit.mem_ready = mem_ready_without_hit || mem_ready_on_hit;
        capture_on_miss.mem_ready = mem_ready_without_hit;
        capture_on_hit.ex_ready = capture_on_hit.mem_ready && flow_cases[1].ex_ready;
        capture_on_miss.ex_ready = capture_on_miss.mem_ready && flow_cases[1].ex_ready;
        capture_on_hit.ifid_payload_en = capture_on_hit.mem_ready
            ? flow_cases[1].ifid_payload_en : flow_cases[0].ifid_payload_en;
        capture_on_miss.ifid_payload_en = capture_on_miss.mem_ready
            ? flow_cases[1].ifid_payload_en : flow_cases[0].ifid_payload_en;
        capture_on_hit.pc_timing_en = capture_on_hit.mem_ready
            ? flow_cases[1].pc_timing_en : flow_cases[0].pc_timing_en;
        capture_on_miss.pc_timing_en = capture_on_miss.mem_ready
            ? flow_cases[1].pc_timing_en : flow_cases[0].pc_timing_en;
    end
    // Conditional operators, like the flow selection, keep a result defined
    // when both cases agree.
    assign exmem_en = dcache.hit ? capture_on_hit.mem_ready : capture_on_miss.mem_ready;
    assign idex_en = dcache.hit ? capture_on_hit.ex_ready : capture_on_miss.ex_ready;
    assign ifid_payload_en = dcache.hit ? capture_on_hit.ifid_payload_en : capture_on_miss.ifid_payload_en;
    assign pc_timing_en = dcache.hit ? capture_on_hit.pc_timing_en : capture_on_miss.pc_timing_en;

    // A completed FENCE.I squashes the front end before fetching its
    // sequential successor again.
    assign front_end_squash = redirect_ex || fence_resume;
    assign memwb_en = mem_fire;

    // Stage actions of the selected mem_ready case; their priority is above
    // flow_for.
    assign ifid_action = flow.ifid_action;
    assign idex_action = flow.idex_action;
    assign exmem_action = flow.exmem_action;
    assign memwb_action = flow.memwb_action;

    // PC priority: n_rst (PC_INIT) > trap_request_valid (mtvec, including
    // interrupts) > mret_request_valid (the mepc the return read in EX) >
    // fence_resume or wfi_start (MEM's sequential_pc) > next_pc, which
    // select_next_pc orders as EX recovery > held PC > prediction >
    // sequential successor and which loads only with pc_timing_en.
    // A sleeping WFI holds its saved PC+4 until wake enables fetch or IRQ entry.
    // pc_load needs neither the misprediction compare nor the PC value;
    // select_next_pc chooses recovery, prediction or the held PC.
    // fetch_sequential and fetch_hold name the select_next_pc leg that a load
    // takes, so the C fetch state follows pc.
    word_t pc_load_value;
    logic pc_redirect; // A registered trap, MRET, fence or WFI target replaces next_pc
    assign pc_redirect = trap_request_valid || mret_request_valid || fence_resume || wfi_start;
    assign pc_load = pc_redirect || pc_timing_en;
    assign fetch_hold = !pc_redirect && !branch_mispredict && (!ifid_en || fetch_fault.valid);
    assign fetch_sequential = !pc_redirect && !branch_mispredict && ifid_en && !fetch_fault.valid &&
        !predicted_taken;

    always_comb begin : select_pc_load
        if (trap_request_valid) begin
            pc_load_value = csrfif.mtvec_value;
        end
        else if (mret_request_valid) begin
            pc_load_value = mret_request_target;
        end
        else if (fence_resume || wfi_start) begin
            pc_load_value = exmem_r.instruction.sequential_pc;
        end
        else begin
            pc_load_value = next_pc;
        end
    end

    always_ff @(posedge clk or negedge n_rst) begin : pc_ffs
        if (!n_rst) begin
            pc <= PC_INIT;
        end
        else if (pc_load) begin
            pc <= pc_load_value;
        end
    end

    // Reset/kill touch occupancy only. Unoccupied payloads are don't-care and
    // all their architectural effects are masked by valid at the consumers.
    pipeline_register ifid_boundary (
        .clk(clk), .n_rst(n_rst), .load_enable(ifid_payload_en),
        .action(ifid_action), .packet_in(ifid_n), .packet_out(ifid_r)
);

    always_comb begin
        idex_r = idex_payload;
        idex_r.valid = idex_occupied;
    end

    // Occupancy masks this payload through reset. Keeping its capture outside
    // the reset branch keeps n_rst off wide payload enables and data paths.
    always_ff @(posedge clk) begin : idex_payload_capture
        if (idex_en) begin
            idex_payload <= idex_n;
        end
        else begin
            // A held EX packet captures departing bypass values before its
            // producers leave MEM/WB, then uses those saved values on advance.
            idex_payload.operands <= resolved_operands;
            idex_payload.forwarding.rs1 <= '{saved: 1'b1, memory: '0, writeback: '0};
            idex_payload.forwarding.rs2 <= '{saved: 1'b1, memory: '0, writeback: '0};
        end
    end

    always_ff @(posedge clk or negedge n_rst) begin : idex_boundary
        if (!n_rst) begin
            idex_occupied <= 1'b0;
        end
        else begin
            case (idex_action)
                STAGE_LOAD: begin
                    idex_occupied <= 1'b1;
                end

                STAGE_INVALIDATE: begin
                    idex_occupied <= 1'b0;
                end

                default: begin
                end
            endcase
        end
    end
    pipeline_register exmem_boundary (
        .clk(clk), .n_rst(n_rst), .load_enable(exmem_en),
        .action(exmem_action), .packet_in(exmem_n), .packet_out(exmem_r)
);
    pipeline_register memwb_boundary (
        .clk(clk), .n_rst(n_rst), .load_enable(memwb_en),
        .action(memwb_action), .packet_in(memwb_n), .packet_out(memwb_r)
);

`ifdef PRISM_RETIREMENT_RECORDS
    // The fault packet holds in MEM through the CSR entry edge. An interrupt
    // or a failed instruction fetch supplies no instruction encoding.
    logic trap_without_instruction;
    word_t trap_report_instruction;
    assign trap_without_instruction = trap_request_cause[31] ||
        trap_request_cause == trap_causes_pkg::INSTRUCTION_ACCESS_FAULT ||
        |trap_request_pc[PC_ZERO_BITS-1:0];
    assign trap_report_instruction = trap_without_instruction ? 32'b0 : exmem_r.instruction.encoding.raw;
    datapath_reporter retirement_reporter (
        .clk(clk), .n_rst(n_rst), .wb_advance(memwb_en), .wb_commit(retire_fire),
        .trap_enter(csrfif.trap_enter), .exmem_release(exmem_action != STAGE_HOLD),
        .trap_pc({trap_request_pc[31:PC_ZERO_BITS], PC_ZERO_BITS'(0)}),
        .trap_instruction(trap_report_instruction), .trap_target(pc_load_value),
        .trap_cause(trap_request_cause),
        .terminal_wfi(finish_on_wfi && memwb_r.control.wfi && !(|csrfif.mie_value)),
        .exmem(exmem_r), .memwb(memwb_r),
        .memory_read_ready(data_complete && dcache.read_enable),
        .memory_write_ready(data_complete && dcache.write_enable),
        .memory_result(dcache.read_data), .memory_write_data(dcache.write_data),
        .wb_data(writeback_data),
        .retired(retired)
    );
`else
    assign retired = '0;
`endif

    // Terminal status latches when the opt-in masked-WFI stop is detected. The
    // cache then scans dirty lines and remains halted until reset; core_tile
    // also waits for the I-channel drain before flushed.
    always_ff @(posedge clk or negedge n_rst) begin
        if (!n_rst) begin
            dcache.halt <= 1'b0;
        end
        else if (verification_wfi_stop) begin
            dcache.halt <= 1'b1;
        end
    end
`ifndef SYNTHESIS

    // A speculative probe would overwrite the data snapshot during a clean.
    always @(posedge clk) begin
        if (n_rst && dcache.clean) begin
            assert (!(dcache.probe_accept || data_request_active || dcache.lock || dcache.halt))
            else begin
                $fatal(1, "Data port used during fence maintenance");
            end
        end
    end

    // The capture enables equal the flow selection they replicate.
    always @(posedge clk) if (n_rst) begin
        assert (exmem_en === mem_ready && idex_en === flow.ex_ready &&
            ifid_payload_en === flow.ifid_payload_en && pc_timing_en === flow.pc_timing_en)
        else begin
            $fatal(1, "Capture enables differ from the flow selection");
        end
    end
`endif
endmodule
