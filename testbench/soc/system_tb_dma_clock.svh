// DMA clock for a system fixture. With DMA_HALF_PS nonzero, dma_clk toggles
// every DMA_HALF_PS ps from 1.7 ns and ASYNC_DEVICES selects the bank device
// of role dma. Pass ASYNC_DEVICES, dma_clk and n_rst to the system.
            localparam logic [`PRISM_PERIPHERAL_PORTS-1:0] ASYNC_DEVICES =
                DMA_HALF_PS != 0 ? `PRISM_PERIPHERAL_PORTS'(1) << `BENCH_DMA_DEVICE_INDEX : '0;
            logic dma_clk = 0;
            if (DMA_HALF_PS != 0) begin : dma_clock
                initial begin
                    #1.7;
                    forever begin
                        #(real'(DMA_HALF_PS) / 1000.0);
                        dma_clk = !dma_clk;
                    end
                end
            end
