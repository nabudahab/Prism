        wire [CLOCK_COUNT-1:0] clocks;
        logic n_rst = 0;
        logic cold_n_rst = 0;
        logic [7:0] shared_input = 8'h50;
        int unsigned debug_address = 0;
        wire [31:0] debug_data[COUNT];
        wire [7:0] outputs[COUNT];
        wire [7:0] enables[COUNT];
        wire [COUNT-1:0] halted;
        logic [COUNT-1:0] rx = '1;
        wire [COUNT-1:0] tx;
        logic host_rx = 1;
        wire host_tx;
        wire clk = clocks[HOST_CLOCK];
        wire [31:0] debug0 = debug_data[0];
        wire [31:0] debug1 = debug_data[COUNT-1];
        // 868 = 100 MHz / 115200 baud, rounded; UART cases require that host rate.
        localparam int UART_DIVIDER = 868;
        for (genvar domain = 0; domain < CLOCK_COUNT; domain++) begin : clock_domains
            logic domain_clk = 0;
            assign clocks[domain] = domain_clk;
            initial begin
                real half_period;
                if (!$value$plusargs($sformatf("CLOCK%0d_HALF_NS=%%f", domain), half_period)) begin
                    $fatal(1, "Missing clock period for domain %0d", domain);
                end
                forever begin
                    #(half_period) domain_clk = ~domain_clk;
                end
            end
        end
        `include "prism_system_bindings.svh"
