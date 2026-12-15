`ifndef LUT_RAM_SV
`define LUT_RAM_SV

// Distributed RAM of 2**ADDRESS_WIDTH words with one write port and
// READ_PORTS asynchronous read ports. A read returns the word as of the last
// rising edge: a write reaches the read ports in the next cycle. There is no
// reset, so the caller reads a word only after its first write.
//
// The words are plain vectors. Vivado builds an array of structs from
// flip-flops when its write has no enable, or when a generate loop repeats the
// array in one module; a caller stores a struct as its bits.
// Keep READ_PORTS at four or fewer, with a copy of the RAM for further
// readers: Placebo builds a RAM with more from flip-flops.
// clk rising edge.
module lut_ram #(
    parameter int WIDTH = 32,
    parameter int ADDRESS_WIDTH = 5,
    parameter int READ_PORTS = 1
) (
    input logic clk,
    input logic write_enable,
    input logic [ADDRESS_WIDTH-1:0] write_address,
    input logic [WIDTH-1:0] write_data,
    input logic [READ_PORTS-1:0][ADDRESS_WIDTH-1:0] read_address,
    output logic [READ_PORTS-1:0][WIDTH-1:0] read_data
);
    if (WIDTH < 1 || ADDRESS_WIDTH < 1 || READ_PORTS < 1) begin : illegal_geometry
        $fatal(1, "lut_ram: WIDTH (%0d), ADDRESS_WIDTH (%0d) and READ_PORTS (%0d) must be at least 1",
            WIDTH, ADDRESS_WIDTH, READ_PORTS);
    end

    // 65,536 words. The core's deepest tables are indexed by micro-op tag, whose
    // TAG_W is 14 at the largest unit counts and latencies execute accepts.
    localparam int ADDRESS_MOST = 16;

    if (ADDRESS_WIDTH > ADDRESS_MOST) begin : illegal_depth
        $fatal(1, "lut_ram: ADDRESS_WIDTH (%0d) must be at most %0d", ADDRESS_WIDTH, ADDRESS_MOST);
    end

    // An illegal ADDRESS_WIDTH builds two words, so that its check above is the
    // first message and not an error of the array.
    localparam int BUILT_ADDRESS_WIDTH = (ADDRESS_WIDTH >= 1 && ADDRESS_WIDTH <= ADDRESS_MOST) ? ADDRESS_WIDTH : 1;

    (* ram_style = "distributed" *) logic [WIDTH-1:0] storage [1 << BUILT_ADDRESS_WIDTH];

    always_ff @(posedge clk) begin
        if (write_enable) begin
            storage[write_address] <= write_data;
        end
    end

    for (genvar port = 0; port < READ_PORTS; port++) begin : reads
        assign read_data[port] = storage[read_address[port]];
    end
endmodule
`endif // LUT_RAM_SV
