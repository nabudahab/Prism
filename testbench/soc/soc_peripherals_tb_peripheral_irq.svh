// Peripheral banks receive GPIO edges and looped-back serial traffic. Check interrupt
// claims, W1C priority, masks and serial gating.
// Run: make sim configs/base.toml BENCH=soc_peripherals_tb CASE=peripheral_irq

        bit case_done = 0;
        import memory_map_pkg::*;
        `include "soc_peripheral_layout.vh"
        localparam logic [31:0] GPIO_MASK = `BENCH_IRQ_GPIO_A_MASK;
        localparam logic [31:0] UART_MASK = `BENCH_IRQ_UART_MASK;
        localparam logic [31:0] SPI_MASK = `BENCH_IRQ_SPI_MASK;
        localparam int GPIO_CLAIM_ID = int'(`BENCH_IRQ_GPIO_A_CLAIM_ID);
        localparam int UART_CLAIM_ID = int'(`BENCH_IRQ_UART_CLAIM_ID);
        localparam int SPI_CLAIM_ID = int'(`BENCH_IRQ_SPI_CLAIM_ID);
        logic clk=0;
        always #5 clk=!clk;
        mmio_if bus();
        mmio_if external_bus();
        mmio_if gated_bus();
        mmio_if gated_external_bus();
        localparam int MASTER_PORTS = `PRISM_NUM_MASTERS > 0 ? `PRISM_NUM_MASTERS : 1;
        mmio_if masters[MASTER_PORTS]();
        mmio_if gated_masters[MASTER_PORTS]();
        // Master beats wait at the bench boundary; register accesses never start DMA.
        for (genvar master = 0; master < MASTER_PORTS; master++) begin : master_targets
            assign soc_peripherals_tb.peripheral_irq.masters[master].ready = 1'b0;
            assign soc_peripherals_tb.peripheral_irq.masters[master].error = 1'b0;
            assign soc_peripherals_tb.peripheral_irq.masters[master].read_data = '0;
            assign soc_peripherals_tb.peripheral_irq.gated_masters[master].ready = 1'b0;
            assign soc_peripherals_tb.peripheral_irq.gated_masters[master].error = 1'b0;
            assign soc_peripherals_tb.peripheral_irq.gated_masters[master].read_data = '0;
        end
        logic [7:0] gpio_in=0;
        logic inject_uart=0;
        logic uart_in=1;
        wire [7:0] gpio_out;
        wire [7:0] gpio_oe;
        wire uart_tx;
        wire spi_mosi;
        wire spi_sck;
        wire spi_cs_n;
        wire machine_timer_irq;
        wire machine_external_irq;
    `define PRISM_CONNECT_uart_rx (inject_uart ? uart_in : uart_tx)
    `define PRISM_CONNECT_uart_tx uart_tx
    `define PRISM_CONNECT_spi_miso spi_mosi
    `define PRISM_CONNECT_spi_mosi spi_mosi
    `define PRISM_CONNECT_spi_sck spi_sck
    `define PRISM_CONNECT_spi_cs_n spi_cs_n
    `define PRISM_CONNECT_gpio_in gpio_in
    `define PRISM_CONNECT_gpio_out gpio_out
    `define PRISM_CONNECT_gpio_oe gpio_oe
        soc_peripherals dut(
    `include "soc_bench_connections.vh"
            .private_clk('0), .private_n_rst('0),
            .bus(bus), .external_bus(external_bus), .masters(masters), .machine_software_irq(), .board_n_rst(soc_peripherals_tb.peripheral_irq.bus.n_rst), .source_n_rst(soc_peripherals_tb.peripheral_irq.bus.n_rst),
            .reset_active(1'b0), .reset_acknowledge(1'b0), .exempt_snapshot('0),
            .reset_observed(), .reset_released(), .watchdog_exempt(), .soc_reset_request(),
            .machine_timer_irq(machine_timer_irq), .machine_external_irq(machine_external_irq));
    `undef PRISM_CONNECT_uart_rx
    `undef PRISM_CONNECT_uart_tx
    `undef PRISM_CONNECT_spi_miso
    `undef PRISM_CONNECT_spi_mosi
    `undef PRISM_CONNECT_spi_sck
    `undef PRISM_CONNECT_spi_cs_n
    `undef PRISM_CONNECT_gpio_in
    `undef PRISM_CONNECT_gpio_out
    `undef PRISM_CONNECT_gpio_oe
        // ENABLE_SERIAL=0 removes UART and SPI from both MMIO decode and PRESENT.
        soc_peripherals #(.ENABLE_SERIAL(0)) gated(
    `include "soc_bench_connections.vh"
            .private_clk('0), .private_n_rst('0),
            .bus(gated_bus), .external_bus(gated_external_bus), .masters(gated_masters), .machine_software_irq(), .board_n_rst(soc_peripherals_tb.peripheral_irq.bus.n_rst), .source_n_rst(soc_peripherals_tb.peripheral_irq.bus.n_rst),
            .reset_active(1'b0), .reset_acknowledge(1'b0), .exempt_snapshot('0),
            .reset_observed(), .reset_released(), .watchdog_exempt(), .soc_reset_request(),
            .machine_timer_irq(), .machine_external_irq());
        assign soc_peripherals_tb.peripheral_irq.gated_bus.clk=clk;
        assign soc_peripherals_tb.peripheral_irq.gated_bus.n_rst=soc_peripherals_tb.peripheral_irq.bus.n_rst;
        assign soc_peripherals_tb.peripheral_irq.gated_external_bus.ready=1;
        assign soc_peripherals_tb.peripheral_irq.gated_external_bus.error=1;
        assign soc_peripherals_tb.peripheral_irq.gated_external_bus.read_data=0;
        assign soc_peripherals_tb.peripheral_irq.bus.clk=clk;
        assign soc_peripherals_tb.peripheral_irq.external_bus.ready=1;
        assign soc_peripherals_tb.peripheral_irq.external_bus.error=1;
        assign soc_peripherals_tb.peripheral_irq.external_bus.read_data=0;
        int value;
        task automatic access(input bit wr,
            input int address,
            input int data,
            output int result,
            input bit error_expected=0,
            input logic[3:0] mask=4'hf);
            @(negedge clk);
            soc_peripherals_tb.peripheral_irq.bus.valid=1;
            soc_peripherals_tb.peripheral_irq.bus.write=wr;
            soc_peripherals_tb.peripheral_irq.bus.address=32'(address)&32'hfffffff8;
            soc_peripherals_tb.peripheral_irq.bus.byte_enable=address[2] ? {mask,4'b0} : {4'b0,mask};
            soc_peripherals_tb.peripheral_irq.bus.write_data=address[2] ? {32'(data),32'b0} : {32'b0,32'(data)};
            #1;
            while(!soc_peripherals_tb.peripheral_irq.bus.ready) begin
                @(negedge clk);
                #1;
            end
            assert(soc_peripherals_tb.peripheral_irq.bus.error==error_expected)
                else begin
                    $fatal(1,"MMIO error %h",address);
                end
            result=address[2] ? soc_peripherals_tb.peripheral_irq.bus.read_data[63:32]:soc_peripherals_tb.peripheral_irq.bus.read_data[31:0];
            @(negedge clk);
            soc_peripherals_tb.peripheral_irq.bus.valid=0;
        endtask
        task automatic wr(input int address,
            input int data);
            int ignored;
            access(1,address,data,ignored);
        endtask
        task automatic expect_word(input int address,
            input int expected);
            int result;
            access(0,address,0,result);
            assert(result==expected)
                else begin
                    $fatal(1,"read %h got %h expected %h",address,result,expected);
                end
        endtask
        // Drive one start/data/stop frame on uart_in at 8 clk cycles per bit,
        // matching DIVIDER=8.
        task automatic receive_byte(input logic [7:0] data,
            input bit stop_bit);
            @(negedge clk);
            uart_in=0;
            repeat(8) begin
                @(negedge clk);
            end

            for(int b=0;b<8;b++) begin
                uart_in=data[b];
                repeat(8) begin
                    @(negedge clk);
                end
            end
            uart_in=stop_bit;
            repeat(8) begin
                @(negedge clk);
            end

            uart_in=1;
            repeat(4) begin
                @(negedge clk);
            end
        endtask
        initial begin
            soc_peripherals_tb.peripheral_irq.bus.n_rst=0;
            soc_peripherals_tb.peripheral_irq.bus.valid=0;
            soc_peripherals_tb.peripheral_irq.bus.write=0;
            soc_peripherals_tb.peripheral_irq.bus.address=0;
            soc_peripherals_tb.peripheral_irq.bus.byte_enable=0;
            soc_peripherals_tb.peripheral_irq.bus.write_data=0;
            soc_peripherals_tb.peripheral_irq.gated_bus.valid=0;
            soc_peripherals_tb.peripheral_irq.gated_bus.write=0;
            soc_peripherals_tb.peripheral_irq.gated_bus.address=0;
            soc_peripherals_tb.peripheral_irq.gated_bus.byte_enable=0;
            soc_peripherals_tb.peripheral_irq.gated_bus.write_data=0;
            repeat(3) begin
                @(negedge clk);
            end

            soc_peripherals_tb.peripheral_irq.bus.n_rst=1;
            // IRQ layout: +0 PENDING, +4 ENABLE, +8 ACTIVE, +12 ENABLE_SET,
            // +16 ENABLE_CLEAR, +20 PRESENT, +24 CURRENT_IRQ, +0x100+4*source PRIORITY.
            // Claim IDs are the selected source identities plus one.
            expect_word(`BENCH_IRQ_BASE+20,PERIPHERAL_IRQ_PRESENT);

            // Beat address `BENCH_IRQ_BASE+16 with byte_enable[7:4] reads PRESENT (+20).
            soc_peripherals_tb.peripheral_irq.gated_bus.valid=1;
            soc_peripherals_tb.peripheral_irq.gated_bus.address=`BENCH_IRQ_BASE+16;
            soc_peripherals_tb.peripheral_irq.gated_bus.byte_enable=8'hf0;
            #1;
            while (!soc_peripherals_tb.peripheral_irq.gated_bus.ready) begin
                @(negedge clk);
                #1;
            end
            assert(!soc_peripherals_tb.peripheral_irq.gated_bus.error && soc_peripherals_tb.peripheral_irq.gated_bus.read_data[63:32]==PERIPHERAL_GATED_IRQ_PRESENT)
                else begin
                    $fatal(1,"gated devices remain present");
                end
            @(negedge clk);
            soc_peripherals_tb.peripheral_irq.gated_bus.valid=0;
            @(negedge clk);
            soc_peripherals_tb.peripheral_irq.gated_bus.valid=1;
            soc_peripherals_tb.peripheral_irq.gated_bus.address=`BENCH_UART_BASE;
            soc_peripherals_tb.peripheral_irq.gated_bus.byte_enable=8'h0f;
            #1;
            while (!soc_peripherals_tb.peripheral_irq.gated_bus.ready) begin
                @(negedge clk);
                #1;
            end
            assert(soc_peripherals_tb.peripheral_irq.gated_bus.error)
                else begin
                    $fatal(1,"gated UART still decoded");
                end
            @(negedge clk);
            soc_peripherals_tb.peripheral_irq.gated_bus.valid=0;
            expect_word(`BENCH_IRQ_BASE+4,0);
            assert(!machine_external_irq && machine_timer_irq)
                else begin
                    $fatal(1,"reset sources");
                end
            // Move MTIMECMP (+8/+12) to all ones to clear the reset-time timer level.
            // GPIO +32/+36 select rising pin 0 and falling pin 1; +24 enables edge IRQs.
            wr(`BENCH_TIMER_BASE+8,-1);
            wr(`BENCH_TIMER_BASE+12,-1);
            assert(!machine_timer_irq)
                else begin
                    $fatal(1,"timer clear");
                end
            wr(`BENCH_GPIO_A_BASE+32,1);
            wr(`BENCH_GPIO_A_BASE+36,2);
            gpio_in=1;
            repeat(5) begin
                @(negedge clk);
            end

            expect_word(`BENCH_GPIO_A_BASE+28,1);
            assert(!machine_external_irq)
                else begin
                    $fatal(1,"masked GPIO generated CPU IRQ");
                end
            wr(`BENCH_GPIO_A_BASE+24,3);
            // UART +12 DIVIDER=8 accelerates loopback; +16 enables RX/TX IRQs.
            // SPI +16 enables COMPLETE. Pending registers at +20 retain masked events.
            wr(`BENCH_UART_BASE+12,8);
            wr(`BENCH_UART_BASE+16,3);
            wr(`BENCH_UART_BASE,8'h55);
            wr(`BENCH_SPI_BASE+16,1);
            wr(`BENCH_SPI_BASE,8'ha5);
            // 120 cycles cover the 80-cycle UART frame and the 32-cycle SPI frame
            // (eight bits at the reset DIVIDER of 2 clk edges per half-period).
            repeat(120) begin
                @(negedge clk);
            end

            expect_word(`BENCH_UART_BASE+20,3);
            expect_word(`BENCH_SPI_BASE+20,1);
            expect_word(`BENCH_IRQ_BASE,GPIO_MASK | UART_MASK | SPI_MASK);
            wr(`BENCH_IRQ_BASE+12,GPIO_MASK | UART_MASK | SPI_MASK);
            wr(`BENCH_IRQ_BASE+256+4*(UART_CLAIM_ID-1),8);
            wr(`BENCH_IRQ_BASE+256+4*(SPI_CLAIM_ID-1),12);
            assert(machine_external_irq)
                else begin
                    $fatal(1,"missing external IRQ");
                end
            expect_word(`BENCH_IRQ_BASE+24,SPI_CLAIM_ID); // SPI priority 12 precedes UART priority 8.
            expect_word(`BENCH_IRQ_BASE+8,GPIO_MASK | UART_MASK);
            expect_word(`BENCH_SPI_BASE,8'ha5); // reading DATA clears RX_VALID, which is SPI IRQ_PENDING.COMPLETE
            wr(`BENCH_IRQ_BASE+24,SPI_CLAIM_ID);
            expect_word(`BENCH_IRQ_BASE+24,UART_CLAIM_ID);
            expect_word(`BENCH_UART_BASE+4,8'h55); // consume RX
            wr(`BENCH_UART_BASE+20,2); // acknowledge TX completion separately
            wr(`BENCH_IRQ_BASE+24,UART_CLAIM_ID);
            expect_word(`BENCH_IRQ_BASE+24,GPIO_CLAIM_ID);
            expect_word(`BENCH_IRQ_BASE+8,0);
            wr(`BENCH_IRQ_BASE+24,GPIO_CLAIM_ID); // completion alone does not clear a GPIO edge.
            // Completion makes the held level eligible for the next arbitration sample.
            @(negedge clk);
            assert(machine_external_irq)
                else begin
                    $fatal(1,"completion lost persistent source");
                end
            expect_word(`BENCH_IRQ_BASE+24,GPIO_CLAIM_ID);
            wr(`BENCH_IRQ_BASE+16,GPIO_MASK); // ENABLE_CLEAR masks the held GPIO source.
            wr(`BENCH_IRQ_BASE+24,GPIO_CLAIM_ID);
            expect_word(`BENCH_IRQ_BASE,GPIO_MASK);
            expect_word(`BENCH_IRQ_BASE+8,0);
            assert(!machine_external_irq)
                else begin
                    $fatal(1,"mask failed");
                end
            wr(`BENCH_GPIO_A_BASE+28,1);
            wr(`BENCH_IRQ_BASE+12,GPIO_MASK);
            // Falling pin 1 and rising pin 0 are independent configured events.
            gpio_in=3;
            repeat(5) begin
                @(negedge clk);
            end

            gpio_in=1;
            repeat(5) begin
                @(negedge clk);
            end

            expect_word(`BENCH_GPIO_A_BASE+28,2);
            wr(`BENCH_GPIO_A_BASE+28,2);
            expect_word(`BENCH_IRQ_BASE+24,0);
            // Each completes with error: completing ID 0, a partial CURRENT_IRQ read,
            // a PENDING write and unmapped offset 0x1C.
            access(1,`BENCH_IRQ_BASE+24,0,value,1);
            access(0,`BENCH_IRQ_BASE+24,0,value,1,1);
            access(1,`BENCH_IRQ_BASE,1,value,1);
            access(1,`BENCH_IRQ_BASE+28,1,value,1);
            // Equal priorities choose lower ID; priority zero is still eligible.
            wr(`BENCH_GPIO_A_BASE+32,3);
            wr(`BENCH_GPIO_A_BASE+36,0);
            gpio_in=0;
            repeat(5) begin
                @(negedge clk);
            end

            gpio_in=1;
            repeat(5) begin
                @(negedge clk);
            end

            wr(`BENCH_SPI_BASE,8'h3c);
            repeat(40) begin
                @(negedge clk);
            end

            wr(`BENCH_IRQ_BASE+256+4*(GPIO_CLAIM_ID-1),0);
            wr(`BENCH_IRQ_BASE+256+4*(SPI_CLAIM_ID-1),0);
            if (GPIO_CLAIM_ID < SPI_CLAIM_ID) begin
                expect_word(`BENCH_IRQ_BASE+24,GPIO_CLAIM_ID);
                wr(`BENCH_GPIO_A_BASE+28,1);
                wr(`BENCH_IRQ_BASE+24,GPIO_CLAIM_ID);
                expect_word(`BENCH_IRQ_BASE+24,SPI_CLAIM_ID);
                wr(`BENCH_SPI_BASE+20,1);
                wr(`BENCH_IRQ_BASE+24,SPI_CLAIM_ID);
            end
            else begin
                expect_word(`BENCH_IRQ_BASE+24,SPI_CLAIM_ID);
                wr(`BENCH_SPI_BASE+20,1);
                wr(`BENCH_IRQ_BASE+24,SPI_CLAIM_ID);
                expect_word(`BENCH_IRQ_BASE+24,GPIO_CLAIM_ID);
                wr(`BENCH_GPIO_A_BASE+28,1);
                wr(`BENCH_IRQ_BASE+24,GPIO_CLAIM_ID);
            end
            expect_word(`BENCH_IRQ_BASE+8,0);
            // A W1C on the edge-capture cycle must not discard the new GPIO edge.
            gpio_in=0;
            repeat(5) begin
                @(negedge clk);
            end

            wr(`BENCH_GPIO_A_BASE+28,255);
            @(negedge clk);
            // Decoder capture precedes device completion by one edge. Starting
            // W1C here aligns completion with the third-edge input event.
            gpio_in=1;
            wr(`BENCH_GPIO_A_BASE+28,1);
            expect_word(`BENCH_GPIO_A_BASE+28,1);
            wr(`BENCH_GPIO_A_BASE+28,1);
            // Missing sources cannot be enabled; high-byte writes do not touch lows.
            wr(`BENCH_IRQ_BASE+4,-1);
            expect_word(`BENCH_IRQ_BASE+4,PERIPHERAL_IRQ_PRESENT);
            access(1,`BENCH_IRQ_BASE+4,0,value,0,4'h8);
            expect_word(`BENCH_IRQ_BASE+4,PERIPHERAL_IRQ_PRESENT & 32'h00ffffff);
            access(1,`BENCH_IRQ_BASE+256+4*(GPIO_CLAIM_ID-1),15,value,0,4'h2);
            expect_word(`BENCH_IRQ_BASE+256+4*(GPIO_CLAIM_ID-1),0);
            // Drive UART RX directly: the second byte arrives while the first is
            // unread (OVERRUN) and has a low stop bit (FRAME_ERROR). Both are
            // enabled and cleared independently; RX keeps the first byte.
            wr(`BENCH_IRQ_BASE+4,PERIPHERAL_IRQ_PRESENT);
            inject_uart=1;
            wr(`BENCH_UART_BASE+16,12);
            receive_byte(8'h96,1);
            receive_byte(8'hab,0);
            expect_word(`BENCH_UART_BASE+20,13);
            assert(machine_external_irq)
                else begin
                    $fatal(1,"UART error IRQ missing");
                end
            wr(`BENCH_UART_BASE+20,12);
            expect_word(`BENCH_UART_BASE+20,1);
            assert(!machine_external_irq)
                else begin
                    $fatal(1,"UART error IRQ not cleared");
                end
            expect_word(`BENCH_UART_BASE+4,8'h96);
            soc_peripherals_tb.peripheral_irq.bus.n_rst=0;
            #1;
            assert(!machine_external_irq && !machine_timer_irq)
                else begin
                    $fatal(1,"reset IRQ masking");
                end
            $display("PASS: peripheral events, disabled retention, priorities, claims, completion, device service and reset");
            case_done = 1;
        end
        initial begin
            #100000;
            if (!case_done) begin
                $fatal(1, "Peripheral IRQ timeout");
            end
        end
