// Small RAM with one clocked write port and READ_PORTS reads that need no clock.
// Each of the 2**ADDRESS_WIDTH words has WIDTH bits.
//
// Read: read_data[p] follows read_address[p] combinationally.
// Write: a rising clk edge with write_enable stores write_data. Reads return the
// old word up to that edge and the new word after it, so a word written in one
// cycle is readable in the next.
// Power-up: word i holds INITIAL_WORDS[i] for i < INITIAL_COUNT. Every other
// word is unspecified until its first write. There is no reset.
//
// READ_PORTS stops at 4 because the Placebo toolchain builds a RAM with more
// read ports from flip-flops. Pass a packed struct as its WIDTH bits.
//
// This is the portable version of the module; the architecture that a platform
// names can replace it with its own file. Benches read word n of the portable
// version as <instance>.storage[n].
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

    logic [WIDTH-1:0] storage [WORDS];

    if (INITIAL_COUNT > 0) begin : initialize
        initial begin
            for (int index = 0; index < INITIAL_COUNT; index++) begin
                storage[index] = INITIAL_WORDS[index];
            end
        end
    end

    // Not always_ff, which would bar the initial block from writing storage.
    always @(posedge clk) begin
        if (write_enable) begin
            storage[write_address] <= write_data;
        end
    end

    for (genvar port = 0; port < READ_PORTS; port++) begin : read_port
        assign read_data[port] = storage[read_address[port]];
    end
endmodule
