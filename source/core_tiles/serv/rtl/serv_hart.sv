`include "riscv_pkg.vh"
`include "trap_causes_pkg.vh"
`include "core_uarch_pkg.vh"
`include "icache_if.vh"
`include "dcache_if.vh"
`include "datapath_report_if.vh"

// One RV32I machine-mode hart around the pinned SERV CPU. State uses clk and
// asynchronous active-low n_rst; RESET_PC is word-aligned. fetch and data follow
// icache_if.vh and dcache_if.vh. The interrupt inputs are clk-domain levels.
//
// SERV decodes only valid RV32I and Zicsr encodings, implements eight CSRs, one
// interrupt and no access faults, and executes FENCE as a load. This module
// supplies the rest at SERV's own ports; only the retirement records read its
// internal signals:
// - Fetch: each instruction is held in a register and decoded here. SERV
//   receives it unchanged, or a replacement: ADDI for a CSR that serv_csr_file.sv
//   holds, NOP for FENCE, FENCE.I and WFI, and EBREAK for every trap that
//   starts at an instruction boundary.
// - Register file: SERV writes each result as a stream, DATAPATH_BITS per clock
//   and least significant bits first. Port 0 carries rd, or mtval on a trap.
//   Port 1 carries a CSR write, or mepc on a trap. The streams are replaced here
//   with the CSR's old value, the trap value and the trapping PC.
// A failed load or store completes in SERV with its rd write suppressed. The next
// boundary then traps with the failed instruction's PC.
//
// halted latches on a FINISH_ON_WFI simulation stop until reset. A build without
// PRISM_RETIREMENT_RECORDS (datapath_report_pkg.vh) ties report to zero.
module serv_hart #(
    parameter logic [31:0] RESET_PC = 0,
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
    output logic halted
);
    import riscv_pkg::*;
    import trap_causes_pkg::*;
    localparam int W = core_uarch_pkg::DATAPATH_BITS;
    localparam int RF_WIDTH = 2 * W; // SERV's register-file RAM serves two ports per word.
    localparam int RF_ADDRESS_W = $clog2((32 + 4) * 32 / RF_WIDTH); // 32 GPRs and 4 CSRs

    localparam logic [31:0] NOP = 32'h00000013; // addi x0, x0, 0
    localparam logic [31:0] ECALL = 32'h00000073;
    localparam logic [31:0] EBREAK = 32'h00100073;
    localparam logic [31:0] MRET = 32'h30200073;
    localparam logic [31:0] WFI = 32'h10500073;
    localparam logic [6:0] MISC_MEM = 7'b0001111; // FENCE and FENCE.I

    // Register-file indices of the CSRs that SERV keeps above the GPRs.
    localparam logic [5:0] RF_MTVEC = 6'd33;
    localparam logic [5:0] RF_MEPC = 6'd34;
    localparam logic [5:0] RF_MTVAL = 6'd35;

    // EXECUTE: SERV runs an instruction until it requests the next one.
    // FETCH: choose between a trap, maintenance, sleep and the requested fetch.
    // ANSWER: decode the held instruction and acknowledge SERV's request.
    // CLEAN, INVALIDATE, RELEASE: finish a retired FENCE or FENCE.I before
    // the next fetch. RELEASE drops both requests for an edge.
    typedef enum logic [2:0] {EXECUTE, FETCH, ANSWER, CLEAN, INVALIDATE, RELEASE} state_t;
    state_t state;

    logic cpu_reset; // SERV's synchronous reset; its last edge follows n_rst release.
    logic in_flight; // SERV holds an instruction or trap from an ANSWER.
    logic finish; // That instruction or trap ends on this edge.
    logic retire; // The end is a retirement.

    logic [31:0] instruction; // zero for an interrupt or a failed fetch
    logic [31:0] pc; // address of instruction; a trap writes it to mepc
    logic trap; // The held instruction traps instead of executing.
    logic [31:0] trap_cause; // meaningful with trap
    logic misaligned; // SERV itself trapped on a jump target or data address.
    logic [31:0] misaligned_cause;

    logic data_failed; // The held load or store completed with a fault.
    logic fence_pending;
    logic fence_i_pending;
    logic sleeping;
    logic fetching; // A lookup is waiting, so later interrupts take the next boundary.
    logic fetch_allowed;
    logic wfi_stop;

    logic illegal;
    logic csr_operation;
    logic csr_emulated; // serv_csr_file.sv holds the addressed CSR.
    logic csr_writes;
    logic csr_updating; // from the read in ANSWER to the end of an instruction that writes the CSR
    logic [31:0] csr_read_data;
    logic csr_exists;
    logic csr_native;
    logic wakeup;
    logic interrupt;
    logic [31:0] interrupt_cause;
    logic any_enabled;

    logic [31:0] ibus_address;
    logic ibus_request;
    logic ibus_ack;
    logic [31:0] ibus_instruction;
    logic [31:0] dbus_address;
    logic [31:0] dbus_write_data;
    logic [3:0] dbus_select;
    logic dbus_write;
    logic dbus_request;
    logic dbus_ack;
    logic dbus_fault;
    logic [31:0] dbus_read_data;
    logic [31:0] data_byte_address;

    logic rf_read_request;
    logic rf_write_request;
    logic rf_ready;
    logic [5:0] write_index0;
    logic [5:0] write_index1;
    logic write_enable0;
    logic write_enable1;
    logic [W-1:0] write_stream0; // from SERV
    logic [W-1:0] write_stream1;
    logic rf_write_enable0;
    logic [W-1:0] rf_write_stream0; // to the register file
    logic [W-1:0] rf_write_stream1;
    logic [5:0] read_index0;
    logic [5:0] read_index1;
    logic [W-1:0] read_stream0;
    logic [W-1:0] read_stream1;
    logic [RF_ADDRESS_W-1:0] rf_write_address;
    logic [RF_WIDTH-1:0] rf_write_data;
    logic rf_write;
    logic [RF_ADDRESS_W-1:0] rf_read_address;
    logic rf_read;
    logic [RF_WIDTH-1:0] rf_read_data;

    // Shift register for one replaced stream. A CSR instruction shifts the old
    // value out while its new value enters, so it ends holding the new value.
    // A trap shifts out mtval. A failed access loads its address for that trap.
    logic [31:0] serial;
    logic [W-1:0] csr_new_bits;
    logic trap_write; // SERV is writing mtval and mepc.
    logic [4:0] csr_beat; // clocks of the current port 1 stream already written
    logic alignment_bits; // The port 1 stream is at bits 1:0.

    if (RESET_PC[1:0] != 0) begin : misaligned_reset_pc
        $error("RESET_PC must be word-aligned");
    end

    always_ff @(posedge clk or negedge n_rst) begin
        if (!n_rst) begin
            cpu_reset <= 1'b1;
        end
        else begin
            cpu_reset <= 1'b0;
        end
    end

    serv_csr_file #(.HART_ID(HART_ID)) csr (
        .clk(clk), .n_rst(n_rst), .soft_irq(soft_irq), .timer_irq(timer_irq), .external_irq(external_irq),
        .writeback_failed(data.writeback_failed), .writeback_failed_line(data.writeback_failed_line),
        .address(instruction[31:20]), .read_data(csr_read_data), .exists(csr_exists), .native(csr_native),
        .updating(csr_updating), .modifies(instruction[13]),
        .write(retire && csr_emulated && csr_writes), .write_data(serial),
        .retired(retire), .mret(retire && instruction == MRET),
        .trap_enter(finish && (trap || misaligned)), .trap_cause(trap ? trap_cause : misaligned_cause),
        .wakeup(wakeup), .interrupt(interrupt), .interrupt_cause(interrupt_cause), .any_enabled(any_enabled)
    );

    // Decode of the held instruction.
    assign csr_operation = instruction[6:0] == SYSTEM && instruction[14:12] != PRIV;
    assign csr_emulated = !trap && csr_operation && !csr_native;
    // CSRRS and CSRRC write only with a nonzero rs1 or zimm field.
    assign csr_writes = instruction[13:12] == 2'b01 || instruction[19:15] != 0;
    assign csr_updating = csr_emulated && csr_writes && (state == ANSWER || in_flight);

    always_comb begin : legality
        case (instruction[6:0])
            LUI, AUIPC, JAL: begin
                illegal = 1'b0;
            end

            JALR: begin
                illegal = instruction[14:12] != 3'b000;
            end

            BTYPE: begin
                illegal = instruction[14:13] == 2'b01;
            end

            LOAD: begin
                illegal = !(instruction[14:12] inside {LB, LH, LW, LBU, LHU});
            end

            STYPE: begin
                illegal = !(instruction[14:12] inside {SB, SH, SW});
            end

            ITYPE: begin
                illegal = (instruction[14:12] == SLLI && instruction[31:25] != ADD) ||
                    (instruction[14:12] == SRLI_SRAI && !(instruction[31:25] inside {ADD, SRA}));
            end

            RTYPE: begin
                illegal = instruction[31:25] != ADD &&
                    !(instruction[31:25] == SRA && instruction[14:12] inside {ADD_SUB, SRL_SRA});
            end

            MISC_MEM: begin
                illegal = instruction[14:13] != 2'b00;
            end

            SYSTEM: begin
                if (csr_operation) begin
                    // Addresses with [11:10] = 2'b11 are read-only.
                    illegal = instruction[14:12] == 3'b100 || !csr_exists ||
                        (csr_writes && instruction[31:30] == 2'b11);
                end
                else begin
                    illegal = !(instruction inside {ECALL, EBREAK, MRET, WFI});
                end
            end

            default: begin
                illegal = 1'b1;
            end
        endcase
    end

    // The instruction that SERV receives.
    always_comb begin : replacement
        ibus_instruction = instruction;
        if (trap || illegal || instruction == ECALL) begin
            ibus_instruction = EBREAK;
        end
        else if (csr_emulated) begin
            // addi rd, rs1, 0 or addi rd, x0, zimm streams the CSR source operand
            // on port 0. SERV streams nothing for x0, so x1 stands in for it.
            ibus_instruction = {instruction[14] ? {7'b0, instruction[19:15]} : 12'b0,
                instruction[14] ? 5'd0 : instruction[19:15], ADDI,
                instruction[11:7] == 0 ? 5'd1 : instruction[11:7], ITYPE};
        end
        else if (instruction[6:0] == MISC_MEM || instruction == WFI) begin
            ibus_instruction = NOP;
        end
    end

    assign ibus_ack = state == ANSWER;
    assign finish = state == EXECUTE && ibus_request && in_flight;
    assign retire = finish && !trap && !misaligned && !data_failed;

    // Conditions that precede the requested fetch at an instruction boundary.
    assign fetch_allowed = state == FETCH && (fetching ||
        !(halted || data_failed || fence_pending || sleeping || interrupt));
    assign fetch.read_enable = fetch_allowed;
    assign fetch.address = ibus_address;
    assign fetch.defer_ready = 1'b0;
    assign fetch.invalidate = state == INVALIDATE;
    assign data.clean = state == CLEAN;
    assign data.halt = halted;

`ifndef SYNTHESIS
    bit finish_on_wfi;

    initial finish_on_wfi = $test$plusargs("FINISH_ON_WFI");
    assign wfi_stop = finish_on_wfi && instruction == WFI && !any_enabled;
`else
    assign wfi_stop = 1'b0;
`endif

    always_ff @(posedge clk or negedge n_rst) begin : instruction_sequence
        if (!n_rst) begin
            state <= EXECUTE;
            in_flight <= 1'b0;
            instruction <= '0;
            pc <= '0;
            trap <= 1'b0;
            trap_cause <= '0;
            misaligned <= 1'b0;
            data_failed <= 1'b0;
            fence_pending <= 1'b0;
            fence_i_pending <= 1'b0;
            sleeping <= 1'b0;
            fetching <= 1'b0;
            halted <= 1'b0;
        end
        else begin
            if (wakeup) begin
                sleeping <= 1'b0;
            end

            if (trap_write) begin
                pc <= {pc[W-1:0], pc[31:W]}; // One full rotation per trap restores pc.
                misaligned <= !trap;
            end

            if (dbus_ack && dbus_fault) begin
                data_failed <= 1'b1;
            end

            case (state)
                EXECUTE: begin
                    if (ibus_request) begin
                        state <= FETCH;
                        in_flight <= 1'b0;
                        misaligned <= 1'b0;
                        trap <= 1'b0;
                    end

                    if (retire) begin
                        fence_pending <= instruction[6:0] == MISC_MEM;
                        fence_i_pending <= instruction[6:0] == MISC_MEM && instruction[12];
                        sleeping <= instruction == WFI;
                        halted <= wfi_stop;
                    end
                end

                FETCH: begin
                    if (fetch_allowed) begin
                        fetching <= 1'b1;
                        if (fetch.hit) begin
                            instruction <= fetch.read_data;
                            pc <= ibus_address;
                            fetching <= 1'b0;
                            state <= ANSWER;
                        end
                        else if (fetch.access_fault) begin
                            instruction <= '0;
                            pc <= ibus_address;
                            trap <= 1'b1;
                            trap_cause <= 32'(INSTRUCTION_ACCESS_FAULT);
                            fetching <= 1'b0;
                            state <= ANSWER;
                        end
                    end
                    else if (data_failed) begin
                        // instruction and pc still describe the failed access.
                        trap <= 1'b1;
                        trap_cause <= instruction[6:0] == STYPE ? 32'(STORE_ACCESS_FAULT) : 32'(LOAD_ACCESS_FAULT);
                        state <= ANSWER;
                    end
                    else if (!halted && fence_pending) begin
                        fence_pending <= 1'b0;
                        state <= CLEAN;
                    end
                    else if (!halted && !sleeping && interrupt) begin
                        instruction <= '0;
                        pc <= ibus_address;
                        trap <= 1'b1;
                        trap_cause <= interrupt_cause;
                        state <= ANSWER;
                    end
                end

                ANSWER: begin
                    state <= EXECUTE;
                    in_flight <= 1'b1;
                    data_failed <= 1'b0;
                    if (!trap) begin
                        if (illegal) begin
                            trap <= 1'b1;
                            trap_cause <= 32'(ILLEGAL_INSTRUCTION);
                        end
                        else if (instruction == ECALL) begin
                            trap <= 1'b1;
                            trap_cause <= 32'(ENVIRONMENT_CALL);
                        end
                        else if (instruction == EBREAK) begin
                            trap <= 1'b1;
                            trap_cause <= 32'(BREAKPOINT);
                        end
                    end
                end

                CLEAN: begin
                    if (data.clean_done) begin
                        state <= fence_i_pending ? INVALIDATE : RELEASE;
                    end
                end

                INVALIDATE: begin
                    if (fetch.invalidate_done) begin
                        state <= RELEASE;
                    end
                end

                default: begin // RELEASE
                    state <= FETCH;
                end
            endcase
        end
    end

    // SERV checks alignment only for jumps, taken branches, loads and stores.
    always_comb begin
        case (instruction[6:0])
            LOAD: begin
                misaligned_cause = 32'(LOAD_MISALIGNED);
            end

            STYPE: begin
                misaligned_cause = 32'(STORE_MISALIGNED);
            end

            default: begin
                misaligned_cause = 32'(INSTRUCTION_MISALIGNED);
            end
        endcase
    end

    // Register-file streams.
    assign trap_write = write_enable0 && write_index0 == RF_MTVAL;
    assign alignment_bits = 32'(csr_beat) * W < 2;

    always_comb begin : stream_replacement
        rf_write_enable0 = write_enable0;
        rf_write_stream0 = write_stream0;
        rf_write_stream1 = write_stream1;
        if (trap_write) begin
            rf_write_stream1 = pc[W-1:0];
            if (trap) begin
                rf_write_stream0 = serial[W-1:0];
            end
        end
        else begin
            if (data_failed || (csr_emulated && instruction[11:7] == 0)) begin
                rf_write_enable0 = 1'b0;
            end

            if (csr_emulated) begin
                rf_write_stream0 = serial[W-1:0];
            end

            // Bits 1:0 of mtvec and mepc read zero.
            if (alignment_bits && write_index1 inside {RF_MTVEC, RF_MEPC}) begin
                rf_write_stream1 = W == 1 ? '0 : write_stream1 & ~W'(3);
            end
        end

        // CSRRW replaces, CSRRS sets and CSRRC clears with the source operand.
        case (instruction[13:12])
            2'b10: begin
                csr_new_bits = serial[W-1:0] | write_stream0;
            end

            2'b11: begin
                csr_new_bits = serial[W-1:0] & ~write_stream0;
            end

            default: begin
                csr_new_bits = write_stream0;
            end
        endcase
    end

    always_ff @(posedge clk or negedge n_rst) begin : serial_value
        if (!n_rst) begin
            serial <= '0;
            csr_beat <= '0;
        end
        else begin
            if (state == ANSWER) begin
                csr_beat <= '0;
            end
            else if (write_enable1) begin
                csr_beat <= csr_beat + 5'd1;
            end

            if (state == ANSWER) begin
                if (trap) begin
                    case (trap_cause)
                        32'(INSTRUCTION_ACCESS_FAULT): begin
                            serial <= pc;
                        end

                        32'(LOAD_ACCESS_FAULT), 32'(STORE_ACCESS_FAULT): begin
                            serial <= serial; // loaded by the failed access
                        end

                        default: begin // interrupts
                            serial <= '0;
                        end
                    endcase
                end
                else if (illegal) begin
                    serial <= instruction;
                end
                else if (instruction == EBREAK) begin
                    serial <= pc;
                end
                else begin // The old CSR value, or zero for ECALL.
                    serial <= csr_operation ? csr_read_data : '0;
                end
            end
            else if (dbus_ack && dbus_fault) begin
                serial <= data_byte_address;
            end
            else if (write_enable0 && (trap || csr_emulated)) begin
                serial <= {csr_new_bits, serial[31:W]};
            end
        end
    end

    serv_top #(
        .WITH_CSR(1),
        .W(W),
        .PRE_REGISTER(1),
        .RESET_STRATEGY("MINI"),
        .RESET_PC(RESET_PC),
        .DEBUG(1'b0),
        .MDU(1'b0),
        .COMPRESSED(1'b0),
        .ALIGN(1'b0)
    ) cpu (
        .clk(clk),
        .i_rst(cpu_reset),
        .i_timer_irq(1'b0), // Interrupts enter as replaced instructions.
        .o_rf_rreq(rf_read_request),
        .o_rf_wreq(rf_write_request),
        .i_rf_ready(rf_ready),
        .o_wreg0(write_index0),
        .o_wreg1(write_index1),
        .o_wen0(write_enable0),
        .o_wen1(write_enable1),
        .o_wdata0(write_stream0),
        .o_wdata1(write_stream1),
        .o_rreg0(read_index0),
        .o_rreg1(read_index1),
        .i_rdata0(read_stream0),
        .i_rdata1(read_stream1),
        .o_ibus_adr(ibus_address),
        .o_ibus_cyc(ibus_request),
        .i_ibus_rdt(ibus_instruction),
        .i_ibus_ack(ibus_ack),
        .o_dbus_adr(dbus_address),
        .o_dbus_dat(dbus_write_data),
        .o_dbus_sel(dbus_select),
        .o_dbus_we(dbus_write),
        .o_dbus_cyc(dbus_request),
        .i_dbus_rdt(dbus_read_data),
        .i_dbus_ack(dbus_ack),
        .o_ext_funct3(),
        .i_ext_ready(1'b0),
        .i_ext_rd(32'b0),
        .o_ext_rs1(),
        .o_ext_rs2(),
        .o_mdu_valid()
    );

    serv_rf_ram_if #(.width(RF_WIDTH), .W(W), .reset_strategy("MINI"), .csr_regs(4)) register_streams (
        .i_clk(clk),
        .i_rst(cpu_reset),
        .i_wreq(rf_write_request),
        .i_rreq(rf_read_request),
        .o_ready(rf_ready),
        .i_wreg0(write_index0),
        .i_wreg1(write_index1),
        .i_wen0(rf_write_enable0),
        .i_wen1(write_enable1),
        .i_wdata0(rf_write_stream0),
        .i_wdata1(rf_write_stream1),
        .i_rreg0(read_index0),
        .i_rreg1(read_index1),
        .o_rdata0(read_stream0),
        .o_rdata1(read_stream1),
        .o_waddr(rf_write_address),
        .o_wdata(rf_write_data),
        .o_wen(rf_write),
        .o_raddr(rf_read_address),
        .o_ren(rf_read),
        .i_rdata(rf_read_data)
    );

    serv_rf_ram #(.width(RF_WIDTH), .csr_regs(4)) register_ram (
        .i_clk(clk),
        .i_waddr(rf_write_address),
        .i_wdata(rf_write_data),
        .i_wen(rf_write),
        .i_raddr(rf_read_address),
        .i_ren(rf_read),
        .o_rdata(rf_read_data)
    );

    serv_data_port data_port (
        .clk(clk),
        .n_rst(n_rst),
        .cyc(dbus_request),
        .we(dbus_write),
        .address(dbus_address),
        .select(dbus_select),
        .write_data(dbus_write_data),
        .ack(dbus_ack),
        .fault(dbus_fault),
        .read_data(dbus_read_data),
        .byte_address(data_byte_address),
        .data(data)
    );

`ifdef PRISM_RETIREMENT_RECORDS
    // Retirement records (datapath_report_if.vh). Effects are collected while an
    // instruction runs; the record is published on the edge that ends it.
    datapath_report_pkg::retirement_t retired;
    logic [63:0] order;
    logic rd_written;
    logic [31:0] rd_value;
    logic memory_completed;
    logic [31:0] memory_address;
    logic [3:0] read_mask;
    logic [3:0] write_mask;
    logic [31:0] memory_value;
    logic [31:0] lane_mask;

    assign lane_mask = {{8{dbus_select[3]}}, {8{dbus_select[2]}}, {8{dbus_select[1]}}, {8{dbus_select[0]}}};

    // Operands as SERV streams them from the register file in the first pass of
    // an instruction. A second pass writes, or reads mtvec for a trap. The
    // EBREAK of a failed access leaves the operands of the load or store.
    logic [31:0] rs1_value;
    logic [31:0] rs2_value;
    logic operand_pass;

    always_ff @(posedge clk or negedge n_rst) begin : operand_observation
        if (!n_rst) begin
            operand_pass <= 1'b0;
            rs1_value <= '0;
            rs2_value <= '0;
        end
        else begin
            if (ibus_ack && !trap) begin
                operand_pass <= 1'b1;
            end
            else if (cpu.cnt_done) begin
                operand_pass <= 1'b0;
            end

            if (cpu.cnt_en && operand_pass) begin
                rs1_value <= {read_stream0, rs1_value[31:W]};
                rs2_value <= {read_stream1, rs2_value[31:W]};
            end
        end
    end

    always_ff @(posedge clk or negedge n_rst) begin : retirement_observation
        if (!n_rst) begin
            retired <= '0;
            order <= '0;
            rd_written <= 1'b0;
            rd_value <= '0;
            memory_completed <= 1'b0;
            memory_address <= '0;
            read_mask <= '0;
            write_mask <= '0;
            memory_value <= '0;
        end
        else begin
            retired <= '0;
            retired.rs1_value <= rs1_value;
            retired.rs2_value <= rs2_value;
            if (state == ANSWER) begin
                rd_written <= 1'b0;
                memory_completed <= 1'b0;
            end

            if (rf_write_enable0 && !trap_write) begin
                rd_written <= 1'b1;
                rd_value <= {rf_write_stream0, rd_value[31:W]};
            end

            if (dbus_ack && !dbus_fault) begin
                memory_completed <= 1'b1;
                memory_address <= data_byte_address;
                read_mask <= dbus_write ? '0 : dbus_select;
                write_mask <= dbus_write ? dbus_select : '0;
                memory_value <= (dbus_write ? dbus_write_data : dbus_read_data) & lane_mask;
            end

            if (finish && (trap || misaligned)) begin
                order <= order + 64'd1;
                retired.valid <= 1'b1;
                retired.order <= order;
                retired.pc <= pc;
                retired.instruction <= instruction;
                retired.pc_after <= ibus_address;
                retired.trap <= 1'b1;
                retired.cause <= trap ? trap_cause : misaligned_cause;
            end
            else if (retire) begin
                order <= order + 64'd1;
                retired.valid <= 1'b1;
                retired.order <= order;
                retired.pc <= pc;
                retired.instruction <= instruction;
                retired.pc_after <= ibus_address;
                retired.rd_write <= rd_written;
                retired.rd <= rd_written ? instruction[11:7] : '0;
                retired.rd_value <= rd_written ? rd_value : '0;
                retired.halt <= wfi_stop;
                if (memory_completed) begin
                    retired.memory_completed <= 1'b1;
                    retired.memory_address <= memory_address;
                    retired.read_mask <= read_mask;
                    retired.write_mask <= write_mask;
                    retired.read_value <= read_mask != 0 ? memory_value : '0;
                    retired.write_value <= write_mask != 0 ? memory_value : '0;
                end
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
