`ifndef CSR_FILE
`define CSR_FILE
`include "riscv_pkg.vh"
`include "core_uarch_pkg.vh"
`include "csr_file_if.vh"

// Machine CSR storage and counter updates. Reads are combinational; software
// writes and hardware trap/return updates are applied on the rising edge.
// Active-low asynchronous reset clears state except fixed machine MPP bits.
// core_uarch_pkg owns the ISA; EXTENSIONS must equal its derived mask.
// HART_ID supplies read-only mhartid. Decode traps on addresses outside
// csr_implemented (core_uarch_pkg.vh), so every read below names real state.
// MWBERR (0x7c0) records D-cache write-back failures: [31:2] LINE, the first
// lost line's address; [1] OVERFLOW, another line was lost while VALID was
// set; [0] VALID, drives mip bit 16. Software can only clear VALID/OVERFLOW.
module csr_file #(
    parameter logic [31:0] HART_ID = 32'd0,
    parameter logic [25:0] EXTENSIONS = core_uarch_pkg::ISA_EXTENSIONS
) (
    input logic clk,
    input logic n_rst,
    csr_file_if.rf csrfif
);
    if (EXTENSIONS != core_uarch_pkg::ISA_EXTENSIONS) begin : inconsistent_uarch
        $error("EXTENSIONS is derived from core_uarch_pkg; edit that package instead");
    end
    import riscv_pkg::*;
    import core_uarch_pkg::*;

    // Read-only MISA: MXL=1 (XLEN 32) in [31:30], EXTENSIONS in [25:0]. The
    // datapath selects decode and arithmetic units from the same mask.
    localparam word_t MISA = {2'b01, 4'b0, EXTENSIONS};
    // MISA.A/C/E/I/M are bits 0/2/4/8/12; exactly one integer base must be present.
    if (!(EXTENSIONS[8] ^ EXTENSIONS[4]) || |(EXTENSIONS & ~26'h0001115)) begin : unsupported_extensions
        $error("Base EXTENSIONS requires exactly one of I or E, with optional M, A and C");
    end
    csr_state_t state;
    csr_state_t next_state;

    // Expose machine state to datapath trap and return logic.
    assign csrfif.mepc_value = state.mepc;
    assign csrfif.mtvec_value = state.mtvec;
    assign csrfif.mstatus_value = state.mstatus;
    assign csrfif.mie_value = state.mie;
    // mip bit 16 is MWBERR.VALID itself rather than a second register.
    word_t mip;
    assign mip = state.mip | (word_t'(state.mwberr[0]) << MIP_WBEIP_BIT);
    assign csrfif.mip_value = mip;

    // Precompute eligibility from the complete CSR next state, including
    // software writes, trap/MRET priority and MWBERR record/clear priority.
    // All MIP sources are stored: device levels enter next_state.mip below,
    // and WBEIP aliases next_state.mwberr.VALID. Sampling this expression with
    // state makes the summary equal MSTATUS.MIE && |(MIE & MIP & mask) after
    // every rising edge, without another cycle of interrupt latency.
    word_t next_mip;
    assign next_mip = next_state.mip | (word_t'(next_state.mwberr[0]) << MIP_WBEIP_BIT);

    always_ff @(posedge clk, negedge n_rst) begin
        if (!n_rst) begin
            state <= '0;
            csrfif.interrupt_pending <= 1'b0;
            state.mstatus <= MSTATUS_MPP_MASK; // MPP is fixed to machine mode.
        end
        else begin
            state <= next_state;
            csrfif.interrupt_pending <= next_state.mstatus[MSTATUS_MIE_BIT] &&
                |(next_state.mie & next_mip & MIE_MACHINE_MASK);
        end
    end

    // Custom read-only counters wrap modulo 2^32. Each event enables its
    // own increment so a late event need only select the register enable.
    word_t transfers;
    word_t redirects;
    word_t fetch_waits;
    word_t data_waits;
    if (EVENT_COUNTERS) begin : count_events
        always_ff @(posedge clk or negedge n_rst) begin
            if (!n_rst) begin
                transfers <= '0;
                redirects <= '0;
                fetch_waits <= '0;
                data_waits <= '0;
            end
            else begin
                if (csrfif.events.transfer) begin
                    transfers <= transfers + 32'd1;
                end
                if (csrfif.events.redirect) begin
                    redirects <= redirects + 32'd1;
                end
                if (csrfif.events.fetch_wait) begin
                    fetch_waits <= fetch_waits + 32'd1;
                end
                if (csrfif.events.data_wait) begin
                    data_waits <= data_waits + 32'd1;
                end
            end
        end
    end
    else begin : no_events
        assign transfers = '0;
        assign redirects = '0;
        assign fetch_waits = '0;
        assign data_waits = '0;
    end

    // Combinational read mux. MISA/MHARTID are constants; MSTATUSH is zero.
    // Software writes to these, MIP and unknown addresses leave state intact.
    csridx_t read_address;
    assign read_address = csrfif.read_request.enable ? csrfif.read_request.address : '0;

    always_comb begin
        csrfif.read_response = '0;
        case (read_address)
            CSR_CONTROL_TRANSFERS: begin
                csrfif.read_response = transfers;
            end

            CSR_REDIRECTS: begin
                csrfif.read_response = redirects;
            end

            CSR_FETCH_WAITS: begin
                csrfif.read_response = fetch_waits;
            end

            CSR_DATA_WAITS: begin
                csrfif.read_response = data_waits;
            end

            CSR_MSTATUS: begin
                csrfif.read_response = state.mstatus;
            end

            CSR_MSTATUSH: begin
                csrfif.read_response = '0;
            end

            CSR_MIE: begin
                csrfif.read_response = state.mie;
            end

            CSR_MTVEC: begin
                csrfif.read_response = state.mtvec;
            end

            CSR_MSCRATCH: begin
                csrfif.read_response = state.mscratch;
            end

            CSR_MEPC: begin
                csrfif.read_response = state.mepc;
            end

            CSR_MCAUSE: begin
                csrfif.read_response = state.mcause;
            end

            CSR_MTVAL: begin
                csrfif.read_response = state.mtval;
            end

            CSR_MIP: begin
                csrfif.read_response = mip;
            end

            CSR_MISA: begin
                csrfif.read_response = MISA;
            end

            CSR_MHARTID: begin
                csrfif.read_response = HART_ID;
            end

            CSR_MCYCLE: begin
                csrfif.read_response = state.mcycle[31:0];
            end

            CSR_MCYCLEH: begin
                csrfif.read_response = state.mcycle[63:32];
            end

            CSR_MINSTRET: begin
                csrfif.read_response = state.minstret[31:0];
            end

            CSR_MINSTRETH: begin
                csrfif.read_response = state.minstret[63:32];
            end

            CSR_MWBERR: begin
                csrfif.read_response = state.mwberr;
            end

            // Read-only user counter aliases.
            12'hC00: begin
                csrfif.read_response = state.mcycle[31:0];
            end

            12'hC80: begin
                csrfif.read_response = state.mcycle[63:32];
            end

            12'hC02: begin
                csrfif.read_response = state.minstret[31:0];
            end

            12'hC82: begin
                csrfif.read_response = state.minstret[63:32];
            end

            // mcounteren, menvcfg(h), mcountinhibit and the ID registers read
            // zero; writes to them are ignored.
            default: begin
                ;
            end
        endcase
        // ID captures on the software writer's commit edge. Apply that
        // older replacement to the snapshot before the stored state updates.
        if (csrfif.read_request.enable && csrfif.write_request.enable &&
            csrfif.read_request.address == csrfif.write_request.address) begin
            csrfif.read_response = csr_apply_write(read_address, csrfif.read_response,
                csrfif.write_request.value);
        end
    end

    // The D-cache registers each write-back failure at a rising edge;
    // the next rising edge records it. Defer records while a writer holds
    // its MWBERR snapshot so a read-and-clear cannot erase an unseen loss.
    logic deferred_valid; // a lost line waits for the hold to end
    logic deferred_overflow; // more than one line was lost during the hold
    word_t deferred_line; // first line lost during the hold
    logic record_valid; // a lost line is recorded on this edge
    logic record_overflow;
    word_t record_line;
    always_comb begin
        record_valid = 1'b0;
        record_overflow = 1'b0;
        record_line = csrfif.writeback_error_line;
        if (!csrfif.writeback_error_hold) begin
            if (deferred_valid) begin
                record_valid = 1'b1;
                record_overflow = deferred_overflow || csrfif.writeback_error;
                record_line = deferred_line;
            end
            else begin
                record_valid = csrfif.writeback_error;
            end
        end
    end

    always_ff @(posedge clk, negedge n_rst) begin
        if (!n_rst) begin
            deferred_valid <= 1'b0;
            deferred_overflow <= 1'b0;
            deferred_line <= '0;
        end
        else if (!csrfif.writeback_error_hold) begin
            deferred_valid <= 1'b0;
            deferred_overflow <= 1'b0;
        end
        else if (csrfif.writeback_error) begin
            if (deferred_valid) begin
                deferred_overflow <= 1'b1;
            end
            else begin
                deferred_valid <= 1'b1;
                deferred_line <= csrfif.writeback_error_line;
            end
        end
    end

    // MSTATUS software writes retain only MIE/MPIE; MPP stays machine mode
    // and all other bits read zero. Keep its two-bit write selection separate
    // from wide CSR updates so the late WB enable does not serialize decoding.
    (* keep = "true" *) logic mstatus_address_match;
    logic writes_mstatus;
    logic software_mie;
    logic software_mpie;
    assign mstatus_address_match = csrfif.write_request.address == CSR_MSTATUS;
    assign writes_mstatus = csrfif.write_request.enable && mstatus_address_match;
    assign software_mie = writes_mstatus ? csrfif.write_request.value[MSTATUS_MIE_BIT]
        : state.mstatus[MSTATUS_MIE_BIT];
    assign software_mpie = writes_mstatus ? csrfif.write_request.value[MSTATUS_MPIE_BIT]
        : state.mstatus[MSTATUS_MPIE_BIT];

    always_comb begin
        logic writes_mcycle_low;
        logic writes_mcycle_high;
        logic writes_minstret;
        next_state = state;
        writes_mcycle_low = '0;
        writes_mcycle_high = '0;
        writes_minstret = '0;

        // Decode writes to the low and high counter halves independently.
        writes_mcycle_low = csrfif.write_request.enable &&
            csrfif.write_request.address == CSR_MCYCLE;
        writes_mcycle_high = csrfif.write_request.enable &&
            csrfif.write_request.address == CSR_MCYCLEH;
        writes_minstret = csrfif.write_request.enable &&
            ((csrfif.write_request.address == CSR_MINSTRET) ||
            (csrfif.write_request.address == CSR_MINSTRETH));
        // MIE is WARL: retain write-back-error, external, software and timer enables.
        if (csrfif.write_request.enable && csrfif.write_request.address == CSR_MIE) begin
            next_state.mie = csr_apply_write(CSR_MIE, state.mie, csrfif.write_request.value);
        end
        // MTVEC is WARL direct mode: force the low two bits to zero.
        if (csrfif.write_request.enable && csrfif.write_request.address == CSR_MTVEC) begin
            next_state.mtvec = csr_apply_write(CSR_MTVEC, state.mtvec, csrfif.write_request.value);
        end
        // MSCRATCH accepts all 32 software-written bits.
        if (csrfif.write_request.enable && csrfif.write_request.address == CSR_MSCRATCH) begin
            next_state.mscratch = csrfif.write_request.value;
        end
        // MEPC is WARL: 2-byte aligned with C, word-aligned otherwise.
        if (csrfif.write_request.enable && csrfif.write_request.address == CSR_MEPC) begin
            next_state.mepc = csr_apply_write(CSR_MEPC, state.mepc, csrfif.write_request.value);
        end
        // MCAUSE stores all 32 bits; trap entry below overrides software writes.
        if (csrfif.write_request.enable && csrfif.write_request.address == CSR_MCAUSE) begin
            next_state.mcause = csrfif.write_request.value;
        end
        // MTVAL stores all 32 bits; trap entry below supplies the selected fault value.
        if (csrfif.write_request.enable && csrfif.write_request.address == CSR_MTVAL) begin
            next_state.mtval = csrfif.write_request.value;
        end

        // MWBERR: a software write can only clear VALID/OVERFLOW. A record on
        // the same edge is applied afterwards, so it is never lost.
        if (csrfif.write_request.enable && csrfif.write_request.address == CSR_MWBERR) begin
            next_state.mwberr = csr_apply_write(CSR_MWBERR, state.mwberr, csrfif.write_request.value);
        end

        if (record_valid) begin
            if (next_state.mwberr[0]) begin
                next_state.mwberr[1] = 1'b1;
            end
            else begin
                next_state.mwberr = {record_line[31:2], record_overflow, 1'b1};
            end
        end

        // MCYCLE increments once per rising edge, including stalls and WFI,
        // unless an instruction in the pipeline sets or clears its bits.
        // Writing MCYCLE/MCYCLEH replaces that half and suppresses the whole
        // increment for this edge; the other half keeps its old value.
        if (!writes_mcycle_low && !writes_mcycle_high && !csrfif.mcycle_hold) begin
            next_state.mcycle = state.mcycle + 64'd1;
        end
        if (writes_mcycle_low) begin
            next_state.mcycle[31:0] = csrfif.write_request.value;
        end
        if (writes_mcycle_high) begin
            next_state.mcycle[63:32] = csrfif.write_request.value;
        end

        // A software counter write replaces its own retirement increment.
        // MRET retires through WB and supplies the ordinary one-bit event.
        if (!writes_minstret) begin
            next_state.minstret = state.minstret + 64'(csrfif.retired);
        end
        else begin
            if (csrfif.write_request.address == CSR_MINSTRET) begin
                next_state.minstret[31:0] = csrfif.write_request.value;
            end
            else begin
                next_state.minstret[63:32] = csrfif.write_request.value;
            end
        end

        // Hardware entry follows an older software write accepted on this edge.
        if (csrfif.trap_enter) begin
            next_state.mepc = {csrfif.trap_pc[31:PC_ZERO_BITS], PC_ZERO_BITS'(0)};
            next_state.mcause = csrfif.trap_cause;
            next_state.mtval = csrfif.trap_value;
        end

        // Compose MSTATUS as software write, then trap entry, then MRET.
        // With both hardware events, MIE returns to software_mie and MPIE=1;
        // this is sequential composition, not the MRET-only transformation.
        next_state.mstatus = MSTATUS_MPP_MASK;
        next_state.mstatus[MSTATUS_MIE_BIT] =
            ((!csrfif.trap_enter && !csrfif.mret) || (csrfif.trap_enter && csrfif.mret)) && software_mie ||
            (!csrfif.trap_enter && csrfif.mret && software_mpie);
        next_state.mstatus[MSTATUS_MPIE_BIT] = csrfif.mret ||
            (csrfif.trap_enter && software_mie) || (!csrfif.trap_enter && software_mpie);

        // Sample all three pending levels independently of global/source enables.
        // Software writes and trap entry do not clear the source device.
        next_state.mip[MIP_MEIP_BIT] = csrfif.irq_pending[MIP_MEIP_BIT];
        next_state.mip[MIP_MTIP_BIT] = csrfif.irq_pending[MIP_MTIP_BIT];
        next_state.mip[MIP_MSIP_BIT] = csrfif.irq_pending[MIP_MSIP_BIT];
    end
endmodule
`endif
