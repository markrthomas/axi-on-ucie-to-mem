# Design notes

Longer-form "why it is built this way" notes that do not belong in `README.md`
(usage), `docs/PLAN.md` (design + backlog) or `docs/DOCKER.md` (container/CI).

---

## Metrics DB (`metrics/`) — schema, provenance, and the rules it enforces

`make metrics` inserts one run into the committed SQLite database `metrics/metrics.db`; `make dashboard` renders
it into the single self-contained page `metrics/dashboard.html`. Both are **opt-in and outside the gate**. Since
2026-12-03 the code is the shared **dv-swarm-kit** collector + dashboard (kit v0.6.0): schema, kinds, regression
rules and every collected metric are documented in [`metrics/README.md`](../metrics/README.md). This repo's
specifics: `metrics/metrics.json` (the `ci` flow, its per-env step-start banners for timing, the env check-count
banners), `metrics/collect_local.py` (`[COV-FUNC]` / fcov.json, `[TEST] .. passed` count, the sim-cycles gap) and
`metrics/coefficients.json` (this repo's coefficient values, carried over unchanged from the pre-kit file).

### The overriding rule

> **Measurement must never change the thing it measures.**

`make check` / `regress` / `ci` do not depend on any metrics target, never write
the database and never run synthesis. Collection is a separate step that runs
**after** a completed gate. Everything the collector needs is either an artifact
the gate already left behind, or a pass the collector runs itself (yosys,
Verilator lint) that no DV environment is timed through.

Where a number could *only* be obtained by perturbing a timed run, it is
**dropped and the reason recorded** rather than taken. There is exactly one such
case today, and the DB says so in as many words:

| metric | why it is `not_attributable` |
|--------|------------------------------|
| per-env `sim_cycles`, and the `throughput_cycles_per_s` derived from it | no DV env prints a cycle count. Adding one changes every env's stdout — and `dv/systemc/sc.log` is a **committed golden log** the SystemC env diffs, so the only way to measure it is to break the thing being measured. |

### Regression dead bands on a noisy cloud builder

Advisory regression flags compare each number with the previous run on the same
branch (never an exit code). The runs on `main` are collected on **shared Railway
cloud builders**, whose wall / core time swings run-to-run by well over 100% with
*no code change* — observed on `main`: `wall_s` 100–404 s, `core_s` 99–433 core-s
across identical-gate runs; the biggest consecutive jump was +129%. At the kit
default duration band (25%) that jitter printed ~12 spurious "regressions" on
every slightly-slower run (`wall_s`/`core_s` for the whole gate and per env,
`make ci`), burying any real one.

`metrics/coefficients.json` therefore sets `regression.time_dead_band_pct = 500`:
a compute **duration / memory** metric (units `s`, `core-s`, `MiB`) flags only on
a ≥5× blow-up — a hang or runaway build genuinely worth a look — while ordinary
cloud jitter does not. Quality numbers (coverage, Fmax, warning/error counts,
gate-equivalents/cells/flops) are unaffected: they are non-timing units and stay
on the tight `dead_band_pct` (2%).

**Known gap (kit-level, not tunable here):** `cpu_energy_wh` (Wh) and `ci_cost_usd`
(USD) are computed *strictly linearly* from the same noisy `core_s`
(`core_s/3600 × W × PUE` and `core_s/3600 × $/core-h`), but the kit's
`regressions()` treats only `s`/`core-s`/`MiB` as "timing", so these two are still
judged by the 2% band and can flag on pure builder jitter. The correct fix is in
`dv-swarm-kit` `collect.py` — treat `category == "compute"` as timing — and must be
made there and re-synced, not forked into this repo's `collect.py`.

### History and what changed in the switch

The pre-kit store (`metrics/collect.py` v1.0: `run` + four domain tables) is kept as
`metrics/legacy/aou_store_v1.db` with its coefficients (`metrics/legacy/coefficients_v1.json`), and was converted
row by row into the kit schema (`metrics/legacy/convert_axi_v1.py`): kinds, values and sources verbatim, names
mapped onto the kit's (e.g. `verilator_warnings` -> `lint_warnings`, `<proof>:<task>` -> formal `<proof>.<task>`).
Two capabilities of the old collector are not carried over: per-agent AI numbers from a swarm `stream-json`
capture (the kit's swarm records per-model usage; per-agent stays not attributable) and the build-vs-run split
of the gate log. New in the kit: tokens / cost per changed line, AI vs human lines by commit trailer, and the
same dashboard as every other repo.

## AXI boundary contracts (SCAN_ISSUES #1, #2, #4)

### Bursts longer than 16 beats get a local SLVERR, not a hang
The §6 data-credit ceiling (128 WriteData / ReadData granules, 8 per 256-bit
message) covers 16 beats, and nothing replenishes credits mid-burst: the target
returns WriteData credits only with the write response, and the initiator
returns ReadData credits only on a later request flit. A 17+-beat burst would
therefore stall forever. The initiator bridge now accepts a long AW/AR (it
cannot refuse one without hanging the master) but never queues it: once every
earlier transaction has completed (`q_empty && br_idle`, and in OOO mode no
outstanding response) it answers locally with `SLVERR` and sends no AoU
message. Accept is held while that response is owed, so per-ID ordering holds.
Waiting for idle rather than answering immediately matters: in OOO mode an
immediate SLVERR would overtake an earlier same-ID response (the `dv/ooo`
`long_phase` mutation catches exactly that). Implementing mid-burst credit
return is the alternative, left as backlog.

### Integrated ERROR recovery is reset-only
`aou_activation` supports `err_clear`, but the bridges tie it off. Wiring a
one-sided clear is unsafe: the recovering end goes DISABLED → ACTIVATE and sends
`ActivateReq` to a peer still ENABLED, which that peer treats as a protocol
error — so recovery would bounce the peer into ERROR — and any in-flight AXI
transaction is stranded with its credits. A correct recovery needs a
coordinated both-ends control plus a policy for in-flight transactions, so
the documented contract is that `ARESETn` is the only recovery; `dv/sv` section
7 tests it.

### Random regression (`dv/random`)
`tb_rr.sv` carries its own xorshift32 PRNG seeded from `+seed` rather than
`$urandom`, so the same seed gives the same stimulus on any simulator. It drives
RREADY randomly per cycle; opt-in knobs add random WSTRB (B1), outstanding reads (B2),
BREADY stalls + AW/W skew (B3) and over-long SLVERR bursts (B4), see `dv/random/README.md`. The Verilator build adds
`-Wno-fatal -Wno-lint -Wno-style`: lint is the `lint` target's job, not the sim build's.

### `axi4_sva` stability uses `===`
`sig === $past(sig)` instead of `$stable(sig)`: on 4-state simulators an
undriven field (the UVM tops leave AXI4-only fields unconnected) compares equal
to itself instead of producing an X false-fail. `dv/sva/mut/` proves every
property still fires on a real change.
