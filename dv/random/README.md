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
| `make rr N=<n> JOBS=<j> [SEED=<base>]` | n jobs, seeds `SEED+i`, config = `i mod 13`; writes `dv/random/runs/<UTC>/results.jsonl`; prints `rr run: <dir> seed_base=<s> jobs=<n> fail=<f>`; non-zero iff f > 0 |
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
Opt-in B3/B4: `+bready=PCT` (BREADY stall %), `+wskew=N` (AW/W start skew), `+long=PCT` (over-long SLVERR bursts).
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

## B3/B4 notes

Knobs `+bready=PCT +wskew=N +long=PCT` are opt-in and guarded so the PRNG stream is untouched
at 0: the first nine configs are bit-identical (seed 7: default 102 writes / 783 beats /
t=79030, strb 160 / 1200 / 112090, outst_strb 111 / 826 / 96890, before and after). New
configs are appended (`bready`, `wskew`, `long`, `long_skew`), config = `i mod 13`. New
signatures: `b-hang`, `long-hang`, `long-bad-rresp`.
Teeth (mutate `rtl/aou_axi_initiator_bridge.sv`, `make rr N=26 SEED=5000`, restored; `N=52` clean):
- `S_B: if (s_bready)` -> `S_B:` (B dropped without handshake): `a_b_hold` SVA, only the four
  new configs fail (8/26); older configs cannot see it (BREADY always 1).
- `i_wready` also true in `S_IDLE` (early W swallowed): `b-hang`, only `wskew`/`long_skew` (4/26).
- local `s_bresp` OKAY instead of SLVERR: `bad-bresp`, only `long`/`long_skew` (4/26); local
  `s_rlast` off by one: also long configs only (4/26).

## Stimulus backlog

- B1 DONE random WSTRB: `+strb=PCT`; `axi_lite_mem` does byte-strobed writes and the bridges carry WSTRB end to end, so the TB reference memory updates per byte lane (strobe 0..F incl. 0). Configs `strb`, `outst_strb`.
- B2 DONE multiple outstanding reads with RREADY held low: `+outst=K` (2..K back-to-back ARs, random IDs, in-order check), `+hold=N` (RREADY low 0..N cycles). Configs `outst`, `outst_strb`.
- B3 DONE random BREADY back-pressure and early/late W: `+bready=PCT` (BREADY low PCT% of cycles while B is awaited; first sample after BREADY is driven, so a same-cycle local B is not missed), `+wskew=N` (AW and the W stream start after independent random delays 0..N, so W can lead AW or trail it). Configs `bready`, `wskew`.
- B4 DONE over-long bursts, contract per SCAN_ISSUES #1 / `docs/NOTES.md` ("Bursts longer than 16 beats get a local SLVERR"): `+long=PCT` mixes in 17..64 or 256-beat INCR reads/writes; every R beat / the B must be SLVERR with right RID/BID, RLAST on beat len+1, W fully consumed, no hang (20000-cycle bound -> `long-hang` / `b-hang`), memory untouched (later reads check `ref_mem`). The DUT meets the contract, so no design blocker and no `fixed:false` corpus entry. Configs `long`, `long_skew` (long + wskew + bready + outst).
- B5 ERROR-recovery / reset mid-traffic (reference memory reset semantics)
- B6 `OOO_EN=1` and `NUM_RP=2` builds with different-ID overtake (reuse `dv/ooo`, `dv/mrp` checkers)
- B7 mixed read/write ID collisions, wider AXI_DATA_W
