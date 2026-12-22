// A successful instruction lookup returns both words of its aligned beat and
// the addressed word. The bench supplies independently computed memory words.
// Run: make sim source/caches/instruction/component.toml BENCH=icache_tb
// Run: make sim source/caches/uncached/component.toml BENCH=uncached_instruction_tb
task automatic check_instruction_hit(
    input logic [31:0] address,
    input logic hit,
    input logic access_fault,
    input logic [31:0] read_data,
    input logic [63:0] read_beat,
    input logic [31:0] lower_word,
    input logic [31:0] upper_word
);
    assert (hit && !access_fault && read_beat == {upper_word, lower_word} &&
        read_data == (address[2] ? upper_word : lower_word))
    else begin
        $fatal(1, "Lookup %08x: hit=%b fault=%b word=%08x beat=%016x expected beat=%08x%08x",
            address, hit, access_fault, read_data, read_beat, upper_word, lower_word);
    end
endtask
