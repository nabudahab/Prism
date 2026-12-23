`timescale 1ns/1ps
`include "mmio_if.vh"

// One mmio_register between a scripted host and a device that waits a set
// number of clocks. Address bit 7 selects errors; reads return the write data
// XOR the address. Checks that each access reaches the device once with its
// request held, that the host sees the captured response after the device's
// waits plus three edges, back-to-back accesses, no combinational path from
// device.ready to host.ready, and reset before and after device completion.
// Run: make sim source/soc/component.toml BENCH=mmio_register_tb.sv
module mmio_register_tb;
    logic clk = 0;
    logic n_rst = 0;
    int waits = 0; // clocks the device holds ready low per access
    int age = 0; // clocks the current access has waited at the device
    int operations = 0; // device completions
    mmio_if host();
    mmio_if device();

    always #5 begin
        clk = !clk;
    end
    assign host.clk = clk;
    assign host.n_rst = n_rst;
    assign device.ready = device.valid && age >= waits;
    assign device.error = device.address[7];
    assign device.read_data = device.write_data ^ {32'b0, device.address};
    mmio_register dut(.host(host), .n_rst(n_rst), .device(device));

    always @(posedge clk) begin
        if (device.valid && device.ready) begin
            operations <= operations + 1;
            age <= 0;
        end
        else begin
            age <= device.valid ? age + 1 : 0;
        end
        assert (!device.valid || (device.address == host.address && device.write == host.write &&
            device.write_data == host.write_data && device.byte_enable == host.byte_enable)) else begin
            $fatal(1, "Device request differs from the held host request");
        end
        assert (!(device.valid && host.ready)) else begin
            $fatal(1, "Host completed while the device access was active");
        end
    end

    // Present one access from a falling edge and check its response and length.
    task automatic access(input bit write, input logic [31:0] address, input logic [63:0] data);
        int edges;
        int earlier;
        edges = 0;
        earlier = operations;
        host.valid = 1;
        host.write = write;
        host.address = address;
        host.write_data = data;
        host.byte_enable = 8'hf0;
        do begin
            @(posedge clk);
            edges++;
            @(negedge clk);
        end while (!host.ready);
        assert (host.error == address[7] && host.read_data == (data ^ {32'b0, address})) else begin
            $fatal(1, "Response error=%b data=%h", host.error, host.read_data);
        end
        @(posedge clk);
        edges++;
        @(negedge clk);
        assert (edges == waits + 3 && operations == earlier + 1) else begin
            $fatal(1, "Access took %0d edges and %0d operations with %0d waits", edges, operations - earlier, waits);
        end
    endtask

    initial begin
        int earlier;
        host.valid = 0;
        host.write = 0;
        host.address = 0;
        host.write_data = 0;
        host.byte_enable = 0;
        repeat (2) begin
            @(negedge clk);
        end
        n_rst = 1;
        for (int trial = 0; trial < 24; trial++) begin
            waits = trial % 4;
            access(trial[0], 32'h40 + 32'(trial * 8), {$urandom, $urandom});
        end
        host.valid = 0;
        repeat (3) begin
            @(negedge clk);
        end
        assert (!device.valid && !host.ready && operations == 24) else begin
            $fatal(1, "Idle bridge repeated an access");
        end

        // Phase 0 resets while the device waits; phase 1 resets after it completes.
        for (int phase = 0; phase < 2; phase++) begin
            waits = phase == 0 ? 8 : 0;
            earlier = operations;
            host.valid = 1;
            host.address = 32'h40;
            repeat (2) begin
                @(negedge clk);
            end
            assert (phase == 0 ? device.valid : host.ready) else begin
                $fatal(1, "Reset phase %0d reached the wrong state", phase);
            end
            n_rst = 0;
            host.valid = 0;
            #1;
            assert (!device.valid && !host.ready && !device.n_rst) else begin
                $fatal(1, "Reset left the transport active");
            end
            repeat (2) begin
                @(negedge clk);
            end
            n_rst = 1;
            repeat (3) begin
                @(negedge clk);
            end
            assert (operations == earlier + phase && !device.valid) else begin
                $fatal(1, "Reset phase %0d lost or repeated an operation", phase);
            end
            waits = 0;
            access(1'b1, 32'h48, 64'h1234);
            host.valid = 0;
            @(negedge clk);
        end
        $display("PASS mmio_register: responses, waits, consecutive accesses, errors and reset");
        $finish;
    end

    initial begin
        #10000;
        $fatal(1, "mmio_register timeout");
    end
endmodule
