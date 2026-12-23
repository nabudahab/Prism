`ifndef PRISM_REGISTER_FILE_SV
`define PRISM_REGISTER_FILE_SV
`include "register_file_if.vh"

// Multiport register storage. Match the interface's geometry to this module.
// ADDRESS_WIDTH can carry a wider caller index without truncating it.
// CONSTANT_MASK marks constant addresses. CONSTANT_VALUES[0] belongs to the
// lowest set bit, and successive values follow ascending register addresses.
// INIT_RAM_CONSTANTS keeps constants in write-protected RAM slots so their
// reads use the same lookup as writable addresses. It requires one write port
// and RESET_MODE="none".
// BANKED_RAM keeps the words in RAM without a reset for any number of write
// ports and any RESET_MODE: one bank per write port, with one copy of the bank
// per read port, so each RAM has one write and one unclocked read.
// WRITE_PORTS flip-flops per register mark the bank that holds its last write;
// the clear modes clear the marks, not the words. Constants occupy the first
// bank, so INIT_RAM_CONSTANTS does not combine with it.
// Writes, reads, forwarding and n_rst follow register_file_if.vh.
module register_file #(
    parameter int REGISTER_COUNT = 32,
    parameter int DATA_WIDTH = 32,
    parameter int READ_PORTS = 2,
    parameter int WRITE_PORTS = 1,
    parameter int ADDRESS_WIDTH = REGISTER_COUNT > 1 ? $clog2(REGISTER_COUNT) : 1,
    parameter string RESET_MODE = "async",
    parameter bit FORWARD_WRITES = 1'b0,
    parameter bit [REGISTER_COUNT-1:0] CONSTANT_MASK = '0,
    // SystemVerilog arrays need at least one element. Mask zero leaves it unused.
    parameter logic [($countones(CONSTANT_MASK) > 0 ? $countones(CONSTANT_MASK) : 1)-1:0]
        [DATA_WIDTH-1:0] CONSTANT_VALUES = '0,
    parameter bit INIT_RAM_CONSTANTS = 1'b0,
    parameter bit WRITE_ENABLE_LOW_IN_RESET = 1'b0,
    // Append a parameter after this one: instances can bind the list by position.
    parameter bit BANKED_RAM = 1'b0
) (
    input logic clk,
    input logic n_rst,
    register_file_if.file rfif
);
    localparam int INDEX_WIDTH = REGISTER_COUNT > 1 ? $clog2(REGISTER_COUNT) : 1;
    localparam bit ALL_ADDRESSES_VALID = REGISTER_COUNT > 1 &&
        ADDRESS_WIDTH == INDEX_WIDTH && (REGISTER_COUNT & (REGISTER_COUNT - 1)) == 0;
    localparam bit CLEAR_ON_RESET = RESET_MODE != "none";
    localparam bit USE_RAM = !BANKED_RAM && WRITE_PORTS == 1 && !CLEAR_ON_RESET &&
        (INIT_RAM_CONSTANTS || (CONSTANT_MASK <= REGISTER_COUNT'(1) && CONSTANT_MASK != '1));
    localparam bit RAM_HAS_ZERO_SLOT = USE_RAM && INIT_RAM_CONSTANTS &&
        CONSTANT_MASK[0] && CONSTANT_VALUES[0] == '0;

    wire [DATA_WIDTH-1:0] regs [REGISTER_COUNT-1:0]; // Address-ordered view of stored and constant values.
    logic [READ_PORTS-1:0][DATA_WIDTH-1:0] stored_read;

    if (REGISTER_COUNT < 1 || DATA_WIDTH < 1 || READ_PORTS < 1 || WRITE_PORTS < 1 ||
            ADDRESS_WIDTH < INDEX_WIDTH) begin : invalid_geometry
        $error("register_file requires positive dimensions and an address wide enough for every register");
    end

    if (RESET_MODE != "none" && RESET_MODE != "sync" && RESET_MODE != "async") begin : invalid_reset_mode
        $error("RESET_MODE must be none, sync, or async");
    end

    if (INIT_RAM_CONSTANTS && (CLEAR_ON_RESET || WRITE_PORTS != 1)) begin : invalid_ram_mode
        $error("INIT_RAM_CONSTANTS requires RESET_MODE=none and WRITE_PORTS=1");
    end

    if (INIT_RAM_CONSTANTS && BANKED_RAM) begin : invalid_banked_constants
        $error("BANKED_RAM holds the constants in RAM; leave INIT_RAM_CONSTANTS clear");
    end

    function automatic logic [DATA_WIDTH-1:0] constant_value(input int address);
        int value_index;
        // The mask below this address counts its predecessors in CONSTANT_VALUES.
        value_index = $countones(CONSTANT_MASK & ((REGISTER_COUNT'(1) << address) - REGISTER_COUNT'(1)));
        return CONSTANT_VALUES[value_index];
    endfunction

    // Power-up contents of the RAM: constants at their addresses, zeros elsewhere.
    function automatic logic [REGISTER_COUNT-1:0][DATA_WIDTH-1:0] initial_words();
        logic [REGISTER_COUNT-1:0][DATA_WIDTH-1:0] words;

        words = '0;
        for (int index = 0; index < REGISTER_COUNT; index++) begin
            if (CONSTANT_MASK[index]) begin
                words[index] = constant_value(index);
            end
        end
        return words;
    endfunction

`ifndef SYNTHESIS
    initial begin
        if ($bits(rfif.read_data[0]) != DATA_WIDTH || $bits(rfif.read_invalid) != READ_PORTS ||
                $bits(rfif.write_data[0]) != DATA_WIDTH || $bits(rfif.write_enable) != WRITE_PORTS ||
                $bits(rfif.read_address[0]) != ADDRESS_WIDTH || $bits(rfif.write_address[0]) != ADDRESS_WIDTH) begin
            $fatal(1, "register_file and register_file_if geometry must match");
        end
    end
`endif

    for (genvar port_index = 0; port_index < WRITE_PORTS; port_index++) begin : write_port
        if (ALL_ADDRESSES_VALID) begin : full_range
            assign rfif.write_invalid[port_index] = 1'b0;
        end
        else begin : range_check
            assign rfif.write_invalid[port_index] = rfif.write_enable[port_index] &&
                rfif.write_address[port_index] > ADDRESS_WIDTH'(REGISTER_COUNT - 1);
        end
    end

    if (USE_RAM) begin : single_write_bank
        localparam int FIRST_RAM_ADDRESS = int'(CONSTANT_MASK[0] && !INIT_RAM_CONSTANTS);
        localparam int RAM_READS = 4; // the most read ports of one lut_ram
        logic write_allowed;
        logic [READ_PORTS-1:0][INDEX_WIDTH-1:0] read_index;
        logic [READ_PORTS-1:0][DATA_WIDTH-1:0] ram_read;

        assign write_allowed = rfif.write_enable[0] && !rfif.write_invalid[0] &&
            !CONSTANT_MASK[INDEX_WIDTH'(rfif.write_address[0])];

        for (genvar first = 0; first < READ_PORTS; first += RAM_READS) begin : copy
            localparam int PORTS = READ_PORTS - first < RAM_READS ? READ_PORTS - first : RAM_READS;

            lut_ram #(
                .WIDTH(DATA_WIDTH),
                .ADDRESS_WIDTH(INDEX_WIDTH),
                .READ_PORTS(PORTS),
                .INITIAL_COUNT(REGISTER_COUNT),
                .INITIAL_WORDS(initial_words())
            ) words (
                .clk(clk),
                .write_enable(write_allowed),
                .write_address(INDEX_WIDTH'(rfif.write_address[0])),
                .write_data(rfif.write_data[0]),
                .read_address(read_index[first +: PORTS]),
                .read_data(ram_read[first +: PORTS])
            );
        end

        for (genvar port_index = 0; port_index < READ_PORTS; port_index++) begin : read_port
            // A protected zero word handles invalid reads within the address lookup.
            assign read_index[port_index] = RAM_HAS_ZERO_SLOT && rfif.read_invalid[port_index]
                ? '0 : INDEX_WIDTH'(rfif.read_address[port_index]);
            if (FIRST_RAM_ADDRESS != 0) begin : hardwired_first_word
                assign stored_read[port_index] = read_index[port_index] == '0 ? CONSTANT_VALUES[0] : ram_read[port_index];
            end
            else begin : all_addresses_in_ram
                assign stored_read[port_index] = ram_read[port_index];
            end
        end

        // Expose readback to the benches without adding a RAM read port per word.
`ifndef SYNTHESIS
        for (genvar index = 0; index < REGISTER_COUNT; index++) begin : word_view
            if (index < FIRST_RAM_ADDRESS) begin : hardwired
                assign regs[index] = CONSTANT_VALUES[0];
            end
            else begin : in_ram
                assign regs[index] = copy[0].words.storage[index];
            end
        end
`endif
    end
    else if (BANKED_RAM) begin : write_banks
        logic [WRITE_PORTS-1:0] write_allowed;
        // One-hot per register: the bank of its last write. Zero for a register
        // that reads as zero whatever its RAM words hold.
        logic [REGISTER_COUNT-1:0][WRITE_PORTS-1:0] holder;
        logic [READ_PORTS-1:0][WRITE_PORTS-1:0][DATA_WIDTH-1:0] bank_read;
        wire [WRITE_PORTS-1:0][DATA_WIDTH-1:0] bank_words [REGISTER_COUNT-1:0]; // simulation view

        function automatic logic [DATA_WIDTH-1:0] held_word(input logic [WRITE_PORTS-1:0] banks,
            input logic [WRITE_PORTS-1:0][DATA_WIDTH-1:0] words);
            logic [DATA_WIDTH-1:0] value;
            value = '0;
            for (int bank_index = 0; bank_index < WRITE_PORTS; bank_index++) begin
                value = value | (words[bank_index] & {DATA_WIDTH{banks[bank_index]}});
            end
            return value;
        endfunction

        for (genvar port_index = 0; port_index < WRITE_PORTS; port_index++) begin : bank
            assign write_allowed[port_index] = rfif.write_enable[port_index] && !rfif.write_invalid[port_index] &&
                !CONSTANT_MASK[INDEX_WIDTH'(rfif.write_address[port_index])];

            for (genvar reader = 0; reader < READ_PORTS; reader++) begin : read_copy
                // A write during reset may reach the RAM; the cleared holder hides it.
                // Constants are never written, so bank 0 keeps its initial values of
                // them. The holder hides every other word until its first write.
                lut_ram #(
                    .WIDTH(DATA_WIDTH),
                    .ADDRESS_WIDTH(INDEX_WIDTH),
                    .INITIAL_COUNT(REGISTER_COUNT),
                    .INITIAL_WORDS(initial_words())
                ) words (
                    .clk(clk),
                    .write_enable(write_allowed[port_index]),
                    .write_address(INDEX_WIDTH'(rfif.write_address[port_index])),
                    .write_data(rfif.write_data[port_index]),
                    .read_address(INDEX_WIDTH'(rfif.read_address[reader])),
                    .read_data(bank_read[reader][port_index])
                );
            end

`ifndef SYNTHESIS
            for (genvar index = 0; index < REGISTER_COUNT; index++) begin : word_view
                assign bank_words[index][port_index] = read_copy[0].words.storage[index];
            end
`endif
        end

        for (genvar index = 0; index < REGISTER_COUNT; index++) begin : word
            if (CONSTANT_MASK[index]) begin : constant
                assign holder[index] = WRITE_PORTS'(constant_value(index) != '0);
            end
            else begin : writable
                logic [WRITE_PORTS-1:0] selected;
                logic [WRITE_PORTS-1:0] winner; // the highest selected port
                logic [WRITE_PORTS-1:0] last_winner;

                for (genvar port_index = 0; port_index < WRITE_PORTS; port_index++) begin : write_port
                    assign selected[port_index] = write_allowed[port_index] &&
                        rfif.write_address[port_index] == ADDRESS_WIDTH'(index);
                    assign winner[port_index] = selected[port_index] && (selected >> port_index) == WRITE_PORTS'(1);
                end

                if (RESET_MODE == "async") begin : asynchronous_clear
                    always_ff @(posedge clk or negedge n_rst) begin
                        if (!n_rst) begin
                            last_winner <= '0;
                        end
                        else if (|selected) begin
                            last_winner <= winner;
                        end
                    end
                end
                else begin : clocked_record
                    if (!CLEAR_ON_RESET) begin : configuration_zero
                        initial last_winner = '0;
                    end

                    // Not always_ff, which would bar configuration_zero from writing last_winner.
                    always @(posedge clk) begin
                        if (CLEAR_ON_RESET && !n_rst) begin
                            last_winner <= '0;
                        end
                        else if (|selected) begin
                            last_winner <= winner;
                        end
                    end
                end

                assign holder[index] = last_winner;
            end

`ifndef SYNTHESIS
            assign regs[index] = held_word(holder[index], bank_words[index]);
`endif
        end

        // The holder lookup runs beside the RAM reads.
        for (genvar port_index = 0; port_index < READ_PORTS; port_index++) begin : read_port
            assign stored_read[port_index] = held_word(holder[INDEX_WIDTH'(rfif.read_address[port_index])],
                bank_read[port_index]);
        end
    end
    else begin : register_bank
        for (genvar index = 0; index < REGISTER_COUNT; index++) begin : word
            if (CONSTANT_MASK[index]) begin : hardwired
                assign regs[index] = constant_value(index);
            end
            else begin : writable
                logic [DATA_WIDTH-1:0] stored_data;
                logic [WRITE_PORTS-1:0] selected;
                logic [DATA_WIDTH-1:0] next_data;

                for (genvar port_index = 0; port_index < WRITE_PORTS; port_index++) begin : write_port
                    assign selected[port_index] = rfif.write_enable[port_index] &&
                        rfif.write_address[port_index] == ADDRESS_WIDTH'(index);
                end

                // Later matches overwrite earlier matches. The same priority applies to forwarding.
                always_comb begin
                    next_data = rfif.write_data[0];
                    for (int port_index = 1; port_index < WRITE_PORTS; port_index++) begin
                        if (selected[port_index]) begin
                            next_data = rfif.write_data[port_index];
                        end
                    end
                end

                if (RESET_MODE == "async") begin : asynchronous_clear
                    always_ff @(posedge clk or negedge n_rst) begin
                        if (!n_rst) begin
                            stored_data <= '0;
                        end
                        else if (|selected) begin
                            stored_data <= next_data;
                        end
                    end
                end
                else begin : clocked_storage
                    if (!CLEAR_ON_RESET) begin : configuration_zero
                        initial stored_data = '0;
                    end

                    // Not always_ff, which would bar configuration_zero from writing stored_data.
                    always @(posedge clk) begin
                        if (CLEAR_ON_RESET && !n_rst) begin
                            stored_data <= '0;
                        end
                        else if (|selected) begin
                            stored_data <= next_data;
                        end
                    end
                end

                assign regs[index] = stored_data;
            end
        end

        for (genvar port_index = 0; port_index < READ_PORTS; port_index++) begin : read_port
            assign stored_read[port_index] = regs[INDEX_WIDTH'(rfif.read_address[port_index])];
        end
    end

    if (FORWARD_WRITES) begin : write_forwarding
        logic [WRITE_PORTS-1:0] forwardable;
        for (genvar port_index = 0; port_index < WRITE_PORTS; port_index++) begin : write_port
            assign forwardable[port_index] = (!CLEAR_ON_RESET || WRITE_ENABLE_LOW_IN_RESET || n_rst) &&
                rfif.write_enable[port_index] && !rfif.write_invalid[port_index] &&
                !CONSTANT_MASK[INDEX_WIDTH'(rfif.write_address[port_index])];
        end

        for (genvar port_index = 0; port_index < READ_PORTS; port_index++) begin : read_port
            always_comb begin
                rfif.read_data[port_index] = !RAM_HAS_ZERO_SLOT && rfif.read_invalid[port_index]
                    ? '0 : stored_read[port_index];
                for (int writer = 0; writer < WRITE_PORTS; writer++) begin
                    if (forwardable[writer] && rfif.write_address[writer] == rfif.read_address[port_index]) begin
                        rfif.read_data[port_index] = rfif.write_data[writer];
                    end
                end
            end
        end
    end
    else begin : stored_reads
        for (genvar port_index = 0; port_index < READ_PORTS; port_index++) begin : read_port
            assign rfif.read_data[port_index] = !RAM_HAS_ZERO_SLOT && rfif.read_invalid[port_index]
                ? '0 : stored_read[port_index];
        end
    end

    for (genvar port_index = 0; port_index < READ_PORTS; port_index++) begin : read_port
        if (ALL_ADDRESSES_VALID) begin : full_range
            assign rfif.read_invalid[port_index] = 1'b0;
        end
        else begin : range_check
            assign rfif.read_invalid[port_index] = rfif.read_address[port_index] > ADDRESS_WIDTH'(REGISTER_COUNT - 1);
        end
    end
endmodule

`endif
