// lut_ram for Agilex 3 parts, built from MLABs (logic blocks that hold 32 words
// of 20 bits). Ports, parameters, read, write and power-up behavior are the
// contract in source/memory_primitives/lut_ram/rtl/lut_ram.sv.
//
// An MLAB has one read port, so every read port has its own copy of the words.
// Quartus does not time an unclocked MLAB read of the word that the last clk
// edge wrote. That word comes from last_data for the cycle after its write, and
// the MLAB supplies it from the following cycle on.
module lut_ram #(
    parameter int WIDTH = 32,
    parameter int ADDRESS_WIDTH = 5,
    parameter int READ_PORTS = 1, // 1..4; use a second lut_ram for further readers
    parameter int INITIAL_COUNT = 0,
    parameter logic [(INITIAL_COUNT > 0 ? INITIAL_COUNT : 1)-1:0][WIDTH-1:0] INITIAL_WORDS = '0
) (
    input logic clk,
    input logic write_enable,
    input logic [ADDRESS_WIDTH-1:0] write_address,
    input logic [WIDTH-1:0] write_data,
    input logic [READ_PORTS-1:0][ADDRESS_WIDTH-1:0] read_address,
    output logic [READ_PORTS-1:0][WIDTH-1:0] read_data
);
    localparam int WORDS = 1 << ADDRESS_WIDTH;

    if (WIDTH < 1 || ADDRESS_WIDTH < 1 || READ_PORTS < 1 || READ_PORTS > 4 ||
            INITIAL_COUNT < 0 || INITIAL_COUNT > WORDS) begin : invalid_geometry
        $error("lut_ram: WIDTH=%0d ADDRESS_WIDTH=%0d READ_PORTS=%0d INITIAL_COUNT=%0d is out of range",
            WIDTH, ADDRESS_WIDTH, READ_PORTS, INITIAL_COUNT);
    end

    // An MLAB powers up as zeros. Each stored word is the XOR of the caller's
    // word and that address's initial word, so zeros read as INITIAL_WORDS.
    function automatic logic [WIDTH-1:0] initial_word(input logic [ADDRESS_WIDTH-1:0] address);
        logic [WIDTH-1:0] word;

        word = '0;
        for (int index = 0; index < INITIAL_COUNT; index++) begin
            if (address == ADDRESS_WIDTH'(index)) begin
                word = INITIAL_WORDS[index];
            end
        end
        return word;
    endfunction

    logic last_write = 1'b0; // the last clk edge wrote last_data to last_address
    logic [ADDRESS_WIDTH-1:0] last_address;
    logic [WIDTH-1:0] last_data;

    always_ff @(posedge clk) begin
        last_write <= write_enable;
        last_address <= write_address;
        last_data <= write_data;
    end

    for (genvar port = 0; port < READ_PORTS; port++) begin : read_port
        logic [WIDTH-1:0] stored;

        altdpram #(
            .lpm_type("altdpram"),
            .intended_device_family("Agilex 3"),
            .ram_block_type("MLAB"),
            .width(WIDTH),
            .widthad(ADDRESS_WIDTH),
            .numwords(WORDS),
            .width_byteena(1),
            .indata_reg("INCLOCK"),
            .wraddress_reg("INCLOCK"),
            .wrcontrol_reg("INCLOCK"),
            .rdaddress_reg("UNREGISTERED"),
            .rdcontrol_reg("UNREGISTERED"),
            .outdata_reg("UNREGISTERED"),
            .indata_aclr("OFF"),
            .wraddress_aclr("OFF"),
            .wrcontrol_aclr("OFF"),
            .rdaddress_aclr("OFF"),
            .rdcontrol_aclr("OFF"),
            .outdata_aclr("OFF"),
            .read_during_write_mode_mixed_ports("DONT_CARE")
        ) words (
            .inclock(clk),
            .inclocken(1'b1),
            .outclock(clk),
            .outclocken(1'b1),
            .aclr(1'b0),
            .byteena(1'b1),
            .wren(write_enable),
            .wraddress(write_address),
            .wraddressstall(1'b0),
            .data(write_data ^ initial_word(write_address)),
            .rden(1'b1),
            .rdaddress(read_address[port]),
            .rdaddressstall(1'b0),
            .q(stored)
        );

        assign read_data[port] = last_write && last_address == read_address[port]
            ? last_data : stored ^ initial_word(read_address[port]);
    end
endmodule
