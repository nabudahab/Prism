`include "mmio_if.vh"
`include "memory_map_pkg.vh"

// Interrupt controller: 32 level-sensitive sources with an enable
// mask, 4-bit priorities and a claim/complete handshake through CURRENT_IRQ, in
// bus.clk's domain (mmio_if.vh). All harts share external_irq. Each hart h
// receives its retained machine software interrupt on software_irq[h].
//
// Offset    Name          Access  Fields and side effects
// 0x00      PENDING       RO      [31:0] live levels of installed sources
// 0x04      ENABLE        RW      [31:0] source enables; each enabled byte is
//                                 written. Bits of uninstalled sources stay 0.
// 0x08      ACTIVE        RO      [31:0] PENDING & ENABLE, excluding in-service
// 0x0C      ENABLE_SET    RW      [31:0] write-one sets ENABLE; reads ENABLE
// 0x10      ENABLE_CLEAR  RW      [31:0] write-one clears ENABLE; reads ENABLE
// 0x14      PRESENT       RO      [31:0] installed sources (PRESENT_MASK): bit n
//                                 is 1 when the SoC routes a device to source n
// 0x18      CURRENT_IRQ   RW      [5:0] full-word accesses only. A read returns
//                                 revalidated registered ID and claims it; writing an
//                                 in-service ID completes it.
// 0x1C      MSIP          RO      [NUM_HARTS-1:0] software interrupt pending
// 0x20      MSIP_SET      RW      write-one sets MSIP; reads MSIP
// 0x24      MSIP_CLEAR    RW      write-one clears MSIP; reads MSIP
// 0x100     PRIORITY_0    RW      [3:0] source 0 priority
// 0x104     PRIORITY_1    RW      [3:0] source 1 priority
// 0x108     PRIORITY_2    RW      [3:0] source 2 priority
// 0x10C     PRIORITY_3    RW      [3:0] source 3 priority
// 0x110     PRIORITY_4    RW      [3:0] source 4 priority
// 0x114     PRIORITY_5    RW      [3:0] source 5 priority
// 0x118     PRIORITY_6    RW      [3:0] source 6 priority
// 0x11C     PRIORITY_7    RW      [3:0] source 7 priority
// 0x120     PRIORITY_8    RW      [3:0] source 8 priority
// 0x124     PRIORITY_9    RW      [3:0] source 9 priority
// 0x128     PRIORITY_10   RW      [3:0] source 10 priority
// 0x12C     PRIORITY_11   RW      [3:0] source 11 priority
// 0x130     PRIORITY_12   RW      [3:0] source 12 priority
// 0x134     PRIORITY_13   RW      [3:0] source 13 priority
// 0x138     PRIORITY_14   RW      [3:0] source 14 priority
// 0x13C     PRIORITY_15   RW      [3:0] source 15 priority
// 0x140     PRIORITY_16   RW      [3:0] source 16 priority
// 0x144     PRIORITY_17   RW      [3:0] source 17 priority
// 0x148     PRIORITY_18   RW      [3:0] source 18 priority
// 0x14C     PRIORITY_19   RW      [3:0] source 19 priority
// 0x150     PRIORITY_20   RW      [3:0] source 20 priority
// 0x154     PRIORITY_21   RW      [3:0] source 21 priority
// 0x158     PRIORITY_22   RW      [3:0] source 22 priority
// 0x15C     PRIORITY_23   RW      [3:0] source 23 priority
// 0x160     PRIORITY_24   RW      [3:0] source 24 priority
// 0x164     PRIORITY_25   RW      [3:0] source 25 priority
// 0x168     PRIORITY_26   RW      [3:0] source 26 priority
// 0x16C     PRIORITY_27   RW      [3:0] source 27 priority
// 0x170     PRIORITY_28   RW      [3:0] source 28 priority
// 0x174     PRIORITY_29   RW      [3:0] source 29 priority
// 0x178     PRIORITY_30   RW      [3:0] source 30 priority
// 0x17C     PRIORITY_31   RW      [3:0] source 31 priority
//
// PRIORITY_n is written only when byte 0 is enabled and resets to 1.
//
// Arbitration samples ACTIVE and priorities each rising edge. The registered
// winner drives external_irq and CURRENT_IRQ one clock after a source becomes eligible.
// Higher priorities win; ties go to the lower source number. Priority 0 remains
// eligible; only ENABLE masks a source. PENDING and ACTIVE expose live state.
// Claim: a CURRENT_IRQ read rechecks the registered winner against live ACTIVE
// at completion. It returns ID n + 1 and marks that source in service, or returns
// 0 if the winner is absent, masked, dropped or already in service. Firmware
// retries an empty claim. A higher-priority arrival or priority write takes
// effect at the next arbitration sample; it does not replace a valid registered
// claim within the cycle. Back-to-back claims cannot claim the same source.
// external_irq can remain high for one clock after the winner becomes ineligible.
// Complete: write the same ID back. Completion clears only the in-service bit,
// so clear the source device first or its held level is claimed again.
//
// ENABLE_SET, ENABLE_CLEAR, MSIP_SET and MSIP_CLEAR act on the enabled bytes.
// MSIP bits at or above NUM_HARTS read zero and ignore writes. ready is always high,
// so every access completes in the cycle it is presented. These complete with
// error and have no effect: offsets 0x28-0xFF and 0x180-0x1FF, unaligned
// beats, empty or two-word masks, writes to PENDING, ACTIVE, PRESENT or MSIP,
// CURRENT_IRQ accesses that do not enable all four bytes, and completion of an
// ID that is not in service. Reset clears ENABLE and in-service, sets every
// priority to 1 and clears MSIP. NUM_HARTS is in 1..32.
module irq_controller #(
    // 512-byte aligned (checked at elaboration); compared with address[31:9].
    parameter logic [31:0] BASE_ADDRESS = memory_map_pkg::IRQ_BASE,
    // Installed sources; the SoC builder sets it from the routed sources.
    parameter logic [31:0] PRESENT_MASK = 32'hffffffff,
    parameter int NUM_HARTS = 1
) (
    mmio_if.device bus, // bus.clk and asynchronous active-low bus.n_rst
    input logic [31:0] sources, // levels, synchronous to bus.clk; hold until serviced
    output logic external_irq, // level: registered arbitration winner is nonzero
    output logic [NUM_HARTS-1:0] software_irq
);
    // Values of index (offset / 4) for the registers in the table above.
    localparam logic [6:0] PENDING = 7'd0;
    localparam logic [6:0] ENABLE = 7'd1;
    localparam logic [6:0] ACTIVE = 7'd2;
    localparam logic [6:0] ENABLE_SET = 7'd3;
    localparam logic [6:0] ENABLE_CLEAR = 7'd4;
    localparam logic [6:0] PRESENT = 7'd5;
    localparam logic [6:0] CURRENT_IRQ = 7'd6;
    localparam logic [6:0] MSIP = 7'd7;
    localparam logic [6:0] MSIP_SET = 7'd8;
    localparam logic [6:0] MSIP_CLEAR = 7'd9;

    logic upper; // upper word of the beat
    logic valid_lanes; // nonempty mask contained in one word
    logic selected; // aligned address within this bank
    logic priority_access; // index 64-95: PRIORITY_0 through PRIORITY_31
    logic [6:0] index; // register number, offset / 4
    logic [3:0] lanes; // byte enables within the selected word
    logic read_only_write; // store to PENDING, ACTIVE, PRESENT or MSIP
    logic invalid_completion; // written CURRENT_IRQ ID is 0, above 32 or not in service
    logic current_irq_error; // partial CURRENT_IRQ access or invalid completion

    logic [31:0] enables; // ENABLE mask for installed sources
    logic [31:0] pending; // PENDING: current installed source levels
    logic [31:0] active; // ACTIVE: enabled levels eligible for claim
    logic [31:0] in_service; // claimed IDs awaiting completion
    logic [31:0] write_data; // CPU to device: the value being stored
    logic [31:0] read_data; // device to CPU: the value returned to a load
    logic [31:0] write_mask; // enabled bytes expanded into bit masks

    logic [3:0] priorities [32]; // PRIORITY_0 through PRIORITY_31
    logic [5:0] winner; // registered source ID, or zero
    logic [5:0] claim_id; // registered ID revalidated against live ACTIVE

    assign upper = |bus.byte_enable[7:4];
    assign lanes = upper ? bus.byte_enable[7:4] : bus.byte_enable[3:0];
    assign valid_lanes = |lanes && !(upper && |bus.byte_enable[3:0]);
    assign index = {bus.address[8:3], upper};
    assign priority_access = index >= 64 && index < 96;
    assign selected = bus.address[31:9] == BASE_ADDRESS[31:9] && bus.address[2:0] == 0 &&
                      (index < 10 || priority_access);
    assign write_data = upper ? bus.write_data[63:32] : bus.write_data[31:0];

    assign pending = sources & PRESENT_MASK;
    assign active = pending & enables & ~in_service;
    assign external_irq = winner != 0;
    assign claim_id = winner != 0 && active[5'(winner - 6'd1)] ? winner : 6'b0;

    // A balanced tournament bounds arbitration to five comparisons. The left
    // subtree contains lower IDs, so it wins equal priorities.
    for (genvar node = 1; node < 64; node++) begin : arbitration
        logic [5:0] id; // subtree winner; root 1, source leaves 32..63
        logic [3:0] source_priority;

        if (node >= 32) begin : leaf
            assign id = active[node - 32] ? 6'(node - 31) : 6'b0;
            assign source_priority = priorities[node - 32];
        end
        else begin : branch
            always_comb begin
                if (arbitration[2 * node].id != 0 &&
                    (arbitration[2 * node + 1].id == 0 ||
                     arbitration[2 * node].source_priority >= arbitration[2 * node + 1].source_priority)) begin
                    id = arbitration[2 * node].id;
                    source_priority = arbitration[2 * node].source_priority;
                end
                else begin
                    id = arbitration[2 * node + 1].id;
                    source_priority = arbitration[2 * node + 1].source_priority;
                end
            end
        end
    end

    always_ff @(posedge bus.clk or negedge bus.n_rst) begin
        if (!bus.n_rst) begin
            winner <= 0;
        end
        else begin
            winner <= arbitration[1].id;
        end
    end

    assign bus.ready = 1;
    assign read_only_write = bus.write && index inside {PENDING, ACTIVE, PRESENT, MSIP};
    assign invalid_completion = write_data == 0 || write_data > 32 || !in_service[5'(write_data - 1)];
    assign current_irq_error = index == CURRENT_IRQ && (lanes != 4'hf || (bus.write && invalid_completion));
    assign bus.error = !selected || !valid_lanes || read_only_write || current_irq_error;

    always_comb begin
        // Read multiplexer: index selects the register whose value drives
        // read_data. The CPU samples it when a load completes.
        case (index)
            PENDING: begin
                read_data = pending;
            end

            ACTIVE: begin
                read_data = active;
            end

            PRESENT: begin
                read_data = PRESENT_MASK;
            end

            // The ID claimed on completion.
            CURRENT_IRQ: begin
                read_data = {26'b0, claim_id};
            end

            MSIP, MSIP_SET, MSIP_CLEAR: begin
                read_data = 32'(software_irq);
            end

            // Priority words return their nibble; ENABLE aliases return ENABLE.
            default: begin
                read_data = priority_access ? {28'b0, priorities[index[4:0]]} : enables;
            end
        endcase

        for (int b = 0; b < 4; b++) begin
            write_mask[8*b +: 8] = {8{lanes[b]}};
        end
    end

    assign bus.read_data = upper ? {read_data, 32'b0} : {32'b0, read_data};

    always_ff @(posedge bus.clk or negedge bus.n_rst) begin
        if (!bus.n_rst) begin
            enables <= 0;
            in_service <= 0;
            software_irq <= '0;
            for (int source_id = 0; source_id < 32; source_id++) begin
                priorities[source_id] <= 1;
            end
        end
        else if (bus.valid && !bus.error) begin
            // ready is always high, so this is an error-free completion. A
            // CURRENT_IRQ read claims the returned ID exactly once.
            if (!bus.write && index == CURRENT_IRQ && claim_id != 0) begin
                in_service[5'(claim_id - 6'd1)] <= 1;
            end

            // Write decode: enabled bytes change masks; CURRENT_IRQ requires
            // a full word and a currently in-service ID, checked by bus.error.
            if (bus.write) begin
                case (index)
                    // Merge enabled bytes.
                    ENABLE: begin
                        enables <= ((enables & ~write_mask) | (write_data & write_mask)) & PRESENT_MASK;
                    end

                    // Enable selected installed sources.
                    ENABLE_SET: begin
                        enables <= enables | (write_data & write_mask & PRESENT_MASK);
                    end

                    ENABLE_CLEAR: begin
                        enables <= enables & ~(write_data & write_mask);
                    end

                    // Complete the written claim ID. Completion releases the
                    // claim; the source owns its level.
                    CURRENT_IRQ: begin
                        in_service[5'(write_data - 1)] <= 0;
                    end

                    MSIP_SET: begin
                        software_irq <= software_irq | NUM_HARTS'(write_data & write_mask);
                    end

                    MSIP_CLEAR: begin
                        software_irq <= software_irq & ~NUM_HARTS'(write_data & write_mask);
                    end

                    // PRIORITY_0 through PRIORITY_31: update the low nibble.
                    default: begin
                        if (priority_access && lanes[0]) begin
                            priorities[index[4:0]] <= write_data[3:0];
                        end
                    end
                endcase
            end
        end
    end

    initial begin
        if (NUM_HARTS < 1 || NUM_HARTS > 32) begin
            $fatal(1, "IRQ controller requires NUM_HARTS in 1..32");
        end
        if (BASE_ADDRESS[8:0] != 0) begin
            $fatal(1, "IRQ controller base requires 512-byte alignment");
        end
    end
endmodule
