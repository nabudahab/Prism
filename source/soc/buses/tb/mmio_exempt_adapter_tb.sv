`timescale 1ns/1ps
`include "mmio_if.vh"

// One exemption adapter with a controlled ready/error device and a consuming
// operation counter. Checks direct device/host completion, consecutive beats,
// backpressure, reset cancellation with retained state, and that a write or
// read completed just before reset counts exactly once. Address bit 7 selects
// errors; successful reads XOR the address into the payload.
// Run: make sim source/soc/component.toml BENCH=mmio_exempt_adapter_tb.sv
module mmio_exempt_adapter_tb;
    logic clk = 0;
    logic n_rst = 0;
    logic ready = 0;
    int operations = 0;
    int earlier_operations; // operations before the reset-after-completion trial
    mmio_if host();
    mmio_if device();

    always #5 clk = !clk;
    assign host.clk = clk;
    assign host.n_rst = n_rst;
    assign device.ready = ready;
    assign device.error = device.address[7];
    assign device.read_data = device.write_data ^ {32'b0, device.address};
    mmio_exempt_adapter dut(host, 1'b1, device);

    always @(posedge clk) begin
        if (device.valid && device.ready && !device.error) begin
            operations++;
        end
        assert ((host.valid && host.ready) == (device.valid && device.ready)) else begin
            $fatal(1, "Host and device completion edges differ");
        end
    end

    task automatic tick;
        @(posedge clk);
        @(negedge clk);
    endtask

    initial begin
        host.valid = 0;
        host.write = 1;
        host.address = 32'h40;
        host.write_data = 64'h1234;
        host.byte_enable = 8'h0f;
        tick();
        n_rst = 1;
        host.valid = 1;
        ready = 1;
        #1;
        assert (!host.ready && !device.valid) else begin
            $fatal(1, "Request issued before reset-release edge");
        end
        tick();
        assert (host.ready && host.read_data == 64'h1274 && operations == 0) else begin
            $fatal(1, "Ready device adds an issue clock");
        end
        tick();
        assert (operations == 1 && host.ready && device.valid) else begin
            $fatal(1, "Completion inserted a bubble");
        end
        tick();
        assert (operations == 2 && host.ready) else begin
            $fatal(1, "Consecutive identical requests failed to complete");
        end

        ready = 0;
        tick();
        repeat (3) begin
            assert (device.valid && !host.ready && device.address == 32'h40 &&
                device.write_data == 64'h1234 && device.byte_enable == 8'h0f) else begin
                $fatal(1, "Waiting request changed");
            end
            tick();
        end
        n_rst = 0;
        host.valid = 0;
        #1;
        ready = 1;
        #1;
        assert (!device.valid && !host.ready && device.n_rst && operations == 2) else begin
            $fatal(1, "Reset failed to cancel transport or preserve device state");
        end
        tick();
        n_rst = 1;
        host.address = 32'h80;
        host.valid = 1;
        tick();
        assert (host.ready && host.error) else begin
            $fatal(1, "Device error missed completion");
        end
        tick();
        host.valid = 0;
        assert (operations == 2) else begin
            $fatal(1, "Error changed device state");
        end

        // A reset just after a completion edge keeps that write or consuming
        // read applied exactly once and cancels the repeated request.
        host.address = 32'h40;
        for (int write = 1; write >= 0; write--) begin
            host.write = 1'(write);
            earlier_operations = operations;
            host.valid = 1;
            #1;
            while (!host.ready) begin
                tick();
            end
            @(posedge clk);
            #1;
            n_rst = 0;
            host.valid = 0;
            #1;
            assert (operations == earlier_operations + 1 && !device.valid && !host.ready) else begin
                $fatal(1, "Reset after completion lost or repeated the beat (write=%0d)", write);
            end
            tick();
            n_rst = 1;
            tick();
            assert (operations == earlier_operations + 1) else begin
                $fatal(1, "Reset release replayed a completed beat (write=%0d)", write);
            end
        end
        $display("PASS exemption adapter: direct completion, consecutive beats, waits, reset and errors");
        $finish;
    end

    initial begin
        #1000;
        $fatal(1, "Adapter timeout");
    end
endmodule
