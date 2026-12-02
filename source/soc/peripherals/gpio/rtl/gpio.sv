`include "mmio_if.vh"
`include "memory_map_pkg.vh"

// GPIO: eight-bit input, output and output-enable vectors, with per-bit edge
// interrupts on the inputs, in bus.clk's domain (mmio_if.vh).
//
// Offset  Name           Access  Fields and side effects
// 0x00    INPUT          RO      [7:0] sampled inputs
// 0x04    OUTPUT         RW      [7:0] output latch
// 0x08    OUTPUT_ENABLE  RW      [7:0] output enables, driving gpio_oe
// 0x0C    SET            RW      [7:0] write-one sets OUTPUT; reads OUTPUT
// 0x10    CLEAR          RW      [7:0] write-one clears OUTPUT; reads OUTPUT
// 0x14    TOGGLE         RW      [7:0] write-one toggles OUTPUT; reads OUTPUT
// 0x18    IRQ_ENABLE     RW      [7:0] masks corresponding pending bits at irq
// 0x1C    IRQ_PENDING    RO/W1C  [7:0] selected input edges; new edges win over W1C
// 0x20    IRQ_RISE       RW      [7:0] rising-edge selection
// 0x24    IRQ_FALL       RW      [7:0] falling-edge selection
//
// BASE_ADDRESS is 64-byte aligned; the device compares address[31:6] with it.
// Registers are 32-bit words holding their value in byte 0; bits [31:8] read
// as 0, and a write takes effect only when byte 0 is enabled. ready is always
// high, so every access completes in the cycle it is presented. An access that
// enables no bytes, spans two words, is unaligned, addresses 0x28-0x3F or
// writes INPUT completes with error and has no effect. bus.n_rst
// asynchronously clears every register and the input synchronizer.
// Each input bit is synchronized separately, so a multibit change can be
// sampled mixed for a cycle; software debounces mechanical switches.
module gpio #(
    // Disable only when integration provides an already synchronized sample.
    parameter bit SYNCHRONIZE_INPUT = 1,
    parameter logic [31:0] BASE_ADDRESS = memory_map_pkg::GPIO_A_BASE
) (
    mmio_if.device bus, // bus.clk and asynchronous active-low bus.n_rst
    input logic [7:0] gpio_in, // asynchronous inputs unless SYNCHRONIZE_INPUT=0
    output logic [7:0] gpio_out, // OUTPUT latch
    output logic [7:0] gpio_oe, // OUTPUT_ENABLE latch
    output logic irq // enabled pending-edge level
);
    // Values of index (offset / 4) for the registers in the table above.
    localparam logic [3:0] INPUT = 4'd0;
    localparam logic [3:0] OUTPUT = 4'd1;
    localparam logic [3:0] OUTPUT_ENABLE = 4'd2;
    localparam logic [3:0] SET = 4'd3;
    localparam logic [3:0] CLEAR = 4'd4;
    localparam logic [3:0] TOGGLE = 4'd5;
    localparam logic [3:0] IRQ_ENABLE = 4'd6;
    localparam logic [3:0] IRQ_PENDING = 4'd7;
    localparam logic [3:0] IRQ_RISE = 4'd8;
    localparam logic [3:0] IRQ_FALL = 4'd9;

    (* ASYNC_REG = "TRUE" *) logic [7:0] input_meta; // first input synchronizer stage
    (* ASYNC_REG = "TRUE" *) logic [7:0] input_sync; // usable synchronized input

    logic upper; // selects the upper word of the beat
    logic valid_lanes; // nonempty byte mask within one word
    logic selected; // aligned address within the register bank
    logic [3:0] index; // register number, offset / 4
    logic [3:0] lanes; // byte enables within the selected word
    logic [31:0] write_data; // CPU to device: the value being stored
    logic [31:0] read_data; // device to CPU: the value returned to a load

    logic [7:0] irq_enable; // IRQ_ENABLE output mask
    logic [7:0] irq_pending; // retained selected input edges
    logic [7:0] irq_rise; // rising-edge selection
    logic [7:0] irq_fall; // falling-edge selection

    logic [7:0] previous_input; // sample used for edge detection
    logic [7:0] input_value; // input after the configured synchronization
    logic [7:0] edges; // selected edges detected this cycle
    logic [7:0] acknowledge; // IRQ_PENDING write-one-to-clear mask

    assign input_value = SYNCHRONIZE_INPUT ? input_sync : gpio_in;
    assign edges = ((input_value & ~previous_input) & irq_rise) |
                   ((~input_value & previous_input) & irq_fall);
    assign acknowledge = bus.valid && !bus.error && bus.write && index == IRQ_PENDING && lanes[0] ? write_data[7:0] : 8'b0;
    assign irq = |(irq_pending & irq_enable);

    // The host supplies an aligned eight-byte beat. Lanes choose one of its
    // two 32-bit registers; they must not span both registers in one access.
    assign upper = |bus.byte_enable[7:4];
    assign lanes = upper ? bus.byte_enable[7:4] : bus.byte_enable[3:0];
    assign valid_lanes = (|lanes) && !(upper && |bus.byte_enable[3:0]);
    assign index = {bus.address[5:3], upper};
    assign write_data = upper ? bus.write_data[63:32] : bus.write_data[31:0];
    assign selected = bus.address[31:6] == BASE_ADDRESS[31:6] &&
                      bus.address[2:0] == 0 && index <= IRQ_FALL;
    assign bus.ready = 1'b1;
    assign bus.error = !selected || !valid_lanes || (bus.write && index == INPUT);

    // Read multiplexer: index selects the register whose value drives
    // read_data. The CPU samples it when a load completes.
    // Read data is meaningful only for a selected, error-free transfer.
    always_comb begin
        case (index)
            INPUT: begin
                read_data = {24'b0, SYNCHRONIZE_INPUT ? input_sync : gpio_in};
            end

            OUTPUT_ENABLE: begin
                read_data = {24'b0, gpio_oe};
            end

            IRQ_ENABLE: begin
                read_data = {24'b0, irq_enable};
            end

            IRQ_PENDING: begin
                read_data = {24'b0, irq_pending};
            end

            IRQ_RISE: begin
                read_data = {24'b0, irq_rise};
            end

            IRQ_FALL: begin
                read_data = {24'b0, irq_fall};
            end

            // OUTPUT and its SET/CLEAR/TOGGLE aliases return the output latch.
            default: begin
                read_data = {24'b0, gpio_out};
            end
        endcase
    end

    assign bus.read_data = upper ? {read_data, 32'b0} : {32'b0, read_data};

    always_ff @(posedge bus.clk or negedge bus.n_rst) begin
        if (!bus.n_rst) begin
            input_meta <= 0;
            input_sync <= 0;
            gpio_out <= 0;
            gpio_oe <= 0;
            irq_enable <= 0;
            irq_pending <= 0;
            irq_rise <= 0;
            irq_fall <= 0;
            previous_input <= 0;
        end
        else begin
            input_meta <= gpio_in;
            input_sync <= input_meta;
            previous_input <= input_value;

            // Selected edges set IRQ_PENDING whether or not IRQ_ENABLE is set,
            // and win over a W1C on the same edge. An IRQ_RISE/IRQ_FALL write
            // affects edge detection from the next edge.
            irq_pending <= (irq_pending & ~acknowledge) | edges;

            // Write decode: byte 0 changes the selected register at completion.
            // SET/CLEAR/TOGGLE apply to the current OUTPUT latch.
            if (bus.valid && !bus.error && bus.write && lanes[0]) begin
                case (index)
                    OUTPUT: begin
                        gpio_out <= write_data[7:0];
                    end

                    OUTPUT_ENABLE: begin
                        gpio_oe <= write_data[7:0];
                    end

                    SET: begin
                        gpio_out <= gpio_out | write_data[7:0];
                    end

                    CLEAR: begin
                        gpio_out <= gpio_out & ~write_data[7:0];
                    end

                    TOGGLE: begin
                        gpio_out <= gpio_out ^ write_data[7:0];
                    end

                    IRQ_ENABLE: begin
                        irq_enable <= write_data[7:0];
                    end

                    IRQ_RISE: begin
                        irq_rise <= write_data[7:0];
                    end

                    IRQ_FALL: begin
                        irq_fall <= write_data[7:0];
                    end

                    // INPUT is read-only; IRQ_PENDING W1C uses acknowledge.
                    default: begin
                    end
                endcase
            end
        end
    end
endmodule
