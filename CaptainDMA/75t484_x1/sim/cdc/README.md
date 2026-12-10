# CDC findings: CaptainDMA 75T

The CaptainDMA 75T (`xc7a75tfgg484-2`) builds the CaptainDMA 100T design. The
two parts are the same die in the same FGG484 package with the same pinout.
`../../check_100t_sync.py` fails when the 75T sources, IP, hooks or this
checker drift from `CaptainDMA/100t484-1`. The only differences are module and
file names and the part.

The disposition is therefore the 100T's:
[`CaptainDMA/100t484-1/sim/cdc/README.md`](../../../100t484-1/sim/cdc/README.md).
`check_cdc.tcl` here is the 100T checker with its first comment line renamed.
It pins the same structure:

- 13 CDC-11 pairs in groups A/B/C of 2/7/4;
- CDC-15 only inside the four distributed-RAM FIFOs, one per `dout[N]` bit;
- Info CDC-3 = 43 and CDC-9 = 7;
- FIFO Generator's three CDC-1 waivers, and no others;
- no `no_clock` or `unconstrained_internal_endpoints` in `check_timing`.

```
vivado -mode batch -source sim/cdc/check_cdc.tcl -tclargs <routed.dcp> [report_dir]
```

## 75T results

Vivado 2026.1, a full generator build of one donor capture at Gen1:

- Routed timing passes (WNS +0.441 ns, WHS +0.035 ns). Utilization: 48% of
  LUTs, 13% of registers, 91 of 105 BRAM tiles.
- The CDC structure matches the 100T's exactly: the same 13 CDC-11 pairs,
  waivers, Info counts and `check_timing` results.
- Placement replicated two output registers of the shadow
  `i_fifo_49_49_clk2` (`dout[17]`, `dout[20]`). `report_cdc` still reports 49
  CDC-15 findings, one per data bit. The checker counts `dout[N]` ports only, so
  the replicas' `_repN_M_alias` pins do not count as extra bits. Both checkers
  were fixed for this. Before the fix, the replicas failed the check with "49
  findings, 51 connected dout bits". With the fix, the build passes.

## Not covered

- No bitstream and no hardware run on a 75T board.

