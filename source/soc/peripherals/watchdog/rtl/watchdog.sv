`include "mmio_if.vh"

// Bus-clock watchdog with keyed reload and sticky warning/expiry interrupts.
// BASE_ADDRESS is eight-byte aligned. EXEMPT_WORDS spans the map's highest exempt
// bit; EXEMPT_MASK admits installed eligible blocks. bus follows mmio_if.vh.
// bus.n_rst resets the counting part. board_n_rst resets EXEMPT, RESET_CAUSE and
// the request flop, and releases on bus.clk. reset_request stays high until
// reset_acknowledge confirms the sequencer's assertion hold. exempt holds the
// EXEMPT words sampled on the request edge. irq is a masked level.
//
// Offset  Name         Access  Fields and side effects
// 0x00    CONTROL      RW      [0] ENABLE. A disabled-to-enabled write loads
//                              TIMEOUT; clearing ENABLE stops and zeroes COUNT.
//                              [1] RESET_ENABLE gates the SoC reset request.
//                              With RESET_ENABLE clear, ENABLE clears EXPIRED
//                              when starting; RESET_ENABLE must stay clear.
// 0x04    TIMEOUT      RW      [31:0] TICKS, nonzero; resets to 1. Writable only
//                              while ACTIVE is clear; enabled bytes merge and a
//                              merged zero errors.
// 0x08    PRETIMEOUT   RW      [31:0] TICKS; resets to 0 (warning disabled).
//                              Writable only while ACTIVE is clear; enabled
//                              bytes merge. Enabling requires
//                              PRETIMEOUT.TICKS < TIMEOUT.TICKS.
// 0x0C    COUNT        RO      [31:0] TICKS left before expiry; resets to 0.
// 0x10    FEED         WO      [31:0] KEY = 0x51f15eed, with all four bytes
//                              enabled. Reloads an active timer, or clears
//                              EXPIRED and restarts with RESET_ENABLE clear;
//                              other writes error. Reads return 0.
// 0x14    STATUS       RO      [0] ACTIVE, [1] EXPIRED; reset or interrupt-only
//                              ENABLE/FEED rearm clears EXPIRED.
// 0x18    IRQ_ENABLE   RW      [0] PRETIMEOUT, [1] EXPIRY; resets to 0.
// 0x1C    IRQ_PENDING  RO/W1C  [0] PRETIMEOUT, [1] EXPIRY; resets to 0.
// 0x20    RESET_CAUSE  RO/W1C  [0] WATCHDOG; reset request sets it, board_n_rst clears
//                              it. Survives bus.n_rst; event wins W1C.
// 0x24    EXEMPT0      RW      [31:0] BLOCKS; set bits preserve installed blocks.
//                              EXEMPT1.. follow at +4 per word. Enabled bytes
//                              merge; board_n_rst clears every word. Absent
//                              blocks read zero and ignore writes.
//
// Registers are 32-bit words. CONTROL, IRQ_ENABLE and IRQ_PENDING effects need
// the word's byte 0. Empty or mixed-word masks, misaligned beats, addresses
// outside the (36 + 4*EXEMPT_WORDS)-byte bank, writes to COUNT or STATUS,
// writes to TIMEOUT or PRETIMEOUT while ACTIVE, and rejected ENABLE or FEED writes complete with
// error and zero read data.
//
// Enable/feed loads TIMEOUT on completion; expiry follows after that many
// rising bus.clk edges. A successful disable or feed wins over that edge's
// countdown and events. Pending bits survive feed and disable/re-enable;
// events win over simultaneous W1C. Expiry stops the timer until reset or
// interrupt-only rearm.
// CONTROL, COUNT and STATUS reset to zero.
module watchdog #(
    parameter logic [31:0] BASE_ADDRESS = 32'h40060000,
    parameter int EXEMPT_WORDS = 1,
    parameter logic [EXEMPT_WORDS-1:0][31:0] EXEMPT_MASK = '0
) (
    mmio_if.device bus,
    output logic reset_request,
    output logic irq,
    input logic board_n_rst,
    input tri0 reset_acknowledge,
    output logic [EXEMPT_WORDS-1:0][31:0] exempt
);
    localparam int unsigned CONTROL = 0;
    localparam int unsigned TIMEOUT = 1;
    localparam int unsigned PRETIMEOUT = 2;
    localparam int unsigned COUNT = 3;
    localparam int unsigned FEED = 4;
    localparam int unsigned STATUS = 5;
    localparam int unsigned IRQ_ENABLE = 6;
    localparam int unsigned IRQ_PENDING = 7;
    localparam int unsigned RESET_CAUSE = 8;
    localparam logic [31:0] FEED_KEY = 32'h51f15eed; // FEED.KEY full-word acceptance token

    logic [EXEMPT_WORDS-1:0][31:0] exempt_config; // board-reset-domain register words
    logic watchdog_cause; // board-reset domain
    logic clear_cause;
    logic enabled;
    logic reset_enabled;
    logic expired; // sticky deadline status
    logic [31:0] timeout_ticks;
    logic [31:0] pretimeout_ticks;
    logic [31:0] count;
    logic [1:0] irq_enable;
    logic [1:0] irq_pending;

    logic upper; // selected half of the host's 64-bit beat
    logic [3:0] lanes; // byte enables within the selected register
    logic [32:0] offset; // wide subtraction preserves out-of-bank rejection
    logic [31:0] index;
    logic [31:0] write_data; // host to register
    logic [31:0] read_data; // register to host, before beat-half placement
    logic [31:0] byte_mask;
    logic [31:0] merged_timeout;
    logic [31:0] merged_pretimeout;
    logic legal;
    logic write_complete;
    logic control_write;
    logic feed_complete;
    logic thresholds_valid;
    logic feed_allowed;
    logic stop_count;
    logic start_count;
    logic tick;
    logic pretimeout_event;
    logic expiry_event;
    logic [1:0] clear_pending;

    // Upper lanes select address +4 even for a mixed-word mask; legality below
    // rejects that mask before it can change a register.
    assign upper = |bus.byte_enable[7:4];
    assign lanes = upper ? bus.byte_enable[7:4] : bus.byte_enable[3:0];
    assign offset = {1'b0, bus.address} + (upper ? 33'd4 : 33'd0) - {1'b0, BASE_ADDRESS};
    assign index = {1'b0, offset[32:2]};
    assign write_data = upper ? bus.write_data[63:32] : bus.write_data[31:0];
    for (genvar lane = 0; lane < 4; lane++) begin : write_lanes
        assign byte_mask[8*lane +: 8] = {8{lanes[lane]}};
    end
    assign merged_timeout = (timeout_ticks & ~byte_mask) | (write_data & byte_mask);
    assign merged_pretimeout = (pretimeout_ticks & ~byte_mask) | (write_data & byte_mask);
    assign thresholds_valid = pretimeout_ticks < timeout_ticks;
    assign feed_allowed = (enabled && !expired) || (expired && !reset_enabled && thresholds_valid);

    // Validate the complete address before using its word index. Configuration
    // can pass through an inconsistent threshold pair while disabled; ENABLE
    // validates the pair. Rearm after expiry requires RESET_ENABLE clear in both
    // the stored control and the enabling write.
    always_comb begin
        legal = BASE_ADDRESS[2:0] == 3'b000 && bus.address[2:0] == 3'b000 &&
            offset < 33'(36 + 4 * EXEMPT_WORDS) && (|lanes) && !(upper && |bus.byte_enable[3:0]);
        if (bus.write) begin
            case (index)
                CONTROL: begin
                    // Byte 0 owns ENABLE; a high-byte-only write is harmless.
                    if (lanes[0] && write_data[0] &&
                            (!thresholds_valid || (expired && (reset_enabled || write_data[1])))) begin
                        legal = 1'b0;
                    end
                end

                TIMEOUT: begin
                    // Reject zero after the byte merge, preserving the old value.
                    if (enabled || merged_timeout == 32'b0) begin
                        legal = 1'b0;
                    end
                end

                PRETIMEOUT: begin
                    // Threshold ordering is checked when enabling the timer.
                    if (enabled) begin
                        legal = 1'b0;
                    end
                end

                COUNT, STATUS: begin
                    // Read-only writes error even when byte 0 is excluded.
                    legal = 1'b0;
                end

                FEED: begin
                    // The key and all four lanes participate in one completion.
                    // An X/Z key cannot reload or suppress the deadline.
                    if (lanes != 4'b1111 || write_data !== FEED_KEY || !feed_allowed) begin
                        legal = 1'b0;
                    end
                end

                default: begin
                end
            endcase
        end
    end

    // Every beat completes immediately. Error responses return zero data;
    // write_complete suppresses all bus-initiated effects on rejected beats.
    assign bus.ready = 1'b1;
    assign bus.error = !legal;
    assign bus.read_data = legal ? (upper ? {read_data, 32'b0} : {32'b0, read_data}) : 64'b0;
    assign write_complete = bus.valid && bus.ready && !bus.error && bus.write;
    // Each valid && ready edge is a separate operation, including consecutive
    // edges with valid held high. Repeating ENABLE while active keeps its age.
    assign control_write = write_complete && index == CONTROL && lanes[0];
    assign feed_complete = write_complete && index == FEED;
    assign stop_count = control_write && !write_data[0];
    assign start_count = control_write && write_data[0] && !enabled;
    // Successful stop/feed suppress both event detection and decrement on their
    // completion edge. Failed operations leave the autonomous countdown running.
    assign tick = enabled && !stop_count && !feed_complete;
    // A monotonically decreasing interval crosses its warning threshold once
    // per load. PRETIMEOUT zero suppresses warning even on the expiry edge.
    assign pretimeout_event = tick && pretimeout_ticks != 32'b0 && count > 32'd1 &&
        count - 32'd1 == pretimeout_ticks;
    assign expiry_event = tick && count == 32'd1;
    assign clear_pending = (write_complete && index == IRQ_PENDING && lanes[0]) ? write_data[1:0] : 2'b00;

    assign clear_cause = write_complete && index == RESET_CAUSE && lanes[0] && write_data[0];

    // The request and exempt words survive the counting-part reset. A request
    // wins acknowledgment and W1C on its expiry edge; the sequencer snapshots
    // EXEMPT before asserting the counting-part reset.
    always_ff @(posedge bus.clk or negedge board_n_rst) begin
        if (!board_n_rst) begin
            watchdog_cause <= 1'b0;
            reset_request <= 1'b0;
            exempt <= '0;
            exempt_config <= '0;
        end
        else begin
            if (expiry_event && reset_enabled) begin
                watchdog_cause <= 1'b1;
                reset_request <= 1'b1;
                exempt <= exempt_config;
            end
            else begin
                if (clear_cause) begin
                    watchdog_cause <= 1'b0;
                end
                if (reset_acknowledge) begin
                    reset_request <= 1'b0;
                end
            end
            for (int word_index = 0; word_index < EXEMPT_WORDS; word_index++) begin
                if (write_complete && index == 32'(9 + word_index)) begin
                    exempt_config[word_index] <= ((exempt_config[word_index] & ~byte_mask) |
                        (write_data & byte_mask)) & EXEMPT_MASK[word_index];
                end
            end
        end
    end

    assign irq = |(irq_pending & irq_enable);

    // Reads expose the whole selected word for any legal subset of its lanes.
    // FEED reads zero; observing COUNT or STATUS leaves the deadline intact.
    always_comb begin
        case (index)
            CONTROL: begin
                read_data = {30'b0, reset_enabled, enabled};
            end

            TIMEOUT: begin
                read_data = timeout_ticks;
            end

            PRETIMEOUT: begin
                read_data = pretimeout_ticks;
            end

            COUNT: begin
                read_data = count;
            end

            STATUS: begin
                read_data = {30'b0, expired, enabled};
            end

            IRQ_ENABLE: begin
                read_data = {30'b0, irq_enable};
            end

            IRQ_PENDING: begin
                read_data = {30'b0, irq_pending};
            end

            RESET_CAUSE: begin
                read_data = {31'b0, watchdog_cause};
            end

            default: begin
                read_data = 32'b0;
                for (int word_index = 0; word_index < EXEMPT_WORDS; word_index++) begin
                    if (index == 32'(9 + word_index)) begin
                        read_data = exempt_config[word_index];
                    end
                end
            end
        endcase
    end

    always_ff @(posedge bus.clk or negedge bus.n_rst) begin
        if (!bus.n_rst) begin
            enabled <= 1'b0;
            reset_enabled <= 1'b0;
            expired <= 1'b0;
            timeout_ticks <= 32'd1;
            pretimeout_ticks <= 32'b0;
            count <= 32'b0;
            irq_enable <= 2'b00;
            irq_pending <= 2'b00;
        end
        else begin
            // Event capture follows W1C in the expression, so an event on the
            // completion edge wins. Feed and disable leave pending bits set.
            irq_pending <= (irq_pending & ~clear_pending) | {expiry_event, pretimeout_event};

            if (control_write) begin
                reset_enabled <= write_data[1];
            end
            if (write_complete) begin
                case (index)
                    TIMEOUT: begin
                        timeout_ticks <= merged_timeout;
                    end

                    PRETIMEOUT: begin
                        pretimeout_ticks <= merged_pretimeout;
                    end

                    IRQ_ENABLE: begin
                        // Reserved bytes preserve the two interrupt mask bits.
                        if (lanes[0]) begin
                            irq_enable <= write_data[1:0];
                        end
                    end

                    default: begin
                    end
                endcase
            end

            // Stop/feed takes priority over the deadline. A load starts a full
            // TIMEOUT interval on the following edge and clears interrupt-only expiry.
            if (stop_count) begin
                enabled <= 1'b0;
                count <= 32'b0;
            end
            else if (start_count || feed_complete) begin
                expired <= 1'b0;
                enabled <= 1'b1;
                count <= timeout_ticks;
            end
            else if (tick) begin
                count <= count - 32'd1;
                if (expiry_event) begin
                    enabled <= 1'b0;
                    expired <= 1'b1;
                end
            end
        end
    end
endmodule
