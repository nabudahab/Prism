// Tile clocks for a system fixture that supplies clk. Hart h runs on clk when
// its TILE_HALF_PS field is 0; otherwise its own clock toggles every
// TILE_HALF_PS[16h +: 16] ps from 1.3 ns, and system.sv crosses its tile
// through tile_fabric_cdc.sv. Pass ASYNC_TILES, tile_clk and n_rst for each
// tile reset to the system.
            wire [NUM_HARTS-1:0] tile_clk;
            for (genvar hart = 0; hart < NUM_HARTS; hart++) begin : tile_clocks
                if (ASYNC_TILES[hart]) begin : own
                    logic generated = 1'b0;
                    initial begin
                        #1.3;
                        forever begin
                            #(real'(TILE_HALF_PS[16*hart +: 16]) / 1000.0);
                            generated = !generated;
                        end
                    end
                    assign tile_clk[hart] = generated;
                end
                else begin : fabric
                    assign tile_clk[hart] = clk;
                end
            end
