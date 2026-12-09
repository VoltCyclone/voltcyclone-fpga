//
// PCILeech FPGA.
//
// R1 requester tracking: entry table, timers and sweep.
// Contract: PCILeechFWGenerator docs/development/MSIX_REQUESTER_CONTRACT.md
// sections 4 (entry), 6 (lifecycle), 8 (timer/control), 9 (Transactions Pending).
//
// One entry per internal tag. FREE -> RESERVED on admit, RESERVED -> ISSUED at the
// accepted tlast (timestamp and the live timeout code/Disable latched here), and
// ISSUED/QUARANTINED -> FREE on a final or terminal completion. A sweep visits one
// entry per cycle: an ISSUED entry whose latched limit has elapsed, with neither the
// latched nor the live Disable set, becomes QUARANTINED and raises a timeout event; a
// QUARANTINED entry is released after its drain interval. A retire for the entry the
// sweep is visiting wins over its expiry in the same cycle. Issue and quarantine times
// are kept separately; elapsed time is modular, so an entry held ISSUED by the live Disable for more than 2^W ticks can
// expire up to one counter period late after Disable clears, never early.
//
// FLR (contract section 6): every ISSUED entry becomes QUARANTINED at once and drains
// Q after the FLR, using its latched code (64 s if Disable was latched); no timeout
// event is raised. Every RESERVED entry is marked doomed and stays RESERVED until its
// packet is resolved: a discard (release) frees it, and an accepted tlast sends it
// straight to QUARANTINED, draining Q after that issue. The drain start of a
// QUARANTINED entry is therefore its issue time (quarantined at issue), the last FLR
// time (quarantined by an FLR), or the sweep's quarantine time. A second FLR moves the
// shared FLR time forward, which can only delay the release of entries quarantined by
// the first one.
//
`timescale 1ns / 1ps
`include "pcileech_req_defs.svh"

module pcileech_req_table #(
    parameter longint CLK_PCIE_HZ = 62_500_000,
    parameter int     TICK_CYCLES = 64,
    parameter int     W           = 28
) (
    input           clk,
    input           rst,            // link session abort: every entry -> FREE
    input           flr,            // cfg_received_func_lvl_rst, one-cycle event
    input  [3:0]    ctl_code,       // cfg_dcommand2[3:0], one-cycle register in pcileech_pcie_a7
    input           ctl_disable,    // cfg_dcommand2[4], one-cycle register in pcileech_pcie_a7
    // admit (req_gate): FREE -> RESERVED
    input           adm_valid,
    input  [7:0]    adm_tag,
    input  [7:0]    adm_host_tag,
    input  [12:0]   adm_bc,
    input  [6:0]    adm_la,
    input  [2:0]    adm_tc,
    input  [1:0]    adm_attr,
    // issue (req_tx_obs): RESERVED -> ISSUED at accepted tlast
    input           iss_valid,
    input  [7:0]    iss_tag,
    // release (req_gate): RESERVED -> FREE when its packet is discarded
    input           rel_valid,
    input  [7:0]    rel_tag,
    // lookup (req_rx_cpl), combinational
    input  [7:0]    lk_tag,
    output [1:0]    lk_state,
    output [7:0]    lk_host_tag,
    output          lk_superseded,
    output [12:0]   lk_remaining,
    output [6:0]    lk_next_la,
    output [2:0]    lk_tc,
    output [1:0]    lk_attr,
    // update (req_rx_cpl): progress, or retire -> FREE
    input           up_valid,
    input  [7:0]    up_tag,
    input           up_retire,
    input  [12:0]   up_remaining,
    input  [6:0]    up_next_la,
    // status
    output [255:0]  free,
    output reg      to_valid,       // timeout event (ISSUED -> QUARANTINED)
    output reg [7:0] to_tag,
    output     [8:0] n_reserved,    // counts lag one cycle; n_reserved includes
    output reg [8:0] n_issued,      // an admission still in the count stage
    output reg [8:0] n_quarantined,
    output          trn_pending,    // RESERVED or ISSUED exist (QUARANTINED excluded)
    output reg      err_bypass,     // sticky: issue for a tag that is not RESERVED
    output reg      err_release     // sticky: release for a tag that is not RESERVED
);
    // ---- entry storage ----------------------------------------------------------------------
    // Per-entry control state lives in flops; every wide field lives in distributed RAM
    // with exactly one writer and asynchronous reads, so no field needs a per-bit
    // multi-port write mux (an all-flop table is ~42k LUTs on the xc7a100t).
    reg [1:0]   st  [0:255];        // flops: written by admit, issue, update, sweep, reset
    reg         sup [0:255];        // flops: superseded
    reg         fl  [0:255];        // flops: RESERVED or ISSUED at an FLR since admission

    reg [12:0]  meta  [0:255];      // RAM, admit:  {host_tag, tc, attr}
    reg [7:0]   hostc [0:255];      // RAM, admit:  host_tag copy for the supersede read
    reg [19:0]  rem_a [0:255];      // RAM, admit:  {remaining, next LA}
    reg [19:0]  rem_u [0:255];      // RAM, update: {remaining, next LA}
    reg [W+5:0] issr  [0:255];      // RAM, issue:  {quarantined at issue, issue time, code, disable}
    reg [W-1:0] tqr   [0:255];      // RAM, sweep:  quarantine time
    reg [7:0]   rev   [0:255];      // RAM, admit:  host tag -> newest internal tag
    // Live-value table as two single-writer 1-bit RAMs: ga ^ gu = 1 when
    // remaining/next LA is newest in the update bank. Admission copies gu into
    // ga (XOR 0); a progress update writes ~ga into gu (XOR 1). This replaces a
    // 256:1 mux over 256 flops on the completion lookup path with two
    // RAM256X1S reads. Admission targets a FREE tag and updates an
    // ISSUED/QUARANTINED one, so the two writers never share a tag in a cycle.
    // No reset is needed: every admission writes ga before the entry can be
    // looked up as ISSUED or QUARANTINED.
    reg         ga    [0:255];      // RAM, admit:  live-value bit, admission bank
    reg         gu    [0:255];      // RAM, update: live-value bit, update bank

    integer i;
    initial for (i = 0; i < 256; i = i + 1) begin
        meta[i] = '0; hostc[i] = '0; rem_a[i] = '0; rem_u[i] = '0;
        issr[i] = '0; tqr[i] = '0; rev[i] = '0; ga[i] = 1'b0; gu[i] = 1'b0;
    end

    genvar g;
    generate for (g = 0; g < 256; g = g + 1) begin : g_free
        assign free[g] = (st[g] == `REQ_ST_FREE);
    end endgenerate

    // ---- retire: registered, applied one cycle later -------------------------------------------
    // The retire decision ends the completion lookup path (lookup, progress check, retire).
    // Writing st[] from it in the same cycle put that path in front of every entry's state
    // enable (the worst userclk1 path). The retire is registered here and applied on the
    // next edge, after every other writer, so it wins as before. While it is pending the
    // entry reads FREE at the lookup port, the sweep treats it as retired, and the
    // allocator sees it FREE one cycle later (conservative).
    reg         ret_q;
    reg  [7:0]  ret_tag_q;
    always @(posedge clk)
        if (rst) begin
            ret_q <= 1'b0; ret_tag_q <= 8'd0;
        end else begin
            ret_q <= up_valid && up_retire; ret_tag_q <= up_tag;
        end

    wire [12:0] lk_meta = meta[lk_tag];
    wire        lk_lvt  = ga[lk_tag] ^ gu[lk_tag];
    wire [19:0] lk_rem  = lk_lvt ? rem_u[lk_tag] : rem_a[lk_tag];
    assign lk_state      = (ret_q && ret_tag_q == lk_tag) ? `REQ_ST_FREE : st[lk_tag];
    assign lk_host_tag   = lk_meta[12:5];
    assign lk_remaining  = lk_rem[19:7];
    assign lk_next_la    = lk_rem[6:0];
    assign lk_tc         = lk_meta[4:2];
    assign lk_attr       = lk_meta[1:0];

    // ---- timebase ---------------------------------------------------------------------------
    reg [W-1:0] now;
    reg [15:0]  presc;
    always @(posedge clk)
        if (rst) begin
            now <= '0; presc <= 16'd0;
        end else if (presc == 16'(TICK_CYCLES - 1)) begin
            now <= now + 1'b1; presc <= 16'd0;
        end else
            presc <= presc + 16'd1;
    // The same timebase one cycle ahead (now_la == now on the next edge), so the
    // sweep's read stage sees the time its decision is applied at.
    reg [W-1:0] now_la;
    reg [15:0]  presc_la;
    always @(posedge clk)
        if (rst) begin
            now_la   <= (TICK_CYCLES == 1) ? W'(1) : W'(0);
            presc_la <= (TICK_CYCLES == 1) ? 16'd0 : 16'd1;
        end else if (presc_la == 16'(TICK_CYCLES - 1)) begin
            now_la <= now_la + 1'b1; presc_la <= 16'd0;
        end else
            presc_la <= presc_la + 16'd1;

    // ---- sweep: two stages ------------------------------------------------------------------
    // The sweep visits entry sw_idx in cycle t. Its arithmetic (entry read, drain-base
    // select, elapsed time, limit compare) runs a cycle earlier on rd_idx = sw_idx + 1,
    // with now_la so it sees now(t), and is registered. In one cycle that path also
    // fed the state enable of every entry: about 20 logic levels, the worst userclk1
    // path (14+ ns of 16 ns, failing setup on some donors).
    //
    // The registered decision is exact unless the entry changed between the read and
    // the visit. ISSUED and QUARANTINED cannot be left and re-entered in one edge, so
    // requiring the same state in both cycles means the same entry, with the same
    // issue record and drain base. The one shared input that can move is t_flr: an
    // FLR in the read cycle restarts the drain of entries that drain from the FLR
    // time, so their drain is dropped (the visit in cycle t would see an elapsed
    // time of at most one tick, below every Q). Every limit is at least 90 us, far
    // above one tick, so an entry issued or quarantined at that edge cannot be due
    // in cycle t either. Decisions therefore match the single-stage sweep.
    reg  [7:0]   sw_idx;        // visit (apply) index
    reg  [7:0]   rd_idx;        // read index, sw_idx + 1
    reg  [W-1:0] t_flr;
    wire [W+5:0] rd_iss = issr[rd_idx];
    wire [1:0]   rd_st  = st[rd_idx];
    wire         rd_fl  = fl[rd_idx];
    wire [W-1:0] rd_t, rd_q;
    wire [W-1:0] rd_age_iss = now_la - rd_iss[W+4:5];
    // An entry quarantined at issue was RESERVED at an FLR, so its fl is set too: the
    // issue-time arm must come first.
    wire         rd_base_flr = !rd_iss[W+5] && rd_fl;
    wire [W-1:0] rd_tq = rd_iss[W+5] ? rd_iss[W+4:5] : rd_fl ? t_flr : tqr[rd_idx];
    wire [W-1:0] rd_age_q   = now_la - rd_tq;
    pcileech_req_cto_limits #(.CLK_PCIE_HZ(CLK_PCIE_HZ), .TICK_CYCLES(TICK_CYCLES), .W(W)) i_limits (
        .code(rd_iss[4:1]), .disable_lat(rd_iss[0]), .t_ticks(rd_t), .q_ticks(rd_q));

    reg sw_due_exp, sw_due_drn, sw_base_flr, flr_q;
    always @(posedge clk)
        if (rst) begin
            sw_due_exp <= 1'b0; sw_due_drn <= 1'b0; sw_base_flr <= 1'b0; flr_q <= 1'b0;
        end else begin
            sw_due_exp  <= (rd_st == `REQ_ST_ISSUED) && !rd_iss[0] && (rd_age_iss >= rd_t);
            sw_due_drn  <= (rd_st == `REQ_ST_QUARANTINED) && (rd_age_q >= rd_q);
            sw_base_flr <= rd_base_flr;
            flr_q       <= flr;
        end

    // Sweep decisions use registered state only, so the completion lookup and
    // progress check stay off the per-entry state path. A retire of the swept
    // entry wins, whether it arrives in this cycle or is the registered retire
    // still pending (ret_q): the state update applies it after the sweep, the
    // timeout event uses the retire-qualified form, and the count stage applies
    // the same suppression from the registered sw_retired.
    wire sw_retired = (up_valid && up_retire && (up_tag == sw_idx)) ||
                      (ret_q && (ret_tag_q == sw_idx));
    wire sw_expire_raw = sw_due_exp && (st[sw_idx] == `REQ_ST_ISSUED) && !ctl_disable &&
                         !flr;   // FLR quarantines silently
    wire sw_drain_raw  = sw_due_drn && (st[sw_idx] == `REQ_ST_QUARANTINED) &&
                         !(flr_q && sw_base_flr);
    wire sw_expire  = sw_expire_raw && !sw_retired;

    // ---- supersede: only the newest holder of a host tag can be unsuperseded ----------------
    // Every older live entry with the same host tag was marked when its successor was
    // admitted, so checking the newest recorded holder is enough. The host-tag check
    // rejects a holder that has since been retired and reused under another host tag.
    wire [7:0] sup_old = rev[adm_host_tag];
    // (Marking a FREE holder is harmless: admission clears the flag.)
    wire       sup_hit = adm_valid && (sup_old != adm_tag) && (hostc[sup_old] == adm_host_tag);
    // Same-edge admission makes the old completion ineligible for host delivery.
    assign lk_superseded = sup[lk_tag] || (sup_hit && sup_old == lk_tag);

    wire iss_q = flr || fl[iss_tag];   // issue of an entry RESERVED at an FLR quarantines

    // ---- single-writer RAMs ---------------------------------------------------------------
    always @(posedge clk) if (adm_valid) begin
        meta[adm_tag]     <= {adm_host_tag, adm_tc, adm_attr};
        hostc[adm_tag]    <= adm_host_tag;
        rem_a[adm_tag]    <= {adm_bc, adm_la};
        rev[adm_host_tag] <= adm_tag;
        ga[adm_tag]       <= gu[adm_tag];
    end
    always @(posedge clk) if (up_valid && !up_retire) begin
        rem_u[up_tag] <= {up_remaining, up_next_la};
        gu[up_tag]    <= ~ga[up_tag];
    end
    always @(posedge clk) if (iss_valid && st[iss_tag] == `REQ_ST_RESERVED)
        issr[iss_tag] <= {iss_q, now, ctl_code, ctl_disable};
    // A retired entry's quarantine time is never read: it is rewritten by the
    // next expiry before that entry can be QUARANTINED via the sweep again.
    always @(posedge clk) if (!rst && sw_expire_raw)
        tqr[sw_idx] <= now;

    // ---- control state ------------------------------------------------------------------------
    always @(posedge clk) begin
        to_valid <= 1'b0;
        if (rst) begin
            for (i = 0; i < 256; i = i + 1) begin
                st[i] <= `REQ_ST_FREE; sup[i] <= 1'b0;
                // fl needs no reset: every admission writes it.
            end
            sw_idx      <= 8'd0;
            rd_idx      <= 8'd1;
            err_bypass  <= 1'b0;
            err_release <= 1'b0;
            to_tag      <= 8'd0;
            t_flr       <= '0;
        end else begin
            sw_idx <= sw_idx + 8'd1;
            rd_idx <= rd_idx + 8'd1;

            // FLR first: the per-port updates below act on other entries, except the
            // registered retire, which is written last and wins (its completion beat
            // the FLR).
            if (flr) begin
                t_flr <= now;
                for (i = 0; i < 256; i = i + 1) begin
                    if (st[i] == `REQ_ST_ISSUED)   st[i] <= `REQ_ST_QUARANTINED;
                    if (st[i] == `REQ_ST_RESERVED || st[i] == `REQ_ST_ISSUED) fl[i] <= 1'b1;
                end
            end

            if (adm_valid) begin
                if (sup_hit) sup[sup_old] <= 1'b1;
                st[adm_tag]   <= `REQ_ST_RESERVED;
                sup[adm_tag]  <= 1'b0;
                fl[adm_tag]   <= flr;
            end

            if (iss_valid) begin
                if (st[iss_tag] == `REQ_ST_RESERVED) begin
                    st[iss_tag] <= iss_q ? `REQ_ST_QUARANTINED : `REQ_ST_ISSUED;
                end else
                    err_bypass <= 1'b1;
            end

            if (rel_valid) begin
                if (st[rel_tag] == `REQ_ST_RESERVED) st[rel_tag]  <= `REQ_ST_FREE;
                else                                 err_release <= 1'b1;
            end

            if (sw_expire_raw)
                st[sw_idx] <= `REQ_ST_QUARANTINED;
            else if (sw_drain_raw)
                st[sw_idx] <= `REQ_ST_FREE;
            to_valid <= sw_expire;
            if (sw_expire) to_tag <= sw_idx;

            // Last: the registered retire wins over the sweep and an FLR.
            if (ret_q) st[ret_tag_q] <= `REQ_ST_FREE;
        end
    end

    // ---- counts: incremental, one cycle behind the state ---------------------------------
    // Each transition adjusts the count of the state it leaves and the state it enters.
    // The ports act on distinct entries (admit: a FREE tag; issue and release: RESERVED,
    // never the same one; retire: ISSUED/QUARANTINED; a same-entry retire suppresses the
    // sweep), so their deltas add. An FLR moves every ISSUED entry that survives the
    // cycle (n_issued + d_iss: expiry is suppressed and a same-cycle issue goes straight
    // to QUARANTINED) into QUARANTINED.
    // Admission takes only the allocator's offer, which is FREE by construction
    // (free[g] above), so it leaves no counted state. Reading st[adm_tag] here put a
    // 256:1 mux behind the allocator and failed routed setup at n_quarantined.
    // n_live counts ISSUED + QUARANTINED with its own delta. An FLR only moves entries
    // between the two, so the quarantined count after an FLR is n_live + d_live.
    //
    // Count stage: the events are registered (e_*) and counted in the next cycle. The
    // retire decision comes from the completion lookup and the byte-count check in the
    // same cycle; counting it there, together with the sweep's same-entry suppression,
    // was the worst userclk1 path (lookup -> retire -> sweep -> count adder). Events are
    // taken from the completion cycle (old_up = st[up_tag]), not from ret_q. The
    // registered counts therefore describe the state one cycle earlier. Admission is the
    // only event that raises n_reserved + n_issued, so the published n_reserved adds an
    // admission still in the count stage: the gate's NP-cap check and trn_pending see
    // the current count or a higher one, never a lower one.
    wire [1:0] old_up  = st[up_tag];
    wire       iss_ok  = iss_valid && (st[iss_tag] == `REQ_ST_RESERVED);
    reg        e_adm, e_iss, e_iss_q, e_rel, e_ret, e_exp, e_drn, e_flr, e_sw_retired;
    reg  [1:0] e_old_up;
    always @(posedge clk)
        if (rst) begin
            e_adm <= 1'b0; e_iss <= 1'b0; e_iss_q <= 1'b0; e_rel <= 1'b0;
            e_ret <= 1'b0; e_exp <= 1'b0; e_drn <= 1'b0; e_flr <= 1'b0;
            e_old_up <= 2'd0; e_sw_retired <= 1'b0;
        end else begin
            e_adm    <= adm_valid;
            e_iss    <= iss_ok;
            e_iss_q  <= iss_q;
            e_rel    <= rel_valid && (st[rel_tag] == `REQ_ST_RESERVED);
            e_ret    <= up_valid && up_retire;
            e_old_up <= old_up;
            e_exp    <= sw_expire_raw;
            e_drn    <= sw_drain_raw;
            e_sw_retired <= sw_retired;
            e_flr    <= flr;
        end
    wire       e_expire = e_exp && !e_sw_retired;
    wire       e_drain  = e_drn && !e_sw_retired;
    reg  [9:0] d_res, d_iss, d_q, d_live;       // two's complement deltas
    reg  [8:0] n_res_r;                         // RESERVED, one cycle behind
    reg  [8:0] n_live;                          // n_issued + n_quarantined
    task automatic leave(input [1:0] s);
        case (s)
            `REQ_ST_RESERVED:    d_res = d_res - 10'd1;
            `REQ_ST_ISSUED:      begin d_iss = d_iss - 10'd1; d_live = d_live - 10'd1; end
            `REQ_ST_QUARANTINED: begin d_q   = d_q   - 10'd1; d_live = d_live - 10'd1; end
            default: ;
        endcase
    endtask
    always @* begin
        d_res = 10'd0; d_iss = 10'd0; d_q = 10'd0; d_live = 10'd0;
        if (e_adm) d_res = d_res + 10'd1;
        if (e_iss) begin
            d_res = d_res - 10'd1;
            d_live = d_live + 10'd1;
            if (e_iss_q) d_q   = d_q   + 10'd1;
            else         d_iss = d_iss + 10'd1;
        end
        if (e_rel) d_res = d_res - 10'd1;
        if (e_ret) leave(e_old_up);
        if (e_expire) begin d_iss = d_iss - 10'd1; d_q = d_q + 10'd1; end
        else if (e_drain) begin d_q = d_q - 10'd1; d_live = d_live - 10'd1; end
    end
    always @(posedge clk)
        if (rst) begin
            n_res_r <= 9'd0; n_issued <= 9'd0; n_quarantined <= 9'd0; n_live <= 9'd0;
        end else begin
            n_res_r       <= n_res_r       + d_res[8:0];
            n_issued      <= e_flr ? 9'd0 : n_issued + d_iss[8:0];
            n_quarantined <= e_flr ? n_live + d_live[8:0] : n_quarantined + d_q[8:0];
            n_live        <= n_live        + d_live[8:0];
        end
    assign n_reserved  = n_res_r + {8'd0, e_adm};
    assign trn_pending = (n_reserved != 9'd0) || (n_issued != 9'd0);
    // synthesis translate_off
    always @(posedge clk)
        if (!rst && adm_valid && st[adm_tag] !== `REQ_ST_FREE)
            $error("req_table: admission of non-FREE tag %0d (state %0d)", adm_tag, st[adm_tag]);
    always @(posedge clk)
        if (!rst && n_live !== n_issued + n_quarantined)
            $error("req_table: n_live %0d != n_issued %0d + n_quarantined %0d", n_live, n_issued, n_quarantined);
    // synthesis translate_on
endmodule
