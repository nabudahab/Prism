        // A 16-bit Galois LFSR with taps 16, 14, 13 and 11. Only a committed
        // insertion advances the stream, so stalls cannot change the victim.
        logic [15:0] stream;
        always_ff @(posedge clk or negedge n_rst) begin
            if (!n_rst) begin
                stream <= 16'(SEED);
            end
            else if (update_kind == INSERT) begin
                stream <= (stream >> 1) ^ (stream[0] ? 16'hb400 : 16'b0);
            end
        end
        assign candidate = {PORTS{way_t'(stream)}};
