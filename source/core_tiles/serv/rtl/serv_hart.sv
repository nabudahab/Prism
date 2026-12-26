`include "riscv_pkg.vh"
`include "trap_causes_pkg.vh"
`include "core_uarch_pkg.vh"
`include "datapath_report_if.vh"

// One RV32I machine-mode hart around the pinned SERV CPU. State uses clk and
// asynchronous active-low n_rst; RESET_PC is word-aligned. The interrupt inputs
// are clk-domain levels.
//
// Instruction and data channels: the hart holds a request and its fields until the
// rising edge with ready, which completes it; error, sampled with ready, fails it.
// Only one channel requests at a time. Loads and stores name a word and its byte
// lanes, and both directions carry data in those lanes. data_fence asks for the
// maintenance of FENCE, or of FENCE.I with data_fence_i, and has no error.
//
// SERV decodes only valid RV32I and Zicsr encodings, implements eight CSRs, one
// interrupt and no access faults. This module supplies the rest at SERV's own
// ports; only the retirement records read its internal signals:
// - Instructions: each one is held in a register, decoded here and passed to SERV
//   with at most a few bits changed. A failed fetch or an illegal encoding becomes
//   an EBREAK, which SERV traps on without executing. An interrupt is an ECALL that
//   takes the place of the next fetch.
//   A CSR that serv_csr_file.sv holds is renamed to one that SERV keeps in its
//   register file, so SERV does the read, the update and the write.
// - Register file: SERV reads and writes each register as a stream, W bits per
//   clock and least significant bits first. Read port 1 carries the old CSR value
//   and write port 1 the new one; the CSR file's bits replace the register's there.
//   A trap writes mtval on port 0 and mepc on port 1. SERV supplies both, except
//   mtval for an illegal instruction and for a failed load or store.
// - Data: SERV waits for a load or store between its two passes. A failed one is
//   answered with an EBREAK as the next instruction instead of an acknowledge.
//   SERV then drops the access and traps with the PC still at it and rd unwritten.
//
// halted latches on a FINISH_ON_WFI simulation stop until reset. A build without
// PRISM_RETIREMENT_RECORDS (datapath_report_pkg.vh) ties report to zero.
module serv_hart #(
    parameter logic [31:0] RESET_PC = 0,
    parameter logic [31:0] HART_ID = 0
)(
    input logic clk,
    input logic n_rst,
    output logic instruction_read,
    output logic [31:0] instruction_address, // word-aligned
    input logic instruction_ready,
    input logic instruction_error,
    input logic [31:0] instruction_data,
    output logic data_read,
    output logic data_write,
    output logic data_fence,
    output logic data_fence_i,
    output logic [31:0] data_address, // word-aligned
    output logic [3:0] data_select, // byte lanes of a load or store
    output logic [31:0] data_write_data,
    input logic data_ready,
    input logic data_error,
    input logic [31:0] data_read_data,
    input logic writeback_failed, // D-cache loss report of dcache_if.vh
    input logic [31:0] writeback_failed_line,
    datapath_report_if.producer report,
    input logic soft_irq,
    input logic timer_irq,
    input logic external_irq,
    output logic halted
);
    import riscv_pkg::*;
    import trap_causes_pkg::*;
    localparam int W = core_uarch_pkg::DATAPATH_BITS;
    localparam int BEAT_W = $clog2(32 / W);
    localparam int RF_WIDTH = 2 * W; // SERV's register-file RAM serves two ports per word.
    localparam int RF_ADDRESS_W = $clog2((32 + 4) * 32 / RF_WIDTH); // 32 GPRs and 4 CSRs

    localparam logic [31:0] ECALL = 32'h00000073;
    localparam logic [31:0] EBREAK = 32'h00100073;
    localparam logic [31:0] MRET = 32'h30200073;
    localparam logic [31:0] WFI = 32'h10500073;
    localparam logic [6:0] MISC_MEM = 7'b0001111; // FENCE and FENCE.I

    logic cpu_reset; // SERV's synchronous reset; its last edge follows n_rst release.
    logic cpu_request; // SERV has finished an instruction or trap and waits for the next one.
    logic cpu_ack; // SERV receives cpu_instruction on this edge.
    logic [31:0] cpu_instruction;
    logic request_seen; // cpu_request on the last edge
    logic boundary; // First cycle of cpu_request. After reset it has none, since nothing ended.

    // The instruction register follows the fetch channel while it waits. It holds
    // the fetched instruction from there to the next boundary.
    logic [31:0] instruction;
    logic fetch_failed; // instruction is meaningless
    logic held; // SERV has not received the instruction or interrupt yet.
    logic sleeping; // A WFI has executed and no enabled interrupt has been pending since.
    logic data_failed; // The load or store completed with an error. Set in reset, when SERV's request is unknown.
    logic data_request; // SERV waits for its load, store or fence.
    logic data_active;

    logic illegal;
    logic privileged; // SYSTEM with funct3 0: ECALL, EBREAK, MRET and WFI are its legal encodings.
    logic system_operation; // SYSTEM, legal or not
    logic rs1_zero;
    logic alu_legal;
    logic privileged_legal;
    logic csr_legal;
    logic csr_emulated; // serv_csr_file.sv holds the addressed CSR.
    logic csr_writes;
    logic csr_exists;
    logic csr_native;
    logic csr_aligned;
    logic [W-1:0] csr_read_bits;
    logic wakeup;
    logic interrupt_ready; // An interrupt is due if SERV has ended an instruction.
    logic interrupt; // An interrupt takes the place of the next fetch from this edge on.
    logic interrupted; // The instruction that SERV receives next, or received last, is that interrupt.
    logic any_enabled;
    logic replaced; // SERV receives an EBREAK or ECALL in place of the instruction.
    logic trapped; // SERV is in a trap, or has ended one at a boundary.
    logic [3:0] exception;
    logic [31:0] cause;
    logic [W-1:0] trap_value; // mtval bits that SERV does not supply
    logic trap_value_selected;
    logic wfi_stop;

    logic rf_read_request;
    logic rf_write_request;
    logic rf_ready;
    logic [5:0] write_index0;
    logic [5:0] write_index1;
    logic write_enable0;
    logic write_enable1;
    logic [W-1:0] write_stream0; // from SERV
    logic [W-1:0] write_stream1;
    logic csr_access; // serv_csr_file.sv replaces the register file on both port 1 streams.
    logic [W-1:0] rf_write_stream0; // to the register file
    logic [W-1:0] rf_write_stream1;
    logic [5:0] read_index0;
    logic [5:0] read_index1;
    logic [W-1:0] read_stream0; // from the register file
    logic [W-1:0] read_stream1;
    logic [RF_ADDRESS_W-1:0] rf_write_address;
    logic [RF_WIDTH-1:0] rf_write_data;
    logic rf_write;
    logic [RF_ADDRESS_W-1:0] rf_read_address;
    logic rf_read;
    logic [RF_WIDTH-1:0] rf_read_data;

    logic [BEAT_W-1:0] slot; // clock of a CSR or trap pass, counted from 2
    logic [2:0] pass_delay;
    logic [31:0] address_bits; // byte address of the last load or store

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
        .writeback_failed(writeback_failed), .writeback_failed_line(writeback_failed_line),
        .address(instruction[31:20]), .exists(csr_exists), .native(csr_native),
        .selected(csr_emulated), .writes(csr_writes), .aligned(csr_aligned),
        .slot(slot), .access(csr_access), .trap_access(write_enable1 && trapped),
        .read_bits(csr_read_bits), .write_bits(write_stream1),
        .requesting(cpu_request), .boundary(boundary), .trapped(trapped), .mret(privileged && instruction[29]),
        .sleeping(sleeping), .interrupted(interrupted), .exception(exception), .cause(cause),
        .wakeup(wakeup), .interrupt_ready(interrupt_ready), .any_enabled(any_enabled)
    );

    // Decode of the held instruction.
    assign system_operation = instruction[6] && instruction[4];
    assign privileged = system_operation && instruction[14:12] == PRIV;
    assign csr_emulated = system_operation && instruction[14:12] != PRIV && !csr_native;
    assign rs1_zero = instruction[19:15] == 0;
    // CSRRS and CSRRC write only with a nonzero rs1 or zimm field.
    assign csr_writes = instruction[13:12] == 2'b01 || !rs1_zero;

    // Bits 31:25 of a register or shift instruction are zero, except bit 30 of
    // SUB, SRA and SRAI.
    assign alu_legal = !(instruction[5] || instruction[13:12] == 2'b01) ||
        ({instruction[31], instruction[29:25]} == 0 &&
        (!instruction[30] || instruction[14:12] == SRL_SRA || (instruction[5] && instruction[14:12] == ADD_SUB)));
    assign privileged_legal = rs1_zero && instruction[11:7] == 0 &&
        instruction[31:20] inside {ECALL[31:20], EBREAK[31:20], MRET[31:20], WFI[31:20]};
    // Addresses with [11:10] = 2'b11 are read-only.
    assign csr_legal = instruction[14:12] != 3'b100 && csr_exists && !(csr_writes && instruction[31:30] == 2'b11);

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

            ITYPE, RTYPE: begin
                illegal = !alu_legal;
            end

            MISC_MEM: begin
                illegal = instruction[14:13] != 2'b00;
            end

            SYSTEM: begin
                illegal = instruction[14:12] == PRIV ? !privileged_legal : !csr_legal;
            end

            default: begin
                illegal = 1'b1;
            end
        endcase
    end

    assign replaced = interrupted || fetch_failed || illegal || data_failed;

    // The instruction that SERV receives. It ignores bits 1:0.
    always_comb begin : replacement
        cpu_instruction = instruction;
        if (replaced) begin
            // SERV traps on SYSTEM with funct3 and bit 21 zero, whatever the other
            // bits hold. With bit 20 set, as in EBREAK, it writes its PC to mtval. With
            // bits 20 and 3 clear, as in ECALL, it writes zero.
            cpu_instruction[6] = 1'b1;
            cpu_instruction[4] = 1'b1;
            cpu_instruction[14:12] = PRIV;
            cpu_instruction[21] = 1'b0;
            cpu_instruction[20] = !interrupted;
            cpu_instruction[3] = instruction[3] && !interrupted;
        end
        else if (csr_emulated) begin
            // Bit 20 turns every CSR address into that of mtvec, mepc or mtval.
            cpu_instruction[20] = 1'b1;
        end
        else if (privileged && instruction[22]) begin
            cpu_instruction[6] = 1'b0; // WFI becomes add x0, x0, x5.
        end
        else if (data_fence_i) begin
            // SERV executes FENCE and FENCE.I as loads without rd. FENCE.I would
            // be a halfword load, which traps on an odd address.
            cpu_instruction[12] = 1'b0;
        end
    end

    // An interrupt is due only where no lookup has started for this request, so a
    // lookup that waits is held until it completes. SERV receives the interrupt one
    // clock later, like a fetched instruction: in the first clock of cpu_request,
    // register_streams still writes the last bits of a CSR.
    assign boundary = cpu_request && !request_seen;
    assign interrupt = interrupt_ready && !held && (boundary || (cpu_request && sleeping));
    assign cpu_ack = (held && (csr_aligned || interrupted)) || (data_failed && data_request);
    assign instruction_read = cpu_request && !held && !sleeping && !interrupt;

    assign data_active = data_request && !data_failed;
    assign data_fence_i = instruction[12] && !instruction[6] && !instruction[4] && instruction[2];
    assign data_fence = data_active && instruction[2]; // Bit 2 separates MISC-MEM from LOAD and STORE.
    assign data_read = data_active && !instruction[2] && !instruction[5];
    assign data_write = data_active && instruction[5];

`ifndef SYNTHESIS
    bit finish_on_wfi;

    initial finish_on_wfi = $test$plusargs("FINISH_ON_WFI");
    assign wfi_stop = finish_on_wfi && instruction == WFI && !any_enabled;
`else
    assign wfi_stop = 1'b0;
`endif

    always_ff @(posedge clk or negedge n_rst) begin : instruction_sequence
        if (!n_rst) begin
            request_seen <= 1'b1;
            instruction <= '0;
            fetch_failed <= 1'b0;
            held <= 1'b0;
            sleeping <= 1'b0;
            interrupted <= 1'b0;
            data_failed <= 1'b1;
            halted <= 1'b0;
        end
        else begin
            request_seen <= cpu_request || cpu_reset;
            if (instruction_read) begin
                instruction <= instruction_data;
                fetch_failed <= instruction_error;
            end

            held <= (instruction_read && instruction_ready) || interrupt || (held && !cpu_ack);
            if (instruction_read || interrupt) begin
                interrupted <= interrupt;
            end

            // An illegal encoding or failed fetch that looks like WFI traps, which clears
            // sleeping. So does an interrupt, which leaves the last instruction in place.
            sleeping <= cpu_ack ? privileged && instruction[22] : sleeping && !wakeup && !trapped;
            // The first request after reset or after the trap clears data_failed.
            data_failed <= !cpu_request &&
                (data_failed || (data_active && !data_fence && data_ready && data_error));
            if (boundary && wfi_stop && !trapped) begin
                halted <= 1'b1;
            end
        end
    end

    // mcause code of a trap that is not an interrupt. SERV itself traps on a
    // misaligned jump target or data address, with the instruction unreplaced.
    always_comb begin : exception_code
        if (fetch_failed) begin
            exception = INSTRUCTION_ACCESS_FAULT[3:0];
        end
        else if (illegal) begin
            exception = ILLEGAL_INSTRUCTION[3:0];
        end
        else if (privileged) begin
            exception = instruction[20] ? BREAKPOINT[3:0] : ENVIRONMENT_CALL[3:0];
        end
        else if (instruction[6]) begin
            exception = INSTRUCTION_MISALIGNED[3:0];
        end
        else if (instruction[5]) begin
            exception = data_failed ? STORE_ACCESS_FAULT[3:0] : STORE_MISALIGNED[3:0];
        end
        else begin
            exception = data_failed ? LOAD_ACCESS_FAULT[3:0] : LOAD_MISALIGNED[3:0];
        end
    end

    // Register-file streams. SERV addresses port 0 to mtval exactly while it traps.
    assign trapped = write_index0[5];
    // register_streams starts a pass two clocks before SERV's first bit and reads the
    // two ports in turn. Only port 1 has a CSR index in a CSR or trap pass, so the
    // index bit tells the turns apart.
    assign slot = {rf_read_address[BEAT_W-2:0], rf_read_address[RF_ADDRESS_W-1]};
    assign csr_access = write_enable1 && !trapped && csr_emulated;

    // The address enters bufreg at the top during a load's or store's first pass,
    // so o_dbus_adr repeats it one clock later. The pass shifts one bit more than
    // address_bits holds. The trap's pass shifts the address out again.
    assign trap_value_selected = trapped && !interrupted && !fetch_failed && (data_failed || illegal);
    assign trap_value = data_failed ? address_bits[W-1:0] : instruction[32'(BEAT_W'(slot - 2)) * W +: W];

    always_comb begin : stream_replacement
        rf_write_stream0 = trap_value_selected ? trap_value : write_stream0;
        rf_write_stream1 = write_stream1;
        // Bits 1:0 of mtvec and mepc read zero.
        if (slot >= BEAT_W'(2) && slot < BEAT_W'(2 + (2 + W - 1) / W) && (write_index1[1] ^ write_index1[0])) begin
            rf_write_stream1 = W == 1 ? '0 : write_stream1 & ~W'(3);
        end
    end

    always_ff @(posedge clk or negedge n_rst) begin : pass_timing
        if (!n_rst) begin
            pass_delay <= '0;
        end
        else begin
            pass_delay <= {pass_delay[1:0], rf_read};
        end
    end

    always_ff @(posedge clk) begin : address_capture
        if (pass_delay[1] || pass_delay[2]) begin
            address_bits <= {data_address[31 -: W], address_bits[31:W]};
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
        .i_rdata1(csr_access ? csr_read_bits : read_stream1),
        .o_ibus_adr(instruction_address),
        .o_ibus_cyc(cpu_request),
        .i_ibus_rdt(cpu_instruction),
        .i_ibus_ack(cpu_ack),
        .o_dbus_adr(data_address),
        .o_dbus_dat(data_write_data),
        .o_dbus_sel(data_select),
        .o_dbus_we(), // instruction[5]
        .o_dbus_cyc(data_request),
        .i_dbus_rdt(data_read_data),
        .i_dbus_ack(data_active && data_ready && (data_fence || !data_error)),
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
        .i_wen0(write_enable0),
        .i_wen1(write_enable1 && !csr_access),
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

`ifdef PRISM_RETIREMENT_RECORDS
    // Retirement records (datapath_report_if.vh). Effects are collected while an
    // instruction runs; the record is published at the boundary that ends it.
    datapath_report_pkg::retirement_t retired;
    logic [63:0] order;
    logic [31:0] pc; // SERV's PC when it received the instruction
    logic rd_written;
    logic [31:0] rd_value;
    logic memory_completed;
    logic [31:0] memory_value;
    logic [31:0] lane_mask;
    logic [31:0] memory_address;
    logic [3:0] memory_mask;

    assign lane_mask = {{8{data_select[3]}}, {8{data_select[2]}}, {8{data_select[1]}}, {8{data_select[0]}}};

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
            if (cpu_ack && !data_failed) begin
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
            pc <= '0;
            rd_written <= 1'b0;
            rd_value <= '0;
            memory_completed <= 1'b0;
            memory_address <= '0;
            memory_mask <= '0;
            memory_value <= '0;
        end
        else begin
            retired <= '0;
            if (cpu_ack) begin
                pc <= instruction_address;
                rd_written <= 1'b0;
                memory_completed <= 1'b0;
            end

            if (write_enable0 && !trapped) begin
                rd_written <= 1'b1;
                rd_value <= {write_stream0, rd_value[31:W]};
            end

            if ((data_read || data_write) && data_ready && !data_error) begin
                memory_completed <= 1'b1;
                memory_address <= data_address;
                for (int lane = 3; lane >= 0; lane--) begin
                    if (data_select[lane]) begin
                        memory_address[1:0] <= 2'(lane);
                    end
                end
                memory_mask <= data_select;
                memory_value <= (data_write ? data_write_data : data_read_data) & lane_mask;
            end

            if (boundary) begin
                order <= order + 64'd1;
                retired.valid <= 1'b1;
                retired.order <= order;
                retired.pc <= pc;
                if (!(trapped && (interrupted || fetch_failed))) begin
                    retired.instruction <= instruction;
                    retired.rs1_value <= rs1_value;
                    retired.rs2_value <= rs2_value;
                end

                retired.pc_after <= instruction_address;
                retired.trap <= trapped;
                if (trapped) begin
                    retired.cause <= cause;
                end
                else begin
                    retired.rd_write <= rd_written;
                    retired.rd <= rd_written ? instruction[11:7] : '0;
                    retired.rd_value <= rd_written ? rd_value : '0;
                    retired.halt <= wfi_stop;
                    if (memory_completed) begin
                        retired.memory_completed <= 1'b1;
                        retired.memory_address <= memory_address;
                        if (instruction[5]) begin
                            retired.write_mask <= memory_mask;
                            retired.write_value <= memory_value;
                        end
                        else begin
                            retired.read_mask <= memory_mask;
                            retired.read_value <= memory_value;
                        end
                    end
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
