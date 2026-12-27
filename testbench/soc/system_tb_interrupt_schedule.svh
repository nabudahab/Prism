// RAM program fixture. GPIO A output bits 7:1 announce each phase. A seeded
// delay precedes a transition on pin 0 of one or both banks.
// After cache cleanup, check the firmware's RAM log against the driven edges,
// programmed priorities and overlapping machine interrupt causes.
// Run: make sim verification/configs/base_peripherals.toml BENCH=system_tb CASE=interrupt_schedule_lat2_seed1
    localparam int FIRST_SINGLE_PHASE = 3;
    localparam int SINGLE_EVENTS = 48;
    localparam int LAST_PHASE = FIRST_SINGLE_PHASE + SINGLE_EVENTS - 1;
    localparam int OVERLAP_TRAPS = 6; // Two GPIO pairs, one MSIP, one timer.
    localparam int EXPECTED_TRAPS = OVERLAP_TRAPS + SINGLE_EVENTS;
    localparam word_t CLAIM_A = `BENCH_IRQ_GPIO_A_CLAIM_ID;
    localparam word_t CLAIM_B = `BENCH_IRQ_GPIO_B_CLAIM_ID;
    localparam word_t LOWER_CLAIM_ID = (CLAIM_A < CLAIM_B) ? CLAIM_A : CLAIM_B;
    localparam word_t HIGHER_CLAIM_ID = (CLAIM_A < CLAIM_B) ? CLAIM_B : CLAIM_A;
    localparam word_t MACHINE_EXTERNAL = trap_causes_pkg::INTERRUPT_BIT | trap_causes_pkg::IRQ_EXTERNAL;
    localparam word_t MACHINE_SOFTWARE = trap_causes_pkg::INTERRUPT_BIT | trap_causes_pkg::IRQ_SOFTWARE;
    localparam word_t MACHINE_TIMER = trap_causes_pkg::INTERRUPT_BIT | trap_causes_pkg::IRQ_TIMER;
    typedef struct packed {
        word_t cause;
        word_t claim;
    } interrupt_service_t;
    localparam interrupt_service_t OVERLAP_SERVICE[OVERLAP_TRAPS] = '{
        // Phase 1 ranks by programmed priority, then drains MSIP and MTIP.
        '{MACHINE_EXTERNAL, HIGHER_CLAIM_ID},
        '{MACHINE_EXTERNAL, LOWER_CLAIM_ID},
        '{MACHINE_SOFTWARE, 0},
        '{MACHINE_TIMER, 0},
        // Phase 2 breaks the GPIO priority tie by source number.
        '{MACHINE_EXTERNAL, LOWER_CLAIM_ID},
        '{MACHINE_EXTERNAL, HIGHER_CLAIM_ID}
    };

    logic [7:0] gpio_in = '0;
    logic [7:0] gpio_b_in = '0;
    wire [7:0] gpio_out;
    bit interrupt_schedule_enabled;
    int unsigned irq_seed;
    word_t trap_log_address;
    word_t single_claim[SINGLE_EVENTS];
    int driven_phases = 0;

    initial begin : drive_interrupt_schedule
        int unsigned random_state;
        int unsigned delay_cycles;
        interrupt_schedule_enabled = $value$plusargs("IRQ_SEED=%d", irq_seed);
        if (interrupt_schedule_enabled) begin
            if (NUM_HARTS != 1 || !`BENCH_HAS_IRQ_GPIO_A || !`BENCH_HAS_IRQ_GPIO_B ||
                !`BENCH_HAS_IRQ || !`BENCH_HAS_TIMER ||
                !$value$plusargs("TRAP_LOG=%h", trap_log_address)) begin
                $fatal(1, "IRQ_SEED requires a single hart, two routed GPIO banks, IRQ, timer and TRAP_LOG");
            end
            random_state = irq_seed;
            @(posedge n_rst);
            for (int phase = 1; phase <= LAST_PHASE; phase++) begin
                // Wait on the signal, not on the comparison: Verilator unrolls this loop
                // and schedules each distinct wait expression separately in every case.
                // An unknown phase keeps waiting.
                while (gpio_out[7:1] !== 7'(phase)) begin
                    @(gpio_out);
                end
                // 32-bit LCG (Numerical Recipes). Use upper bits to vary the
                // wait over 37..485 CPU clocks, then draw again for the bank.
                random_state = 32'd1664525 * random_state + 32'd1013904223;
                delay_cycles = 37 + (random_state >> 16) % 449;
                repeat (delay_cycles) begin
                    @(negedge clk);
                end
                if (phase < FIRST_SINGLE_PHASE) begin
                    gpio_in[0] = !gpio_in[0];
                    gpio_b_in[0] = !gpio_b_in[0];
                end
                else begin
                    random_state = 32'd1664525 * random_state + 32'd1013904223;
                    if (random_state[31]) begin
                        gpio_in[0] = !gpio_in[0];
                        single_claim[phase - FIRST_SINGLE_PHASE] = CLAIM_A;
                    end
                    else begin
                        gpio_b_in[0] = !gpio_b_in[0];
                        single_claim[phase - FIRST_SINGLE_PHASE] = CLAIM_B;
                    end
                end
                driven_phases++;
            end
        end
    end

    function automatic word_t inspect_irq_word(input int word_index);
        return system_tb.program_mode.DUT.RAM.inspect_word(word_index);
    endfunction

    task automatic check_interrupt_schedule;
        int log_word;
        word_t trap_count;
        interrupt_service_t expected;
        word_t cause;
        word_t mepc;
        word_t claim;
        word_t instruction;
        int load_boundaries = 0;
        int store_boundaries = 0;
        int branch_boundaries = 0;
        int csr_boundaries = 0;
        int multiply_boundaries = 0;
        int divide_boundaries = 0;

        log_word = int'((trap_log_address - memory_map_pkg::RAM_BASE) / 4);
        trap_count = inspect_irq_word(log_word);
        if (driven_phases != LAST_PHASE || trap_count !== word_t'(EXPECTED_TRAPS)) begin
            $fatal(1, "IRQ seed %0d drove %0d/%0d phases and logged %0d/%0d traps",
                irq_seed, driven_phases, LAST_PHASE, trap_count, EXPECTED_TRAPS);
        end

        for (int index = 0; index < EXPECTED_TRAPS; index++) begin
            if (index < OVERLAP_TRAPS) begin
                expected = OVERLAP_SERVICE[index];
            end
            else begin
                expected = '{MACHINE_EXTERNAL, single_claim[index - OVERLAP_TRAPS]};
            end
            cause = inspect_irq_word(log_word + 1 + 3*index);
            mepc = inspect_irq_word(log_word + 2 + 3*index);
            claim = inspect_irq_word(log_word + 3 + 3*index);
            if (cause !== expected.cause || claim !== expected.claim) begin
                $fatal(1, "IRQ seed %0d trap %0d mepc=%08x cause=%08x claim=%0d expected cause=%08x claim=%0d",
                    irq_seed, index, mepc, cause, claim, expected.cause, expected.claim);
            end

            // Report resume-instruction coverage without constraining where a
            // core accepts an interrupt in its execution of the foreground.
            if (index >= OVERLAP_TRAPS) begin
                instruction = inspect_irq_word(int'((mepc - memory_map_pkg::RAM_BASE) / 4));
                case (instruction[6:0])
                    7'h03: begin // LOAD
                        load_boundaries++;
                    end

                    7'h23: begin // STORE
                        store_boundaries++;
                    end

                    7'h63: begin // BRANCH
                        branch_boundaries++;
                    end

                    7'h73: begin // SYSTEM (the foreground uses CSRRW)
                        csr_boundaries++;
                    end

                    7'h33: begin // OP, with funct7=1 for M extension operations
                        if (instruction[31:25] == 7'd1) begin
                            if (instruction[14]) begin // DIV/REM have funct3 >= 4.
                                divide_boundaries++;
                            end
                            else begin
                                multiply_boundaries++;
                            end
                        end
                    end

                    default: begin
                    end
                endcase
            end
        end
        $display("IRQ seed %0d RAM_LAT=%0d checked %0d traps, resume PCs: load=%0d store=%0d branch=%0d csr=%0d mul=%0d div=%0d",
            irq_seed, RAM_LAT, trap_count, load_boundaries, store_boundaries, branch_boundaries,
            csr_boundaries, multiply_boundaries, divide_boundaries);
    endtask
