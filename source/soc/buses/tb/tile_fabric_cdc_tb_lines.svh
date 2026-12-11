// Line transactions beside a fetch stream: COHERENT_READ and
// COHERENT_READ_EXCLUSIVE reads of shared and unshared lines, write-backs
// that pause zero to four tile cycles between their beats with a decoy
// payload, upgrades, and a line read whose low beat errors. Checks both beats
// and shared of each read, that each write-back's beats reach memory and the
// decoy never does, that the fabric half runs a paced write-back's high beat
// only after the tile presents it, that an upgrade runs one fabric upgrade, and
// that a low-beat error ends the line after one beat.
// Run: make sim source/soc/component.toml BENCH=tile_fabric_cdc_tb

        localparam int OPERATIONS = 16;

        initial begin : stimulus
            int lines_run;
            int write_backs;
            int upgrades;
            int beats_before;
            beat_t [LINE_BEATS-1:0] data;
            lines_run = 0;
            write_backs = 0;
            upgrades = 0;
            if (selected()) begin
                for (int run = 0; run < RUNS; run++) begin
                    configure(run);
                    fork
                        begin
                            for (int index = 0; index < 12; index++) begin
                                tile_fetch(RAM | 32'(index * 8 + 32'h400));
                            end
                        end
                        begin
                            for (int index = 0; index < OPERATIONS; index++) begin
                                @(negedge tile_clk);
                                case (index % 4)
                                    0: begin
                                        tile_line_read(index % 8 == 0 ? COHERENT_READ : COHERENT_READ_EXCLUSIVE,
                                            random_line(1'($urandom_range(1, 0))));
                                        lines_run++;
                                    end

                                    1: begin
                                        data[0] = {$urandom, $urandom};
                                        data[1] = {$urandom, $urandom};
                                        tile_write_back(random_line(1'b0), data, (index / 4 + run) % 5);
                                        write_backs++;
                                    end

                                    2: begin
                                        tile_upgrade(random_line(1'b1));
                                        upgrades++;
                                    end

                                    default: begin
                                        beats_before = fabric_beats;
                                        tile_line_read(COHERENT_READ, FAULT | 32'h100);
                                        check(fabric_beats == beats_before + 1, "line continued after a low-beat error");
                                    end
                                endcase
                            end
                        end
                    join
                end
                check(paced_edges > 0, "no write-back paused at the fabric");
                finish($sformatf("lines=%0d write_backs=%0d paced_edges=%0d upgrades=%0d", lines_run, write_backs,
                    paced_edges, upgrades));
            end
            else begin
                done = 1'b1;
            end
        end
