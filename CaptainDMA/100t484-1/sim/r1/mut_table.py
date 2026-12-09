#!/usr/bin/env python3
"""Check tag-lifecycle faults in pcileech_req_table using temporary RTL copies
and the real tb_req_table bench (R4: no unsafe tag reuse after a timeout); a
mutant may name another bench (tb_req_table_equiv, lockstep with the reference).

Every mutant here would let a tag be handed out again while a completion for
its previous use can still arrive (or would keep a tag out of use for ever).
A mutant is killed only by an R1_TB_FAIL from a bench that compiled and ran.

Excluded: the table's response to an admission of a tag that is not FREE.
The allocator never offers one (tb_req_tagalloc_spec proves it against the
registered spec); the table bench does not drive that illegal input.
"""
import tempfile
from pathlib import Path

import run_r1

MUTANTS = [
    # timeout frees the tag at once: a late completion would match its next use
    ("timeout frees", "            if (sw_expire_raw)\n                st[sw_idx] <= `REQ_ST_QUARANTINED;",
     "            if (sw_expire_raw)\n                st[sw_idx] <= `REQ_ST_FREE;"),
    # quarantined entries offered to the allocator
    ("quarantined counted free", "assign free[g] = (st[g] == `REQ_ST_FREE);",
     "assign free[g] = (st[g] == `REQ_ST_FREE) || (st[g] == `REQ_ST_QUARANTINED);"),
    # drain after half the window
    ("drain at Q/2", "(rd_age_q >= rd_q);", "(rd_age_q >= (rd_q >> 1));"),
    # drain measured from issue instead of the quarantine time
    ("drain from issue time", "wire [W-1:0] rd_age_q   = now_la - rd_tq;",
     "wire [W-1:0] rd_age_q   = now_la - rd_iss[W+4:5];"),
    # quarantine never drains: tags are lost until a link reset
    ("no drain", "(rd_age_q >= rd_q);", "1'b0;"),
    # FLR leaves issued requests live (no quarantine)
    ("FLR keeps ISSUED", "if (st[i] == `REQ_ST_ISSUED)   st[i] <= `REQ_ST_QUARANTINED;",
     "if (1'b0)   st[i] <= `REQ_ST_QUARANTINED;"),
    # an entry RESERVED at an FLR becomes ISSUED instead of QUARANTINED on issue
    ("FLR-reserved issue goes live", "wire iss_q = flr || fl[iss_tag];", "wire iss_q = flr;"),
    # FLR quarantine drains from the issue time instead of the FLR time
    ("FLR drain from issue", "rd_fl ? t_flr : tqr[rd_idx];", "tqr[rd_idx];"),
    # expiry before the timeout window
    ("expire at T/2", "(rd_age_iss >= rd_t);", "(rd_age_iss >= (rd_t >> 1));"),
    # registered retire (one edge late): a pending retire still reads live at the lookup
    ("pending retire not forwarded", "(ret_q && ret_tag_q == lk_tag) ? `REQ_ST_FREE : st[lk_tag];",
     "st[lk_tag];"),
    # the sweep times out or drains an entry whose retire is still pending
    # (spurious timeout event, double count); the lockstep bench observes it
    ("sweep ignores pending retire", "                      (ret_q && (ret_tag_q == sw_idx));",
     "                      1'b0;", "tb_req_table_equiv"),
    # two-stage sweep: the read stage must see the visit cycle's time
    ("read stage uses stale time", "wire [W-1:0] rd_age_iss = now_la - rd_iss[W+4:5];",
     "wire [W-1:0] rd_age_iss = now - rd_iss[W+4:5];", "tb_req_table_equiv"),
    # two-stage sweep: a decision read for one entry is applied to the next
    ("read stage on the visit index", "    wire [W+5:0] rd_iss = issr[rd_idx];",
     "    wire [W+5:0] rd_iss = issr[sw_idx];", "tb_req_table_equiv"),
    # two-stage sweep: expire applied although the entry left ISSUED since the read
    ("expire skips same-state check", "sw_due_exp && (st[sw_idx] == `REQ_ST_ISSUED) && !ctl_disable",
     "sw_due_exp && !ctl_disable", "tb_req_table_equiv"),
    # two-stage sweep: drain applied although the entry left QUARANTINED since the read
    ("drain skips same-state check", "sw_due_drn && (st[sw_idx] == `REQ_ST_QUARANTINED) &&",
     "sw_due_drn &&", "tb_req_table_equiv"),
    # two-stage sweep: an FLR in the read cycle restarts FLR-based drains
    ("FLR in read cycle ignored", "!(flr_q && sw_base_flr);", "1'b1;", "tb_req_table_equiv"),
]


def main() -> int:
    bench = "tb_req_table"
    rtl = run_r1.BENCHES[bench]
    original = (run_r1.SRC / rtl[0]).read_text()
    others = {name: (run_r1.SRC / name).read_text() for name in rtl[1:]}
    with tempfile.TemporaryDirectory(prefix="r1-table-mut-") as scratch:
        scratch_dir = Path(scratch)
        headers = list(run_r1.SRC.glob("*.svh"))
        run_r1.SRC = scratch_dir
        for name, text in others.items():
            (scratch_dir / name).write_text(text)
        for header in headers:
            (scratch_dir / header.name).write_text(header.read_text())
        source = scratch_dir / rtl[0]
        source.write_text(original)
        passed, log = run_r1.run_bench(bench, rtl, scratch_dir)
        if not passed:
            raise RuntimeError("table positive control failed\n" + log)
        for label, before, after, *alt in MUTANTS:
            if original.count(before) != 1:
                raise RuntimeError("stale or ambiguous mutation anchor " + label)
            source.write_text(original.replace(before, after))
            mbench = alt[0] if alt else bench
            passed, log = run_r1.run_bench(mbench, run_r1.BENCHES[mbench], scratch_dir)
            if passed or "R1_TB_FAIL" not in log:
                raise RuntimeError("mutation survived or failed to compile " + label + "\n" + log[-3000:])
            first = next((l for l in log.splitlines() if "FAIL" in l and "R1_TB_FAIL" not in l), "R1_TB_FAIL")
            print(f"KILLED {label} ({first.strip()[:100]})", flush=True)
    print(f"R1_TABLE_MUTATIONS killed={len(MUTANTS)} total={len(MUTANTS)}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
