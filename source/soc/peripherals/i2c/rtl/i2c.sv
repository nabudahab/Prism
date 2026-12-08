`include "mmio_if.vh"
`include "memory_map_pkg.vh"

// Software-sequenced I2C controller on mmio_if.vh, clocked by bus.clk with
// asynchronous active-low bus.n_rst. scl_in/sda_in sample asynchronous pads;
// scl_low/sda_low request open-drain zero or release at the platform boundary.
// irq is a masked level. BASE_ADDRESS is eight-byte aligned, with 32 bytes of
// registers. RESET_DIVIDER packs HIGH_CYCLES/LOW_CYCLES; 500/500 targets 100 kHz
// at 100 MHz before synchronization overhead. RESET_TIMEOUT defaults to
// 1,000,000 clk cycles (10 ms at 100 MHz). Both timing parameters are clamped.
//
// Offset Name         Access Fields and side effects
// 0x00   TX_DATA      RW     VALUE[7:0], captured when WRITE is accepted.
// 0x04   RX_DATA      RO     VALUE[7:0]; byte-zero read consumes RX_VALID.
// 0x08   COMMAND      WO     START[0], STOP[1], WRITE[2], READ[3], NACK[4],
//                            RECOVER[5], ABORT[6]. Reads return zero.
//                            LOAD[8] with bytes 1 and 2 enabled copies
//                            DATA[23:16] into TX_DATA when the command,
//                            other than ABORT, is accepted; WRITE sends it.
// 0x0c   STATUS       RO     BUSY[0], ACTIVE[1], RX_VALID[2], LAST_NACK[3],
//                            SCL[4], SDA[5]; SCL/SDA are synchronized levels.
// 0x10   DIVIDER      RW     LOW_CYCLES[15:0], HIGH_CYCLES[31:16], minimum 4.
// 0x14   TIMEOUT      RW     CYCLES[31:0], minimum 16; total command deadline.
// 0x18   IRQ_ENABLE   RW     DONE[0], NACK[1], TIMEOUT[2], BUS_ERROR[3], ABORTED[4].
// 0x1c   IRQ_PENDING  RO/W1C Same five sticky events; same-edge event wins clear.
//                            DONE: every command end, including ABORT, timeout
//                            and BUS_ERROR. NACK: a WRITE's ninth-clock sample
//                            is high. TIMEOUT: the captured deadline expires.
//                            BUS_ERROR: a transmitted one samples low, or SDA
//                            is low before repeated START. ABORTED: ABORT
//                            accepted.
//
// DIVIDER/TIMEOUT merge enabled bytes. Other effects require word byte zero.
// Invalid masks, addresses, RO writes and commands complete with error and
// apply no bus operation. All beats complete immediately; see mmio_if.vh.
// START requires WRITE; software stages address7<<1|direction in TX_DATA.
// WRITE/READ transfer one byte; STOP may accompany it or finish ACTIVE alone.
// READ requires ACTIVE and RX_VALID clear; NACK releases SDA on the ninth clock.
// A byte completion without STOP holds SCL low and reloads its deadline for
// the software gap. Transfers/recovery snapshot DIVIDER/TIMEOUT. ABORT releases
// outputs on acceptance; timeout releases them at the captured deadline.
// RECOVER emits nine clocks and STOP. Reset releases outputs and clears state.
// tx_request and rx_request are DMA request levels (dma.sv) in the bus.clk
// domain. tx_request is high while COMMAND can start a command: the controller
// is idle and holds no unread RX byte, so a READ the DMA writes is legal once
// the bus is ACTIVE. rx_request is high while RX_DATA holds an unread byte.
module i2c #(
    parameter logic [31:0] BASE_ADDRESS = memory_map_pkg::I2C_BASE,
    parameter logic [31:0] RESET_DIVIDER = 32'h01f4_01f4,
    parameter logic [31:0] RESET_TIMEOUT = 32'd1000000
) (
    mmio_if.device bus,
    input logic scl_in,
    input logic sda_in,
    output logic scl_low,
    output logic sda_low,
    output logic irq,
    output logic tx_request, // COMMAND can start a command
    output logic rx_request // RX_DATA holds an unread byte
);
    // START establishes ownership; BIT/ACK shift one byte MSB first; BYTE_END
    // chooses STOP or an owned software gap. *_SETUP waits for synchronized
    // low before SDA changes; *_RISE waits out stretching before high timing.
    // STOP confirms both lines high; RECOVER counts nine complete high phases.
    typedef enum logic [4:0] {
        IDLE,
        BUS_FREE,
        RESTART_LOW,
        RESTART_RISE,
        RESTART_HIGH,
        START_HOLD,
        BIT_SETUP,
        BIT_LOW,
        BIT_RISE,
        BIT_HIGH,
        ACK_SETUP,
        ACK_LOW,
        ACK_RISE,
        ACK_HIGH,
        BYTE_END,
        STOP_SETUP,
        STOP_LOW,
        STOP_RISE,
        STOP_HIGH,
        STOP_RELEASE,
        STOP_FREE,
        RECOVER_SETUP,
        RECOVER_LOW,
        RECOVER_RISE,
        RECOVER_HIGH
    } state_t;

    localparam logic [7:0] CMD_START = 8'h01;
    localparam logic [7:0] CMD_STOP = 8'h02;
    localparam logic [7:0] CMD_WRITE = 8'h04;
    localparam logic [7:0] CMD_READ = 8'h08;
    localparam logic [7:0] CMD_NACK = 8'h10;
    localparam logic [7:0] CMD_RECOVER = 8'h20;
    localparam logic [7:0] CMD_ABORT = 8'h40;

    // Values of index for the registers in the table above.
    localparam logic [31:0] TX_DATA = 32'd0;
    localparam logic [31:0] RX_DATA = 32'd1;
    localparam logic [31:0] COMMAND = 32'd2;
    localparam logic [31:0] STATUS = 32'd3;
    localparam logic [31:0] DIVIDER = 32'd4;
    localparam logic [31:0] TIMEOUT = 32'd5;
    localparam logic [31:0] IRQ_ENABLE = 32'd6;
    localparam logic [31:0] IRQ_PENDING = 32'd7;

    logic upper; // enabled upper half of the 64-bit beat
    logic [3:0] lanes; // byte enables within the selected 32-bit word
    logic [31:0] offset; // original beat address relative to BASE_ADDRESS
    logic [31:0] index; // relative word index, including the selected half
    logic [31:0] write_data; // host-to-device selected word
    logic [31:0] read_data; // device-to-host selected word
    logic [31:0] byte_mask;
    logic legal;
    logic command_write; // COMMAND store with byte 0, before the legality check
    logic command_legal;
    logic write_complete;
    logic read_complete;
    logic launch; // accepted COMMAND other than ABORT
    logic abort_command;
    logic [7:0] command;
    logic command_start;
    logic command_stop;
    logic command_read;
    logic command_send;
    logic command_nack;
    logic command_load; // COMMAND.LOAD with the bytes that hold it and DATA
    logic [7:0] command_byte; // byte a WRITE launched by this access sends

    logic [7:0] tx_data;
    logic [7:0] rx_data;
    logic rx_valid;
    logic last_nack;
    logic [31:0] divider;
    logic [31:0] timeout_cycles;
    logic [4:0] irq_enable;
    logic [4:0] irq_pending;
    logic [31:0] merged_divider;
    logic [31:0] merged_timeout;

    (* ASYNC_REG = "TRUE" *) logic [1:0] scl_sync;
    (* ASYNC_REG = "TRUE" *) logic [1:0] sda_sync;
    logic scl_drive; // registered drive-low request
    logic sda_drive; // registered drive-low request
    state_t state;
    logic busy;
    logic active; // ownership extends across IDLE software gaps
    logic receive_byte; // captured READ option
    logic stop_after; // captured STOP option
    logic nack_after; // captured NACK option
    logic [7:0] shift_data; // captured TX byte or RX bits accumulated MSB first
    logic [2:0] bit_index;
    logic [3:0] recovery_pulses; // completed recovery pulses before this pulse
    logic [15:0] low_cycles; // DIVIDER.LOW_CYCLES captured at launch
    logic [15:0] high_cycles; // DIVIDER.HIGH_CYCLES captured at launch
    logic [15:0] phase_count; // clk edges left before a phase may advance
    logic [31:0] timeout_limit; // captured deadline reloaded for the owned gap
    logic [31:0] watchdog_count; // clk edges left in command or owned software gap

    // Software selects I2C timing above the four-cycle digital phase floor,
    // using clk frequency and the target's timing requirements.
    function automatic logic [31:0] clamp_divider(input logic [31:0] value);
        logic [15:0] low_value;
        logic [15:0] high_value;
        low_value = value[15:0] < 16'd4 ? 16'd4 : value[15:0];
        high_value = value[31:16] < 16'd4 ? 16'd4 : value[31:16];
        return {high_value, low_value};
    endfunction

    // Sixteen cycles is the register floor; software budgets the whole command,
    // including byte clocks, START/STOP and the target's stretching allowance.
    function automatic logic [31:0] clamp_timeout(input logic [31:0] value);
        return value < 32'd16 ? 32'd16 : value;
    endfunction

    // The 8-byte beat address stays intact. The selected half supplies +4;
    // subtracting the full base prevents aliases outside the 32-byte window.
    assign upper = |bus.byte_enable[7:4];
    assign lanes = upper ? bus.byte_enable[7:4] : bus.byte_enable[3:0];
    assign offset = bus.address - BASE_ADDRESS;
    assign index = (offset >> 2) + {31'b0, upper};
    assign write_data = upper ? bus.write_data[63:32] : bus.write_data[31:0];
    for (genvar lane = 0; lane < 4; lane++) begin : write_lanes
        assign byte_mask[8*lane +: 8] = {8{lanes[lane]}};
    end
    assign merged_divider = (divider & ~byte_mask) | (write_data & byte_mask);
    assign merged_timeout = (timeout_cycles & ~byte_mask) | (write_data & byte_mask);
    assign command = write_data[7:0];
    assign command_start = |(command & CMD_START);
    assign command_stop = |(command & CMD_STOP);
    assign command_send = |(command & CMD_WRITE);
    assign command_read = |(command & CMD_READ);
    assign command_nack = |(command & CMD_NACK);
    assign command_load = lanes[1] && lanes[2] && write_data[8];
    assign command_byte = command_load ? write_data[23:16] : tx_data;
    assign command_write = bus.write && index == COMMAND && lanes[0];
    assign busy = state != IDLE;

    // ABORT is accepted even while BUSY. RECOVER is exclusive. Bits 7:5 in
    // ordinary byte commands are reserved or belong to exclusive commands.
    // An unread RX byte rejects READ before it can overwrite the holding byte.
    always_comb begin
        command_legal = 1'b0;
        if (command == CMD_ABORT) begin
            command_legal = 1'b1;
        end
        else if (!busy) begin
            if (command == CMD_RECOVER) begin
                command_legal = 1'b1;
            end
            else if ((command & 8'he0) == 0 && !(command_send && command_read)) begin
                if (command_send) begin
                    command_legal = !command_nack && (command_start || active);
                end
                else if (command_read) begin
                    command_legal = !command_start && active && !rx_valid;
                end
                else begin
                    command_legal = command == CMD_STOP && active;
                end
            end
        end
    end

    // Reject the complete beat before any register side effect. Higher byte
    // lanes of COMMAND are harmless when byte zero is disabled.
    assign legal = (|lanes) && !(upper && |bus.byte_enable[3:0]) &&
        bus.address[2:0] == 3'b0 && bus.address >= BASE_ADDRESS && offset < 32'd32 &&
        !(bus.write && (index == RX_DATA || index == STATUS)) &&
        !(command_write && !command_legal);
    assign bus.ready = 1'b1;
    assign bus.error = !legal;
    // The host receives the selected word in the half that enabled it.
    assign bus.read_data = !legal ? 64'b0 :
        (upper ? {read_data, 32'b0} : {32'b0, read_data});
    assign write_complete = bus.valid && bus.write && legal;
    assign read_complete = bus.valid && !bus.write && legal;
    assign abort_command = write_complete && command_write && command == CMD_ABORT;
    assign launch = write_complete && command_write && command != CMD_ABORT;
    assign scl_low = scl_drive;
    assign sda_low = sda_drive;
    // Masking affects the output; events latch independently in IRQ_PENDING.
    assign irq = |(irq_pending & irq_enable);
    assign tx_request = !busy && !rx_valid;
    assign rx_request = rx_valid;

    // COMMAND and reserved read bits return zero; STATUS observes synchronized
    // pad levels, which can differ from the controller's drive requests.
    always_comb begin
        case (index)
            TX_DATA: begin
                read_data = {24'b0, tx_data};
            end

            RX_DATA: begin
                read_data = {24'b0, rx_data};
            end

            STATUS: begin
                read_data = {26'b0, sda_sync[1], scl_sync[1], last_nack, rx_valid, active, busy};
            end

            DIVIDER: begin
                read_data = divider;
            end

            TIMEOUT: begin
                read_data = timeout_cycles;
            end

            IRQ_ENABLE: begin
                read_data = {27'b0, irq_enable};
            end

            IRQ_PENDING: begin
                read_data = {27'b0, irq_pending};
            end

            default: begin
                read_data = 32'b0;
            end
        endcase
    end

    // Each pad crosses two flops. High phases start after observed SCL high;
    // low feedback gates SDA changes, so a stretched clock cannot expose data
    // transitions as START/STOP. Reset seeds the input observations as idle.
    always_ff @(posedge bus.clk or negedge bus.n_rst) begin
        if (!bus.n_rst) begin
            scl_sync <= 2'b11;
            sda_sync <= 2'b11;
        end
        else begin
            scl_sync <= {scl_sync[0], scl_in};
            sda_sync <= {sda_sync[0], sda_in};
        end
    end

    always_ff @(posedge bus.clk or negedge bus.n_rst) begin
        if (!bus.n_rst) begin
            state <= IDLE;
            scl_drive <= 1'b0;
            sda_drive <= 1'b0;
            active <= 1'b0;
            tx_data <= 8'b0;
            rx_data <= 8'b0;
            rx_valid <= 1'b0;
            last_nack <= 1'b0;
            divider <= clamp_divider(RESET_DIVIDER);
            timeout_cycles <= clamp_timeout(RESET_TIMEOUT);
            irq_enable <= 5'b0;
            irq_pending <= 5'b0;
            receive_byte <= 1'b0;
            stop_after <= 1'b0;
            nack_after <= 1'b0;
            shift_data <= 8'b0;
            bit_index <= 3'd7;
            recovery_pulses <= 4'b0;
            // Seed captured timing with the same four/16-cycle register floors;
            // launch replaces these values before any timed phase runs.
            low_cycles <= 16'd4;
            high_cycles <= 16'd4;
            phase_count <= 16'b0;
            timeout_limit <= 32'd16;
            watchdog_count <= 32'b0;
        end
        else begin
            // A receive publication below wins a simultaneous consuming read.
            if (read_complete && index == RX_DATA && lanes[0]) begin
                rx_valid <= 1'b0;
            end
            if (write_complete) begin
                case (index)
                    TX_DATA: begin
                        if (lanes[0]) begin
                            tx_data <= write_data[7:0];
                        end
                    end

                    // Merge before clamping each half; disabled bytes retain
                    // their value except where the minimum constrains the result.
                    DIVIDER: begin
                        divider <= clamp_divider(merged_divider);
                    end

                    TIMEOUT: begin
                        timeout_cycles <= clamp_timeout(merged_timeout);
                    end

                    IRQ_ENABLE: begin
                        if (lanes[0]) begin
                            irq_enable <= write_data[4:0];
                        end
                    end

                    // Events below assign individual bits after this whole-word
                    // clear, so an event on this edge remains pending.
                    IRQ_PENDING: begin
                        if (lanes[0]) begin
                            irq_pending <= irq_pending & ~write_data[4:0];
                        end
                    end

                    default: begin
                    end
                endcase
            end

            // One deadline covers the full command, including stretch waits.
            // IDLE with ACTIVE also spends the captured software-gap budget.
            if (busy || active) begin
                if (watchdog_count != 0) begin
                    watchdog_count <= watchdog_count - 1'b1;
                end
            end

            // ABORT and command acceptance win simultaneous watchdog expiry.
            // Neither consumes a received holding byte or clears pending events.
            if (abort_command) begin
                state <= IDLE;
                active <= 1'b0;
                scl_drive <= 1'b0;
                sda_drive <= 1'b0;
                irq_pending[0] <= 1'b1;
                irq_pending[4] <= 1'b1;
            end
            else if (launch) begin
                // Timing, TX_DATA and byte options are immutable for this command;
                // software may stage registers for the following command.
                low_cycles <= divider[15:0];
                high_cycles <= divider[31:16];
                timeout_limit <= timeout_cycles;
                watchdog_count <= timeout_cycles - 1'b1;
                receive_byte <= command_read;
                stop_after <= command_stop;
                nack_after <= command_nack;
                shift_data <= command_read ? 8'b0 : command_byte;
                if (command_load) begin
                    tx_data <= write_data[23:16];
                end
                bit_index <= 3'd7;
                if (command_send) begin
                    last_nack <= 1'b0;
                end
                if (command == CMD_RECOVER) begin
                    active <= 1'b1;
                    sda_drive <= 1'b0;
                    scl_drive <= 1'b1;
                    recovery_pulses <= 4'b0;
                    state <= RECOVER_SETUP;
                end
                else if (command_start) begin
                    sda_drive <= 1'b0;
                    phase_count <= divider[15:0] - 1'b1;
                    if (active) begin
                        state <= RESTART_LOW;
                    end
                    else begin
                        scl_drive <= 1'b0;
                        state <= BUS_FREE;
                    end
                end
                else if (command_send || command_read) begin
                    state <= BIT_SETUP;
                end
                else begin
                    state <= STOP_SETUP;
                end
            end
            else if ((busy || active) && watchdog_count == 0) begin
                state <= IDLE;
                active <= 1'b0;
                scl_drive <= 1'b0;
                sda_drive <= 1'b0;
                irq_pending[0] <= 1'b1;
                irq_pending[2] <= 1'b1;
            end
            else begin
                case (state)
                    // ACTIVE keeps SCL driven low until a command, ABORT or gap
                    // timeout.
                    IDLE: begin
                    end

                    // Require a continuous low_cycles bus-free interval before
                    // START. A stuck line restarts this interval until timeout.
                    BUS_FREE: begin
                        if (!scl_sync[1] || !sda_sync[1]) begin
                            phase_count <= low_cycles - 1'b1;
                        end
                        else if (phase_count != 0) begin
                            phase_count <= phase_count - 1'b1;
                        end
                        else begin
                            sda_drive <= 1'b1;
                            active <= 1'b1;
                            phase_count <= high_cycles - 1'b1;
                            state <= START_HOLD;
                        end
                    end

                    // Release SDA while SCL is held low, then raise SCL before
                    // creating repeated START; the transaction stays ACTIVE.
                    RESTART_LOW: begin
                        if (phase_count != 0) begin
                            phase_count <= phase_count - 1'b1;
                        end
                        else begin
                            scl_drive <= 1'b0;
                            state <= RESTART_RISE;
                        end
                    end

                    // LOW_CYCLES supplies repeated START setup so a shorter
                    // HIGH_CYCLES can still meet its separate hold requirement.
                    RESTART_RISE: begin
                        if (scl_sync[1]) begin
                            phase_count <= low_cycles - 1'b1;
                            state <= RESTART_HIGH;
                        end
                    end

                    // SDA must be released high before the controller asserts
                    // START. A low sample here reports BUS_ERROR and releases.
                    RESTART_HIGH: begin
                        if (!scl_sync[1]) begin
                            phase_count <= low_cycles - 1'b1;
                        end
                        else if (phase_count != 0) begin
                            phase_count <= phase_count - 1'b1;
                        end
                        else if (!sda_sync[1]) begin
                            state <= IDLE;
                            active <= 1'b0;
                            scl_drive <= 1'b0;
                            sda_drive <= 1'b0;
                            irq_pending[0] <= 1'b1;
                            irq_pending[3] <= 1'b1;
                        end
                        else begin
                            sda_drive <= 1'b1;
                            phase_count <= high_cycles - 1'b1;
                            state <= START_HOLD;
                        end
                    end

                    // START hold uses HIGH_CYCLES, independently of the preceding
                    // bus-free or repeated START setup interval.
                    START_HOLD: begin
                        if (phase_count != 0) begin
                            phase_count <= phase_count - 1'b1;
                        end
                        else begin
                            scl_drive <= 1'b1;
                            state <= BIT_SETUP;
                        end
                    end

                    // Only change SDA after synchronized SCL low. Receive bits
                    // release SDA so the target determines the sampled value.
                    BIT_SETUP: begin
                        if (!scl_sync[1]) begin
                            sda_drive <= !receive_byte && !shift_data[bit_index];
                            phase_count <= low_cycles - 1'b1;
                            state <= BIT_LOW;
                        end
                    end

                    BIT_LOW: begin
                        if (phase_count != 0) begin
                            phase_count <= phase_count - 1'b1;
                        end
                        else begin
                            scl_drive <= 1'b0;
                            state <= BIT_RISE;
                        end
                    end

                    // Releasing SCL requests high; feedback confirms stretching
                    // has ended before the programmed high interval starts.
                    BIT_RISE: begin
                        if (scl_sync[1]) begin
                            phase_count <= high_cycles - 1'b1;
                            state <= BIT_HIGH;
                        end
                    end

                    // Restart high timing if SCL falls. Sample at the completed
                    // high phase; a transmitted one observed low loses the bus.
                    BIT_HIGH: begin
                        if (!scl_sync[1]) begin
                            phase_count <= high_cycles - 1'b1;
                        end
                        else if (phase_count != 0) begin
                            phase_count <= phase_count - 1'b1;
                        end
                        else if (!receive_byte && shift_data[bit_index] && !sda_sync[1]) begin
                            state <= IDLE;
                            active <= 1'b0;
                            scl_drive <= 1'b0;
                            sda_drive <= 1'b0;
                            irq_pending[0] <= 1'b1;
                            irq_pending[3] <= 1'b1;
                        end
                        else begin
                            if (receive_byte) begin
                                shift_data[bit_index] <= sda_sync[1];
                            end
                            scl_drive <= 1'b1;
                            if (bit_index == 0) begin
                                state <= ACK_SETUP;
                            end
                            else begin
                                bit_index <= bit_index - 1'b1;
                                state <= BIT_SETUP;
                            end
                        end
                    end

                    // Writes release SDA for the target ACK. Reads drive ACK
                    // low, or release it for the software-selected final NACK.
                    ACK_SETUP: begin
                        if (!scl_sync[1]) begin
                            sda_drive <= receive_byte && !nack_after;
                            phase_count <= low_cycles - 1'b1;
                            state <= ACK_LOW;
                        end
                    end

                    ACK_LOW: begin
                        if (phase_count != 0) begin
                            phase_count <= phase_count - 1'b1;
                        end
                        else begin
                            scl_drive <= 1'b0;
                            state <= ACK_RISE;
                        end
                    end

                    // ACK sampling also waits for any target clock stretching.
                    ACK_RISE: begin
                        if (scl_sync[1]) begin
                            phase_count <= high_cycles - 1'b1;
                            state <= ACK_HIGH;
                        end
                    end

                    // Publish RX after its ACK clock. For writes, sample the
                    // target's NACK and latch its event before STOP/hold finishes.
                    // Thus a later STOP timeout can coexist with a valid RX byte.
                    ACK_HIGH: begin
                        if (!scl_sync[1]) begin
                            phase_count <= high_cycles - 1'b1;
                        end
                        else if (phase_count != 0) begin
                            phase_count <= phase_count - 1'b1;
                        end
                        else begin
                            scl_drive <= 1'b1;
                            if (receive_byte) begin
                                rx_data <= shift_data;
                                rx_valid <= 1'b1;
                            end
                            else begin
                                last_nack <= sda_sync[1];
                                if (sda_sync[1]) begin
                                    irq_pending[1] <= 1'b1;
                                end
                            end
                            state <= BYTE_END;
                        end
                    end

                    // Wait for observed low before releasing ACK/data. A held
                    // completion reloads the command's captured gap deadline.
                    BYTE_END: begin
                        if (!scl_sync[1]) begin
                            if (stop_after) begin
                                state <= STOP_SETUP;
                            end
                            else begin
                                sda_drive <= 1'b0;
                                state <= IDLE;
                                watchdog_count <= timeout_limit - 1'b1;
                                irq_pending[0] <= 1'b1;
                            end
                        end
                    end

                    // Assert SDA while SCL is low, including STOP-only commands
                    // and the STOP appended to the ninth recovery pulse.
                    STOP_SETUP: begin
                        if (!scl_sync[1]) begin
                            sda_drive <= 1'b1;
                            phase_count <= low_cycles - 1'b1;
                            state <= STOP_LOW;
                        end
                    end

                    STOP_LOW: begin
                        if (phase_count != 0) begin
                            phase_count <= phase_count - 1'b1;
                        end
                        else begin
                            scl_drive <= 1'b0;
                            state <= STOP_RISE;
                        end
                    end

                    // Wait for stretched SCL before timing STOP setup high.
                    STOP_RISE: begin
                        if (scl_sync[1]) begin
                            phase_count <= high_cycles - 1'b1;
                            state <= STOP_HIGH;
                        end
                    end

                    // Release SDA only after a continuous configured high phase.
                    STOP_HIGH: begin
                        if (!scl_sync[1]) begin
                            phase_count <= high_cycles - 1'b1;
                        end
                        else if (phase_count != 0) begin
                            phase_count <= phase_count - 1'b1;
                        end
                        else begin
                            sda_drive <= 1'b0;
                            state <= STOP_RELEASE;
                        end
                    end

                    // SDA may remain stuck after release; the command deadline
                    // bounds the wait before both sampled lines become high.
                    STOP_RELEASE: begin
                        if (scl_sync[1] && sda_sync[1]) begin
                            phase_count <= low_cycles - 1'b1;
                            state <= STOP_FREE;
                        end
                    end

                    // Confirm a continuous bus-free interval before dropping
                    // ACTIVE and publishing DONE. A low line resumes the wait.
                    STOP_FREE: begin
                        if (!scl_sync[1] || !sda_sync[1]) begin
                            state <= STOP_RELEASE;
                        end
                        else if (phase_count != 0) begin
                            phase_count <= phase_count - 1'b1;
                        end
                        else begin
                            state <= IDLE;
                            active <= 1'b0;
                            irq_pending[0] <= 1'b1;
                        end
                    end

                    // Recovery leaves SDA released and uses observed SCL low
                    // to begin each pulse, even when the target holds SDA low.
                    RECOVER_SETUP: begin
                        if (!scl_sync[1]) begin
                            phase_count <= low_cycles - 1'b1;
                            state <= RECOVER_LOW;
                        end
                    end

                    RECOVER_LOW: begin
                        if (phase_count != 0) begin
                            phase_count <= phase_count - 1'b1;
                        end
                        else begin
                            scl_drive <= 1'b0;
                            state <= RECOVER_RISE;
                        end
                    end

                    // A target holding SCL low must release it before counting
                    // this recovery pulse; the total deadline remains active.
                    RECOVER_RISE: begin
                        if (scl_sync[1]) begin
                            phase_count <= high_cycles - 1'b1;
                            state <= RECOVER_HIGH;
                        end
                    end

                    // Pulses are numbered 0 through 8: the ninth completed high
                    // phase enters STOP instead of scheduling another pulse.
                    RECOVER_HIGH: begin
                        if (!scl_sync[1]) begin
                            phase_count <= high_cycles - 1'b1;
                        end
                        else if (phase_count != 0) begin
                            phase_count <= phase_count - 1'b1;
                        end
                        else begin
                            scl_drive <= 1'b1;
                            if (recovery_pulses == 4'd8) begin
                                state <= STOP_SETUP;
                            end
                            else begin
                                recovery_pulses <= recovery_pulses + 1'b1;
                                state <= RECOVER_SETUP;
                            end
                        end
                    end

                    // Unused state encodings release both lines and report
                    // BUS_ERROR.
                    default: begin
                        state <= IDLE;
                        active <= 1'b0;
                        scl_drive <= 1'b0;
                        sda_drive <= 1'b0;
                        irq_pending[0] <= 1'b1;
                        irq_pending[3] <= 1'b1;
                    end
                endcase
            end
        end
    end
endmodule
