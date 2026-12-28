`include "icache_if.vh"
`include "dcache_if.vh"
`include "control_if.vh"
`include "register_file_if.vh"
`include "alu_if.vh"
`include "csr_file_if.vh"
`include "datapath_report_if.vh"
`include "coherence_pkg.vh"
`include "memory_map_pkg.vh"
`include "compressed_pkg.vh"
`include "trap_causes_pkg.vh"

// Single-cycle RV32 datapath. PC_INIT sets reset PC; HART_ID
// supplies mhartid. Architectural updates use posedge clk; n_rst clears state
// asynchronously. See icache_if.vh/dcache_if.vh for held memory requests.
// With C, a 32-bit instruction at pc[1] = 1 needs two fetch completions.
// halted latches on a FINISH_ON_WFI simulation stop until reset;
// invalidate_instruction is high for the cycle in which FENCE.I retires.
// With A_EXTENSION, LR/SC track cache snoops and SC checks its reservation under
// a line lock. An AMO holds that lock across its read and write.
// report publishes the committed retirement or trap on the rising edge. A build
// without PRISM_RETIREMENT_RECORDS (datapath_report_pkg.vh) ties it to zero.
module datapath #(
    parameter logic [31:0] PC_INIT = 0,
    parameter logic [31:0] HART_ID = 0
)(
    input logic clk,
    input logic n_rst,
    icache_if.hart fetch,
    dcache_if.hart data,
    datapath_report_if.producer report,
    input logic soft_irq,
    input logic timer_irq,
    input logic external_irq,
    output logic halted,
    output logic invalidate_instruction
);
    import riscv_pkg::*;
    import core_uarch_pkg::*;
    import control_types_pkg::*;
    import trap_causes_pkg::*;
    control_if ctif(); // only ctif.control is driven
    control_if full_ctif(); // control's decode of a 32-bit instruction
    register_file_if #(
        .REGISTER_COUNT(REGISTER_COUNT),
        .DATA_WIDTH(WORD_W),
        .ADDRESS_WIDTH(REG_W)
    ) rfif();
    alu_if aluif();
    csr_file_if csrfif();
    control control(full_ctif);
    register_file #(
        .REGISTER_COUNT(REGISTER_COUNT),
        .DATA_WIDTH(WORD_W),
        .ADDRESS_WIDTH(REG_W),
        .CONSTANT_MASK(REGISTER_COUNT'(1)), // x0 keeps its configuration zero.
        .RESET_MODE("none"),
        .INIT_RAM_CONSTANTS(1'b1)
    ) registerFile(.clk(clk), .n_rst(n_rst), .rfif(rfif));
    alu alu(aluif);
    word_t instruction; // raw: 32 bits, or a 16-bit parcel zero-extended
    word_t fetched_instruction;
    logic compressed;
    compressed_pkg::compressed_decode_t compressed_fields;
    decode_control_t compressed_decode; // control's decode of the parcel's expansion
    regidx_t compressed_rs1;
    regidx_t compressed_rs2;
    regidx_t compressed_rd;
    word_t compressed_imm;
    logic [2:0] compressed_branch_condition;
    logic compressed_conditional_branch;
    word_t full_imm; // imm_gen's immediate of a 32-bit instruction
    logic [2:0] branch_condition; // B-type funct3 for branch_control
    logic conditional_branch; // with pc_src BRANCH: redirect only when taken
    logic [15:0] fetch_parcel; // halfword of the fetch word at pc[1]
    logic straddle_start; // the fetch word holds only a 32-bit instruction's low half
    logic straddle_pending; // straddle_low holds that half; fetch reads the next word
    logic [15:0] straddle_low;
    word_t fetch_fault_address;
    word_t pc;
    logic [31:PC_ZERO_BITS] pc_stored; // storage omits the alignment bits
    word_t sequential_pc; // pc+2 after a 16-bit instruction, pc+4 otherwise
    word_t next_pc;
    word_t imm;
    word_t writeback;
    word_t load_value;
    word_t exception_cause;
    word_t exception_value;
    word_t trap_target;
    logic branch_taken;
    logic instruction_active; // fetch has started; defer IRQ until retirement/trap
    logic sleeping; // WFI has retired; locally enabled pending IRQ wakes it
    // Set by the first clk edge after reset releases. The register RAM accepts
    // writes in reset, so a fetch answered at once would execute the instruction
    // at PC_INIT there.
    logic running;
    logic interrupt_take;
    logic exception_valid;
    logic retire; // successful instruction boundary; enables GPR/CSR effects
    logic memory_op;
    logic instruction_valid;
    word_t held_instruction;
    logic instruction_held; // retains decode while fetch is disabled for data or maintenance
    logic memory_prepared; // the held address has completed its cache probe edge
    word_t memory_address;
    word_t memory_write_data;
    access_size_t memory_size;
    logic memory_read;
    logic memory_write;
    logic fence_request;
    word_t access_address; // rs1 for atomics, otherwise the ALU's base+offset sum
    word_t access_write_data;
    logic access_read; // the next access of this instruction reads
    logic access_write; // the next access of this instruction writes
    logic memory_access; // the instruction issues data accesses
    logic memory_complete; // The last access and any required lock drain complete.
    word_t memory_result; // rd value of a memory instruction before load extension
    logic load_reserved;
    logic store_conditional;
    logic amo;
    logic amo_read_done; // the AMO's read has completed; its write is next
    word_t amo_loaded; // the AMO's old memory value, written to rd at retirement
    logic reservation_match; // a valid reservation contains rs1, the atomic address
    logic store_conditional_fail; // SC without a reservation: no access, rd = 1
    logic locked_atomic; // SC and AMO require a line lock for their accesses.
    logic lock_ready; // The first locked access may be prepared.
    logic sc_check; // the cache holds the line and pending snoops have reached the reservation
    // Capture the address before requesting the lock, prepare accesses after
    // the grant, and wait for the completed write to reach the line.
    typedef enum logic [1:0] {
        LOCK_IDLE,
        LOCK_WAIT,
        LOCK_ACCESS,
        LOCK_DRAIN
    } lock_state_t;
    lock_state_t lock_state;
    typedef enum logic [2:0] {
        FENCE_IDLE,
        FENCE_CLEAN,
        FENCE_INVALIDATE,
        FENCE_RELEASE
    } fence_state_t;
    fence_state_t fence_state;
    logic verification_wfi_stop;
`ifndef SYNTHESIS

    // Opt-in correctness-run convention; ordinary firmware WFI stays resumable.
    bit finish_on_wfi;

    initial finish_on_wfi = $test$plusargs("FINISH_ON_WFI");
    assign verification_wfi_stop = finish_on_wfi && ctif.control.wfi && !(|csrfif.mie);
`else
    assign verification_wfi_stop = 1'b0;
`endif
    if (PC_INIT[PC_ZERO_BITS-1:0] != 0) begin : misaligned_reset_pc
        $error("PC_INIT=%0h must be %0d-byte aligned", PC_INIT, 1 << PC_ZERO_BITS);
    end

    assign pc = {pc_stored, PC_ZERO_BITS'(0)};
    imm_gen img(instruction, full_imm);
    branch_control branch_control(branch_condition, aluif.zero, aluif.neg, aluif.overflow, branch_taken);
    csr_file #(.HART_ID(HART_ID)) csr(.clk(clk), .n_rst(n_rst), .soft_irq(soft_irq),
        .timer_irq(timer_irq), .external_irq(external_irq),
        .writeback_failed(data.writeback_failed),
        .writeback_failed_line(data.writeback_failed_line), .csrfif(csrfif));
    // The fetch word holds the parcel at pc[1]. A 32-bit instruction at
    // pc[1] = 1 straddles two words: the first completion captures its low
    // half and fetch then reads the next word. pc[1] is zero without C.
    assign fetch_parcel = pc[1] ? fetch.read_data[31:16] : fetch.read_data[15:0];
    assign straddle_start = C_EXTENSION && pc[1] && !straddle_pending && fetch_parcel[1:0] == 2'b11;

    always_comb begin : fetch_alignment
        if (straddle_pending) begin
            fetched_instruction = {fetch.read_data[15:0], straddle_low};
        end
        else if (C_EXTENSION && fetch_parcel[1:0] != 2'b11) begin
            fetched_instruction = {16'b0, fetch_parcel};
        end
        else begin
            fetched_instruction = fetch.read_data;
        end
    end

    assign instruction = instruction_held ? held_instruction : fetched_instruction;
    assign compressed = C_EXTENSION && instruction[1:0] != 2'b11;

    // compressed_control decodes the parcel beside control; compressed
    // selects its outputs for every decode consumer. A core without C has no
    // compressed_control, and compressed is constant zero.
    generate
        if (C_EXTENSION) begin : parcel_decode
            compressed_control #(.E_EXTENSION(E_EXTENSION)) compressed_control(
                .parcel(instruction[15:0]), .decode(compressed_fields));
        end
        else begin : word_decode
            assign compressed_fields = '0;
        end
    endgenerate
    assign compressed_rs1 = compressed_fields.rs1;
    assign compressed_rs2 = compressed_fields.rs2;
    assign compressed_rd = compressed_fields.rd;
    assign compressed_imm = compressed_fields.imm;
    assign compressed_branch_condition = compressed_fields.funct3;
    assign compressed_conditional_branch = compressed_fields.opcode == compressed_pkg::COMPRESSED_BRANCH;

    // Each expansion opcode sets the controls control gives that expansion.
    // funct3 and bit 30 name the ALU operation of OP and OP-IMM; the other
    // opcodes set ADD, and branches compare with the ALU's SUB flags.
    always_comb begin : map_compressed
        compressed_decode = '0;
        compressed_decode.reg_src = ALU_OUT;
        compressed_decode.pc_src = CONTINUE;
        compressed_decode.size = ACCESS_WORD;
        case (compressed_fields.funct3)
            3'b001: begin
                compressed_decode.alu_op = ALU_SLL;
            end

            3'b100: begin
                compressed_decode.alu_op = ALU_XOR;
            end

            3'b101: begin
                compressed_decode.alu_op = compressed_fields.alternate ? ALU_SRA : ALU_SRL;
            end

            3'b110: begin
                compressed_decode.alu_op = ALU_OR;
            end

            3'b111: begin
                compressed_decode.alu_op = ALU_AND;
            end

            default: begin
                compressed_decode.alu_op = compressed_fields.alternate ? ALU_SUB : ALU_ADD;
            end
        endcase
        if (compressed_fields.illegal) begin
            compressed_decode.illegal = 1'b1;
        end
        else if (compressed_fields.ebreak) begin
            compressed_decode.ebreak = 1'b1;
        end
        else begin
            case (compressed_fields.opcode)
                compressed_pkg::COMPRESSED_OP_IMM: begin
                    compressed_decode.reg_write = 1'b1;
                    compressed_decode.alu_src_b_imm = 1'b1;
                end

                compressed_pkg::COMPRESSED_OP: begin
                    compressed_decode.reg_write = 1'b1;
                end

                compressed_pkg::COMPRESSED_LUI: begin
                    compressed_decode.alu_op = ALU_ADD;
                    compressed_decode.reg_write = 1'b1;
                    compressed_decode.reg_src = R_IMMEDIATE;
                end

                compressed_pkg::COMPRESSED_LOAD: begin
                    compressed_decode.alu_op = ALU_ADD;
                    compressed_decode.reg_write = 1'b1;
                    compressed_decode.reg_src = MEM_DATA;
                    compressed_decode.alu_src_b_imm = 1'b1;
                    compressed_decode.mem_read = 1'b1;
                end

                compressed_pkg::COMPRESSED_STORE: begin
                    compressed_decode.alu_op = ALU_ADD;
                    compressed_decode.alu_src_b_imm = 1'b1;
                    compressed_decode.mem_write = 1'b1;
                end

                compressed_pkg::COMPRESSED_JAL: begin
                    compressed_decode.alu_op = ALU_ADD;
                    compressed_decode.reg_write = 1'b1;
                    compressed_decode.reg_src = RETURN_ADDRESS;
                    compressed_decode.pc_src = BRANCH;
                end

                compressed_pkg::COMPRESSED_JALR: begin
                    compressed_decode.alu_op = ALU_ADD;
                    compressed_decode.reg_write = 1'b1;
                    compressed_decode.reg_src = RETURN_ADDRESS;
                    compressed_decode.alu_src_b_imm = 1'b1;
                    compressed_decode.pc_src = PC_JALR;
                end

                default: begin
                    compressed_decode.alu_op = ALU_SUB;
                    compressed_decode.pc_src = BRANCH;
                end
            endcase
        end
    end
    assign full_ctif.instruction = instruction;
    // ctif carries the selected decode for every ctif.control reader.
    assign ctif.control = compressed ? compressed_decode : full_ctif.control;
    assign rfif.read_address[0] = compressed ? compressed_rs1 : instruction[19:15];
    assign rfif.read_address[1] = compressed ? compressed_rs2 : instruction[24:20];
    assign rfif.write_address[0] = compressed ? compressed_rd : instruction[11:7];
    assign imm = compressed ? compressed_imm : full_imm;
    assign branch_condition = compressed ? compressed_branch_condition : instruction[14:12];
    assign conditional_branch = compressed ? compressed_conditional_branch : instruction[6:0] == 7'h63;
    assign rfif.write_data[0] = writeback;
    assign rfif.write_enable[0] = retire && ctif.control.reg_write;
    assign aluif.op = ctif.control.alu_op;
    // An AMO's ALU operation combines its old memory value with rs2. Atomics
    // take their address from rs1, so the ALU computes no address for them.
    always_comb begin : alu_port_a
        if (ctif.control.atomic) begin
            aluif.port_a = amo_loaded;
        end
        else if (ctif.control.alu_src_a_pc) begin
            aluif.port_a = pc;
        end
        else begin
            aluif.port_a = rfif.read_data[0];
        end
    end
    assign aluif.port_b = ctif.control.alu_src_b_imm ? imm : rfif.read_data[1];

    assign sequential_pc = pc + (compressed ? 32'd2 : 32'd4);

    // Sequential PC is overridden by a taken branch/JAL, then JALR. MRET
    // selects mepc. Trap redirection wins at the clocked boundary.
    always_comb begin : pc_mux
        next_pc = sequential_pc;
        case (ctif.control.pc_src)
            // A jump always redirects; a conditional branch only when taken.
            BRANCH: begin
                if (!conditional_branch || branch_taken) begin
                    next_pc = pc + imm;
                end
            end

            PC_JALR: begin
                next_pc = aluif.port_out & 32'hfffffffe;
            end

            default: begin
                ;
            end
        endcase
        if (ctif.control.mret) begin
            next_pc = csrfif.mepc;
        end
    end

    // Atomics are word accesses. An AMO returns the value its read captured;
    // SC returns 0 when it writes and 1 when it fails.
    always_comb begin : memory_result_select
        if (amo) begin
            memory_result = amo_loaded;
        end
        else if (store_conditional) begin
            memory_result = {31'b0, store_conditional_fail};
        end
        else begin
            memory_result = data.read_data;
        end
    end

    // The memory path right-justifies subwords; only this mux sign-extends.
    always_comb begin : load_extension
        case (ctif.control.size)
            ACCESS_BYTE: begin
                load_value = ctif.control.load_unsigned ? {24'b0,memory_result[7:0]} : {{24{memory_result[7]}},memory_result[7:0]};
            end

            ACCESS_HALF: begin
                load_value = ctif.control.load_unsigned ? {16'b0,memory_result[15:0]} : {{16{memory_result[15]}},memory_result[15:0]};
            end

            default: begin
                load_value = memory_result;
            end
        endcase
    end

    // CSR reads override the ordinary ALU/load/link/immediate result.
    // A write reaches the register file only when the instruction retires.
    always_comb begin : writeback_mux
        case (ctif.control.reg_src)
            MEM_DATA: begin
                writeback = load_value;
            end

            RETURN_ADDRESS: begin
                writeback = sequential_pc;
            end

            R_IMMEDIATE: begin
                writeback = imm;
            end

            default: begin
                writeback = aluif.port_out;
            end
        endcase
        if (ctif.control.csr) begin
            writeback = csrfif.read_data;
        end
    end

    // Only 32-bit instructions access CSRs.
    assign csrfif.address = instruction[31:20];
    assign csrfif.operation = instruction[14:12];
    assign csrfif.operand = instruction[14] ? {27'b0,instruction[19:15]} : rfif.read_data[0];
    assign csrfif.operand_nonzero = instruction[19:15] != 0;
    // A trap makes retire false, suppressing GPR writeback, explicit CSR
    // writes, minstret, MRET and instruction-cache invalidation for this opcode.
    assign csrfif.commit = retire && ctif.control.csr;
    assign csrfif.retired = retire;
    assign csrfif.mret = retire && ctif.control.mret;
    assign csrfif.trap_pc = pc;
    // Among enabled simultaneous interrupts: write-back error, external,
    // software, then timer.
    always_comb begin : interrupt_priority
        word_t interrupt_code;
        if (csrfif.pending[16]) begin
            interrupt_code = IRQ_WRITEBACK_ERROR;
        end
        else if (csrfif.pending[11]) begin
            interrupt_code = IRQ_EXTERNAL;
        end
        else if (csrfif.pending[3]) begin
            interrupt_code = IRQ_SOFTWARE;
        end
        else begin
            interrupt_code = IRQ_TIMER;
        end
        csrfif.trap_cause = interrupt_take ? INTERRUPT_BIT | interrupt_code : exception_cause;
    end
    assign csrfif.trap_value = interrupt_take ? 0 : exception_value;
    assign csrfif.trap_enter = !halted && (interrupt_take || exception_valid);
    // mtvec mode 1 vectors interrupts only; synchronous exceptions use BASE.
    assign trap_target = {csrfif.mtvec[31:2],2'b0} +
        ((interrupt_take && csrfif.mtvec[1:0] == 1) ? ((csrfif.trap_cause & CAUSE_MASK) << 2) : 0);

    // Fetch begins instruction_active even if it must wait. Keep that one
    // instruction until retirement/fault before taking an IRQ, so a started
    // fetch or store remains stable and its side effect occurs once.
    assign interrupt_take = !halted && !instruction_active && csrfif.mstatus[3] && |csrfif.pending;
    assign fetch.read_enable = running && !halted && !sleeping && !interrupt_take && !instruction_held;
    assign fetch.address = {pc[31:2] + 30'(straddle_pending), 2'b00};
    assign fetch.defer_ready = 1'b0;
    assign instruction_valid = instruction_held || (fetch.read_enable && fetch.hit && !straddle_start);
    // A fetch fault reports the faulting word within the instruction: pc for
    // its first word, pc+2 for the second word of a straddling one.
    // fetch.address[31:2] equals pc[31:2] until the second word.
    assign fetch_fault_address = {fetch.address[31:2], straddle_pending ? 2'b00 : pc[1:0]};
    assign memory_op = ctif.control.mem_read || ctif.control.mem_write;
    assign load_reserved = ctif.control.atomic && ctif.control.mem_read && !ctif.control.mem_write;
    assign store_conditional = ctif.control.atomic && ctif.control.mem_write && !ctif.control.mem_read;
    assign amo = ctif.control.atomic && ctif.control.mem_read && ctif.control.mem_write;
    assign locked_atomic = store_conditional || amo;
    assign lock_ready = lock_state == LOCK_WAIT && !data.lock_wait;
    assign sc_check = lock_ready && !data.snooped;
    assign store_conditional_fail = store_conditional && !reservation_match && (lock_state == LOCK_IDLE || sc_check);
    assign memory_access = memory_op && !store_conditional_fail;
    assign access_address = ctif.control.atomic ? rfif.read_data[0] : aluif.port_out;
    // An AMO reads first and writes after amo_read_done; others use their decoded access.
    assign access_read = ctif.control.mem_read && !amo_read_done;
    assign access_write = ctif.control.mem_write && (!ctif.control.mem_read || amo_read_done);
    assign access_write_data = amo ? aluif.port_out : rfif.read_data[1];
    assign memory_complete = locked_atomic ? lock_state == LOCK_DRAIN && data.lock_wait : data.hit;

    // Retired LRs reserve and retired SCs clear, whether or not they wrote.
    // The reservation survives traps and MRET. It compares rs1 rather than
    // access_address, keeping the ALU adder out of the SC decision.
    if (A_EXTENSION) begin : reservation
        reservation_set #(
            .RESERVATION_BYTES(RESERVATION_BYTES),
            .INVALIDATE_BYTES(coherence_pkg::LINE_BYTES)
        ) reservation_set(
            .clk(clk),
            .n_rst(n_rst),
            .reserve(retire && load_reserved),
            .clear(retire && store_conditional),
            .invalidate(data.snooped),
            .invalidate_address(data.snooped_address),
            .address(rfif.read_data[0]),
            .match(reservation_match)
        );
    end
    else begin : no_reservation
        assign reservation_match = 1'b0;
    end

    // Separate pre-access validation from response faults. Data enables must
    // never depend on the data fault/hit generated by those same enables.
    logic decode_fault;
    logic target_fault;
    logic alignment_fault;
    logic atomic_address_fault; // an LR, SC or AMO outside installed RAM
    logic access_allowed;
    assign decode_fault = ctif.control.illegal || (ctif.control.csr && csrfif.write_illegal);
    // With C every target is 2-byte aligned: JALR clears bit 0 and branch,
    // JAL and mepc targets are even.
    assign target_fault = !C_EXTENSION && next_pc[1:0] != 0;
    // A misaligned SC traps even without a reservation.
    assign alignment_fault = memory_op &&
        ((ctif.control.size == ACCESS_HALF && access_address[0]) ||
        (ctif.control.size == ACCESS_WORD && access_address[1:0] != 0));
    // Atomics accept only installed RAM, where the line lock and snoops make
    // them atomic. An SC outside it faults whether or not a reservation is held.
    assign atomic_address_fault = (load_reserved || store_conditional || amo) &&
        !memory_map_pkg::is_reservable(rfif.read_data[0]);
    assign access_allowed = instruction_valid && !decode_fault && !target_fault && !alignment_fault &&
        !atomic_address_fault;
    // The probe edge captures the validated access. Its fabric request depends
    // only on held fields, so a shared bus response cannot feed back into decode.
    assign data.read_enable = memory_prepared && memory_read;
    assign data.write_enable = memory_prepared && memory_write;
    assign data.address = memory_address;
    assign data.write_data = memory_write_data;
    assign data.size = memory_size;
    assign data.lock = lock_state != LOCK_IDLE;
    assign data.defer_ready = 1'b0;
    assign data.access_id = 1'b0;
    assign data.next_enable = 1'b0;
    assign data.next_write = 1'b0;
    assign data.next_address = '0;
    assign data.next_size = core_memory_pkg::ACCESS_WORD;
    assign data.next_write_data = '0;
    assign data.probe_address = access_address;
    assign data.probe_size = ctif.control.size;
    assign data.probe_accept = access_allowed && memory_access && !memory_prepared &&
        (!store_conditional || sc_check) &&
        (!amo || lock_ready || (lock_state == LOCK_ACCESS && amo_read_done));
    assign data.halt = halted;
    assign fence_request = access_allowed && ctif.control.fence;
    assign data.clean = fence_state == FENCE_CLEAN;
    assign fetch.invalidate = fence_state == FENCE_INVALIDATE;
    assign invalidate_instruction = retire && ctif.control.fence_i;

    // Held-instruction state. A data instruction or fence that passes
    // access_allowed and must wait holds its decode (instruction_held), which
    // also stops fetch. Retirement or trap entry clears instruction_held,
    // memory_prepared, lock_state and amo_read_done; the captured payload
    // (held_instruction, memory_*, amo_loaded) keeps its value until
    // overwritten.
    //   load, store, LR  The probe edge (probe_accept) captures memory_* and
    //                    sets memory_prepared; data.hit completes the access.
    //   AMO, SC          Capture the address before entering LOCK_WAIT.
    //                    Once granted, SC checks its reservation (sc_check);
    //                    a failed check retires without an access. An SC
    //                    without a reservation retires without taking a lock.
    //                    LOCK_ACCESS holds the grant through the AMO's read
    //                    and second probe, or the SC's sole write. The AMO
    //                    read saves amo_loaded and sets amo_read_done.
    //                    The write hit enters LOCK_DRAIN, which retires
    //                    when lock_wait rises.
    //   FENCE, FENCE.I   fence_state runs the maintenance below; the fence
    //                    retires in FENCE_RELEASE.
    always_ff @(posedge clk or negedge n_rst) begin
        if (!n_rst) begin
            held_instruction <= '0;
            instruction_held <= 1'b0;
            memory_prepared <= 1'b0;
            memory_address <= '0;
            memory_write_data <= '0;
            memory_size <= ACCESS_WORD;
            memory_read <= 1'b0;
            memory_write <= 1'b0;
            lock_state <= LOCK_IDLE;
            amo_read_done <= 1'b0;
            amo_loaded <= '0;
        end
        else if (retire || csrfif.trap_enter) begin
            instruction_held <= 1'b0;
            memory_prepared <= 1'b0;
            lock_state <= LOCK_IDLE;
            amo_read_done <= 1'b0;
        end
        else if (access_allowed && (memory_access || ctif.control.fence)) begin
            held_instruction <= instruction;
            instruction_held <= 1'b1;
            if (locked_atomic && lock_state == LOCK_IDLE) begin
                memory_address <= access_address;
                lock_state <= LOCK_WAIT;
            end
            else if (data.probe_accept) begin
                memory_prepared <= 1'b1;
                memory_address <= access_address;
                memory_write_data <= access_write_data;
                memory_size <= ctif.control.size;
                memory_read <= access_read;
                memory_write <= access_write;
                if (locked_atomic) begin
                    lock_state <= LOCK_ACCESS;
                end
            end
            else if (lock_state == LOCK_ACCESS && data.write_enable && data.hit) begin
                memory_prepared <= 1'b0;
                lock_state <= LOCK_DRAIN;
            end
            else if (amo && data.read_enable && data.hit) begin
                memory_prepared <= 1'b0;
                amo_read_done <= 1'b1;
                amo_loaded <= data.read_data;
            end
        end
    end

    // CLEAN publishes prior stores to backing memory. FENCE.I then invalidates
    // instruction state. The fence retires in RELEASE with clean and invalidate
    // low; the caches return to idle on that edge, so the following instruction
    // fetches and probes idle caches.
    always_ff @(posedge clk or negedge n_rst) begin
        if (!n_rst) begin
            fence_state <= FENCE_IDLE;
        end
        else if (!fence_request) begin
            fence_state <= FENCE_IDLE;
        end
        else begin
            case (fence_state)
                FENCE_IDLE: begin
                    fence_state <= FENCE_CLEAN;
                end

                FENCE_CLEAN: begin
                    if (data.clean_done) begin
                        fence_state <= ctif.control.fence_i ? FENCE_INVALIDATE : FENCE_RELEASE;
                    end
                end

                FENCE_INVALIDATE: begin
                    if (fetch.invalidate_done) begin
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

    // Priority is fetch fault, decode/CSR legality, ECALL, EBREAK, next-PC
    // alignment, data alignment, atomic address, then data response
    // fault. PC storage keeps pc instruction-aligned.
    // Pre-access checks suppress data enables; a backend fault arrives after
    // the issued request and suppresses architectural retirement instead.
    always_comb begin : synchronous_exceptions
        exception_valid = 0;
        exception_cause = 0;
        exception_value = 0;
        if (!halted && !sleeping && !interrupt_take) begin
            if (fetch.read_enable && fetch.access_fault) begin
                exception_valid = 1;
                exception_cause = INSTRUCTION_ACCESS_FAULT;
                exception_value = fetch_fault_address;
            end
            else if (instruction_valid) begin
                if (decode_fault) begin
                    exception_valid = 1;
                    exception_cause = ILLEGAL_INSTRUCTION;
                    exception_value = instruction;
                end
                else if (ctif.control.ecall) begin
                    exception_valid = 1;
                    exception_cause = ENVIRONMENT_CALL;
                end
                else if (ctif.control.ebreak) begin
                    exception_valid = 1;
                    exception_cause = BREAKPOINT;
                    exception_value = pc;
                end
                else if (target_fault) begin
                    exception_valid = 1;
                    exception_cause = INSTRUCTION_MISALIGNED;
                    exception_value = next_pc;
                end
                // SC and AMO faults, including an AMO's read, use the store causes.
                else if (alignment_fault) begin
                    exception_valid = 1;
                    exception_cause = ctif.control.mem_write ? STORE_MISALIGNED : LOAD_MISALIGNED;
                    exception_value = access_address;
                end
                else if (atomic_address_fault) begin
                    exception_valid = 1;
                    exception_cause = ctif.control.mem_write ? STORE_ACCESS_FAULT : LOAD_ACCESS_FAULT;
                    exception_value = access_address;
                end
                // A failed SC issues no access, so no access fault arrives for it.
                else if (memory_op && data.access_fault) begin
                    exception_valid = 1;
                    exception_cause = ctif.control.mem_write ? STORE_ACCESS_FAULT : LOAD_ACCESS_FAULT;
                    exception_value = access_address;
                end
            end
        end
    end

    // Data accesses wait for a probe and completion. AMOs and successful SCs
    // wait for the locked write to reach the line. Fences wait for maintenance release.
    assign retire = instruction_valid && !exception_valid &&
        (!memory_access || memory_complete) && (!ctif.control.fence || fence_state == FENCE_RELEASE);

    // straddle_pending is set by a straddling instruction's first-word
    // completion and cleared at its retirement or trap entry.
    always_ff @(posedge clk or negedge n_rst) begin : straddle_capture
        if (!n_rst) begin
            straddle_pending <= 1'b0;
            straddle_low <= '0;
        end
        else if (retire || csrfif.trap_enter) begin
            straddle_pending <= 1'b0;
        end
        else if (fetch.read_enable && fetch.hit && straddle_start) begin
            straddle_pending <= 1'b1;
            straddle_low <= fetch_parcel;
        end
    end

    // Trap wins over retirement and wakeup. WFI first retires to next_pc and
    // enters sleeping; any locally enabled pending IRQ clears sleeping even
    // with global MIE clear. An instruction waiting for memory retains PC.
    always_ff @(posedge clk or negedge n_rst) begin : architectural_boundary
        if (!n_rst) begin
            pc_stored <= PC_INIT[31:PC_ZERO_BITS];
            halted <= 0;
            sleeping <= 0;
            instruction_active <= 0;
            running <= 1'b0;
        end
        else begin
            running <= 1'b1;
            if (sleeping && |csrfif.pending) begin
                sleeping <= 0;
            end

            if (csrfif.trap_enter) begin
                pc_stored <= trap_target[31:PC_ZERO_BITS];
                instruction_active <= 0;
                sleeping <= 0;
            end
            else if (retire) begin
                pc_stored <= next_pc[31:PC_ZERO_BITS];
                instruction_active <= 0;
                if (verification_wfi_stop) begin
                    halted <= 1;
                end

                if (ctif.control.wfi) begin
                    sleeping <= 1;
                end
            end
            else if (fetch.read_enable) begin
                instruction_active <= 1;
            end
        end
    end

`ifdef PRISM_RETIREMENT_RECORDS
    datapath_report_pkg::retirement_t retired;
    logic [63:0] order;
    logic [3:0] memory_mask; // bytes the instruction accesses within its word
    word_t memory_value_mask;

    always_comb begin
        case (ctif.control.size)
            ACCESS_BYTE: begin
                memory_mask = 4'b0001 << access_address[1:0];
            end

            ACCESS_HALF: begin
                memory_mask = 4'b0011 << access_address[1:0];
            end

            default: begin
                memory_mask = 4'hf;
            end
        endcase
        for (int lane=0; lane<4; lane++) begin
            memory_value_mask[lane*8+:8] = {8{memory_mask[lane]}};
        end
    end

    // Capture committed effects at the architectural edge, for passive
    // observers on report.
    always_ff @(posedge clk or negedge n_rst) begin : retirement_observation
        if (!n_rst) begin
            retired <= '0;
            order <= 0;
        end
        else begin
            retired <= '0;
            if (csrfif.trap_enter) begin
                order <= order + 64'd1;
                retired.valid <= 1'b1;
                retired.order <= order;
                retired.pc <= csrfif.trap_pc;
                if (!(interrupt_take || csrfif.trap_cause == INSTRUCTION_ACCESS_FAULT)) begin
                    retired.instruction <= instruction;
                    retired.rs1_value <= rfif.read_data[0];
                    retired.rs2_value <= rfif.read_data[1];
                end

                retired.pc_after <= trap_target;
                retired.trap <= 1'b1;
                retired.cause <= csrfif.trap_cause;
            end
            else if (retire) begin
                order <= order + 64'd1;
                retired.valid <= 1;
                retired.order <= order;
                retired.pc <= pc;
                retired.instruction <= instruction;
                retired.rs1_value <= rfif.read_data[0];
                retired.rs2_value <= rfif.read_data[1];
                retired.pc_after <= next_pc;
                retired.rd_write <= ctif.control.reg_write && rfif.write_address[0] != 0;
                retired.rd <= ctif.control.reg_write && rfif.write_address[0] != 0 ? rfif.write_address[0] : 0;
                retired.rd_value <= ctif.control.reg_write && rfif.write_address[0] != 0 ? writeback : 0;
                // A failed SC completes with its address and no masks or values.
                retired.memory_completed <= memory_op;
                retired.memory_address <= memory_op ? access_address : 0;
                retired.read_mask <= ctif.control.mem_read ? memory_mask : 0;
                retired.write_mask <= memory_access && ctif.control.mem_write ? memory_mask : 0;
                retired.read_value <= ctif.control.mem_read ? (memory_result << (8*access_address[1:0])) & memory_value_mask : 0;
                retired.write_value <= memory_access && ctif.control.mem_write ? (data.write_data << (8*access_address[1:0])) & memory_value_mask : 0;
                retired.halt <= verification_wfi_stop;
            end
        end
    end

    always_comb begin
        report.retired = '0;
        report.retired[0] = retired;
    end
`else
    assign report.retired = '0;
`endif
endmodule
