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
RREADY randomly per cycle but keeps BREADY high and WSTRB all-ones (the reference
memory models full-word writes only; see backlog B1/B3). The Verilator build adds
`-Wno-fatal -Wno-lint -Wno-style`: lint is the `lint` target's job, not the sim build's.

### `axi4_sva` stability uses `===`
`sig === $past(sig)` instead of `$stable(sig)`: on 4-state simulators an
undriven field (the UVM tops leave AXI4-only fields unconnected) compares equal
to itself instead of producing an X false-fail. `dv/sva/mut/` proves every
property still fires on a real change.
