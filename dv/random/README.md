# Random regression (`dv/random`)

Opt-in, seeded, constrained-random regression of `axi_ucie_mem_top`. **Not** part of
`make check` / `regress` / `ci`. Verilator (`--binary --timing --assert`, so the bound
AXI4/flit/credit SVA fire too). Built once, then N jobs reuse the same binary with
different plusargs.

## Checker

`tb_rr.sv` uses the same scoreboard as `dv/sv/tb_axi_ucie_mem.sv`: a reference word
memory, every read beat checked for data / RRESP / RID / RLAST, every write for
BRESP / BID, plus the bound SVA. Only what that scoreboard checks is randomized:
addresses (inside a window), burst type (INCR/WRAP/FIXED) and length, data, idle gaps
(between transactions and W beats) and RREADY back-pressure. PRNG is an in-TB
xorshift32 seeded once from `+seed=N`, so a seed is bit-identical across runs.

## Contract

| command | what |
|---|---|
| `make rr-build` | build `dv/random/obj_dir/vrr` once (`VL_JOBS=2` default, see below) |
| `make rr N=<n> JOBS=<j> [SEED=<base>]` | n jobs, seeds `SEED+i`, config = `i mod 11`; writes `dv/random/runs/<UTC>/results.jsonl`; prints `rr run: <dir> seed_base=<s> jobs=<n> fail=<f>`; non-zero iff f > 0 |
| `make rr-triage RUN=<dir>` | cluster FAILs by signature: count, configs, repro |
| `make rr-replay` | rerun `corpus.json`; entries with `"fixed": true` must PASS (the gate; ~1 s) |
| `python3 dv/random/rr.py one --seed S --config C` | single-job repro, prints the log |

`results.jsonl` line: `{"job","seed","config","status":"PASS|FAIL","signature","log","repro"}`.
Signature = first `[RR-TB] ERR <kind>` (`data-mismatch`, `rid-mismatch`, `rlast-mismatch`,
`bad-rresp`, `bad-bresp`, `bid-mismatch`, `timeout`), else the first Verilator
assertion/`%Error` line with numbers normalised, else `exit-<rc>`.
`runs/` and `obj_dir/` are git-ignored.

## Knobs (configs, in `rr.py` `CONFIGS`)

Plusargs: `+xfers +maxlen(0..15) +gap +bp(RREADY stall %) +win(words) +burst(bit0 INCR, bit1 WRAP, bit2 FIXED)`.
Configs: `default`, `tight` (no gaps/stalls), `bp_heavy` (75% stall), `hot` (64-word
window, heavy aliasing), `single` (single beats), `wrap_fix`. Env `RR_JOB_TIMEOUT` (s, default 300).

## Memory note

`dv/random/Makefile` builds with `VL_JOBS=2` (Verilator `-j`), matching the image
default: cloud builders see many cores but little RAM and parallel `cc1plus` OOMs. If a
build is OOM-killed, re-run `make rr-build VL_JOBS=1`. Raise it on a big dev box.

## Teeth (checked at bootstrap)

Mutation `rdata_q <= m_rdata ^ 1` in `rtl/aou_axi_target_bridge.sv`: `make rr N=20` ->
`fail=20`, one cluster `data-mismatch`. Restored: `fail=0`.

B1/B2 knobs are opt-in (`+strb`, `+outst`, `+hold` default 0): the first six configs
are bit-identical to before (default s7 = 102 writes / 783 beats / t=79030; hot s9 =
164 / 611 / t=71560, before and after). New configs are appended (`strb`, `outst`,
`outst_strb`), so config = `i mod 9`. Teeth: `axi_lite_mem` `if (wstrb_q[b])` -> `if (1'b1)`
gives `data-mismatch` (strb configs only); dropping `!q_full` from `s_arready` in
`aou_axi_initiator_bridge.sv` gives `rid-mismatch` / `rlast-mismatch` (outst configs only,
8/36 jobs). Both restored; clean 0 fails.

## Stimulus backlog

- B1 DONE random WSTRB: `+strb=PCT`; `axi_lite_mem` does byte-strobed writes and the bridges carry WSTRB end to end, so the TB reference memory updates per byte lane (strobe 0..F incl. 0). Configs `strb`, `outst_strb`.
- B2 DONE multiple outstanding reads with RREADY held low: `+outst=K` (2..K back-to-back ARs, random IDs, in-order check), `+hold=N` (RREADY low 0..N cycles). Configs `outst`, `outst_strb`.
- B3 DONE random BREADY back-pressure and early/late W relative to AW: `+bready=PCT` (BREADY low PCT% per cycle while B owed), `+wskew=N` (AW first / W first with AW delayed 1..N / W late 1..N, AW and W as parallel threads). Config `bready`.
- B4 DONE over-long bursts (SLVERR contract, SCAN_ISSUES #1): `+long=PCT` turns PCT% of transactions into 17..256-beat INCR bursts; checker expects SLVERR on every R beat / the B (RID/BID/RLAST still checked) and the reference memory untouched by a long write. Config `longburst`. No RTL conflict found: the contract holds on seeds 5000.. and 9000.. (no open DUT finding).

B3/B4 are opt-in (`+bready`, `+wskew`, `+long` default 0; the new `wburst2` is used only when one is on, and no extra PRNG draw happens otherwise): configs 1-9 are bit-identical (default s7 = 102 / 783 / t=79030, hot s9 = 164 / 611 / t=71560, unchanged). Configs appended (`bready`, `longburst`) so config = `i mod 11`. Teeth (each restored, clean afterwards): initiator `S_B: if (s_bready)` -> `S_B:` fires the bound `a_b_hold` SVA in `bready`/`longburst` only (6/33 jobs); `s_rresp = e_r ? 2'b00` gives `bad-rresp` in `longburst` only (3/33); `aw_long` threshold `+100` (long write enters the AoU path) gives `timeout` in `longburst` only (3/33). `wskew` has no skew-specific mutation yet: a `s_wready | s_wvalid` mutation fails all configs (33/33), so it proves the checker, not the skew.
- B5 ERROR-recovery / reset mid-traffic (reference memory reset semantics)
- B6 `OOO_EN=1` and `NUM_RP=2` builds with different-ID overtake (reuse `dv/ooo`, `dv/mrp` checkers)
- B7 mixed read/write ID collisions, wider AXI_DATA_W
