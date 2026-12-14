///////////////////////////////////////////////////////////////////////////////
// dac_serializer.v
// Shifts an 8-bit DAC code out serially (MSB-first) with SCLK/MOSI/CS.
// shift_reg is driven from a single always block (synthesis requires this -
// Icarus simulation tolerated two separate blocks assigning it, but Yosys
// correctly rejects that as multiple conflicting drivers).
//
// Back-to-back fix (found by formal verification, property I3 below):
// in the cycle where `done` fires, the edge counter is free again but the CS
// state machine is still in TRANSFER. A `start` in that cycle used to be
// accepted by the SCLK and shift-register blocks but ignored by the CS block,
// so CS rose in the middle of the next transfer and corrupted the DAC write.
// A transfer is now accepted only once CS has been released, and all three
// blocks use the same `accept` signal. (scan_fsm never issued a start in that
// cycle, so this was a latent bug rather than a live one.)
///////////////////////////////////////////////////////////////////////////////

module dac_serializer (
    input        clk,
    input        rst_n,       // active-low reset

    input  [7:0] data_in,     // 8-bit DAC code to shift out
    input        start,       // pulse: begin shifting out data_in
    output       ready,       // high when idle AND chip-select released
    output reg   done,        // 1-cycle pulse when byte finished

    output reg   sclk,
    output       mosi,        // always = shift_reg[7], no extra pipeline delay
    output reg   cs_n         // active-low chip select
);

    localparam IDLE     = 1'b0;
    localparam TRANSFER = 1'b1;

    reg       sm_cs;
    reg [4:0] clk_edges_left;
    reg       trailing_edge;
    reg [7:0] shift_reg;
    reg       ready_r;        // edge counter idle

    assign mosi   = shift_reg[7];   // MSB always visible on the wire
    assign ready  = ready_r & cs_n;
    wire   accept = start & ready;  // the one place a transfer is accepted

    // ------------------------------------------------------------
    // CS control state machine
    // ------------------------------------------------------------
    always @(posedge clk or negedge rst_n) begin
        if (~rst_n) begin
            sm_cs <= IDLE;
            cs_n  <= 1'b1;
        end
        else begin
            case (sm_cs)
                IDLE: begin
                    if (accept) begin
                        cs_n  <= 1'b0;
                        sm_cs <= TRANSFER;
                    end
                end
                TRANSFER: begin
                    if (done) begin
                        cs_n  <= 1'b1;
                        sm_cs <= IDLE;
                    end
                end
                default: begin
                    cs_n  <= 1'b1;
                    sm_cs <= IDLE;
                end
            endcase
        end
    end

    // ------------------------------------------------------------
    // SCLK generation, edge pulses, and done (from edge counter directly)
    // ------------------------------------------------------------
    always @(posedge clk or negedge rst_n) begin
        if (~rst_n) begin
            ready_r        <= 1'b1;
            clk_edges_left <= 5'd0;
            trailing_edge  <= 1'b0;
            sclk           <= 1'b0;
            done           <= 1'b0;
        end
        else begin
            trailing_edge <= 1'b0;
            done          <= 1'b0;

            if (accept) begin
                ready_r        <= 1'b0;
                clk_edges_left <= 5'd16;   // 8 bits x 2 edges/bit
            end
            else if (clk_edges_left > 0) begin
                sclk <= ~sclk;

                if (sclk == 1'b1)
                    trailing_edge <= 1'b1;   // about to go 1 -> 0

                if (clk_edges_left == 5'd1) begin
                    ready_r <= 1'b1;
                    done    <= 1'b1;   // last edge processed, pulse done
                end

                clk_edges_left <= clk_edges_left - 1'b1;
            end
        end
    end

    // ------------------------------------------------------------
    // Shift register: single process, driven by both load and shift
    // conditions (merged here so synthesis sees exactly one driver)
    // ------------------------------------------------------------
    always @(posedge clk or negedge rst_n) begin
        if (~rst_n) begin
            shift_reg <= 8'h00;
        end
        else if (accept) begin
            shift_reg <= data_in;        // load new byte
        end
        else if (trailing_edge) begin
            shift_reg <= {shift_reg[6:0], 1'b0};   // shift left
        end
    end

`ifdef FORMAL
    // ------------------------------------------------------------------------
    // Formal properties (SymbiYosys, see formal/). Only compiled when FORMAL
    // is defined, so simulation and synthesis never see them.
    // ------------------------------------------------------------------------
    reg f_past_valid = 1'b0;
    always @(posedge clk) f_past_valid <= 1'b1;
    initial assume (!rst_n);

    // I1: SCLK parity is tied to the remaining edge count (starts at 16, even)
    always @(*) assert (sclk == clk_edges_left[0]);

    // I2: SCLK is only high while chip-select is asserted (low)
    always @(*) if (sclk) assert (!cs_n);

    // I3: CS stays asserted for as long as edges remain. This is the property
    //     that failed before the back-to-back fix described at the top.
    always @(*) if (clk_edges_left != 5'd0) assert (!cs_n);

    // I4: done is a single-cycle pulse
    always @(posedge clk)
        if (f_past_valid && rst_n && $past(rst_n) && $past(done)) assert (!done);

    // Helper invariants: rule out unreachable states so k-induction can prove
    // I1-I4 for all time, not just up to the BMC depth.
    always @(*) begin
        assert (clk_edges_left <= 5'd16);
        assert (ready_r == (clk_edges_left == 5'd0));
        assert (cs_n == (sm_cs == IDLE));
        if (done) assert (sm_cs == TRANSFER && clk_edges_left == 5'd0);
        if (sm_cs == TRANSFER && clk_edges_left == 5'd0) assert (done);
    end

    always @(*) cover (done);
`endif

endmodule // dac_serializer
