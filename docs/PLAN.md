# AXI-over-UCIe → AXI memory: RTL + 5 DV environments

> **How to read this file.** "Context" and "Confirmed scope" below are the
> *original* project brief, kept as history (its single-beat AXI4-Lite scope was
> superseded by the F-phase work). **"Architecture" onward describes the design
> as it is in the repo today**, and the F-sections + backlog are the live
> design/backlog authority. The gate itself is defined by the root `Makefile`
> (`check` / `regress` / `ci`); every gate description here mirrors it.

## Context (original brief — historical)

`~/proj/axi-on-ucie-to-mem` is an empty scaffold (`rtl/ dv/ src/ docs/`, empty
`Makefile`, `START_NOTES`). The brief (`START_NOTES`): build an **AXI-over-UCIe
(AoU)** design that reaches a **basic memory**, modeled on the sibling repo
`../uvm_review`, and verify it in **five DV environments** (cocotb + PyUVM,
Icarus, Verilator, SystemC, SystemVerilog UVM), cross-checking design and TBs.
Digital-only host, no commercial simulator (UVM is license-gated and must degrade
gracefully, exactly as `../uvm_review` does). Push to `github.com/markrthomas`
(private repo).

Specs in `docs/`: **AXI over UCIe Protocol Specification v0.8** (AoU, the
transport/message protocol) and the **Open Chiplet Atlas (OCA) System
Architecture Specification v0.8** (the umbrella system spec).

This repo is a sibling of `../uvm_review`, whose layout, Makefile gate targets,
graceful-degradation style, and thorough README are the template to mirror.

### Memory-interface decision (user asked to move off APB)
The user asked to swap the memory interface from APB to "any I/F that would work
well with UCIe." Findings from the specs:
- **OCMI** (mentioned in OCA Ch. 6) is the *Open Chiplet **Management** Interface*
  — a software/SiP-management interface, **not** a memory interface. N/A.
- OCA §5.2 fixes the D2D **bus protocols** to **AXI over UCIe** (`NCOH_PRO`,
  non-/IO-coherent) and **CHI-C2C** (`COH_PRO`, coherent). AXI *is* the
  non-coherent parallel interface carried over UCIe; the AoU profile pins AXI ID
  width = 10 and `QOS_WIDTH` = 2 (REQ-PFAU-15/16). APB is a low-speed peripheral
  bus not intended for a D2D link.

**Decision:** drop APB entirely. The far-side target becomes a **native AXI4-Lite
SRAM memory** — consistent with the AXI4-Lite front door and with AoU carrying
AXI. (CHI-C2C is the coherent alternative but far heavier; out of scope.)

### Confirmed scope (from user — original; see UPDATE notes)
- **AoU fidelity:** real Basic-Profile message *formats* (§5) + real **flit
  packing** (250 B PLP = 10 B protocol header with FDId + MsgStart[47:0] granule
  bitmap + 240 B / 48 granules of payload), over a ready/valid 256 B streaming
  link. **RP0 only** — an explicit later phase.
  (UPDATE: §6 per-message-type credit flow control on RP0 has since been
  implemented — see the credit helpers in `aou_pkg` and the two bridges. The
  full §8 activation FSM — bring-up (+ §6.4.2 `CrdtGrant` / §6.4.3 reset credit
  exchange), teardown, re-activation, and `ERROR` recovery — is implemented too;
  see `aou_activation.sv` and the `dv/act` unit test.  Both §8.3.2 deactivate
  quiescing options are now modelled: Option 1 (SW pre-quiesces) and Option 2
  (hardware-managed — `deact_trig` mid-transaction is latched, `quiescing` gates
  new requests, teardown withheld until `data_idle`).)
- **AXI flavor:** originally **AXI4-Lite, 32-bit** (single-beat, AWLEN/ARLEN=0)
  at both ends.  (UPDATE: the front door is now an **AXI4 subset** — IDs,
  INCR/WRAP/FIXED bursts of 1–16 beats, `WLAST`/`RLAST`, longer bursts answered
  with `SLVERR` — see README "AXI4 subset profile".  Only the far-side memory
  target, `axi_lite_mem`, is still single-beat AXI-Lite style.)
- **GitHub:** create **private** repo `markrthomas/axi-on-ucie-to-mem` now, push
  early + at milestones.
- **This plan** (`docs/PLAN.md`) is committed into the repo as the first commit
  once approved.

## Architecture

Two chiplets joined by a modeled UCIe streaming (FDI-like) link. DUT top =
`axi_ucie_mem_top`:

```
TB AXI4-subset master (IDs, bursts <= 16 beats)
      │  AW/W/B/AR/R (32-bit data)
      ▼
┌──────────────────────────────┐     256B flit + vld/rdy      ┌──────────────────────────────┐
│ Chiplet A: initiator bridge  │ ══ A→B link ═══════════════▶ │ Chiplet B: target bridge     │
│  AXI4 SUB → AoU msgs,        │                              │  msg @ granule 0 → burst     │
│  ONE message per flit:       │ ◀═══════════════ B→A link ══ │  expanded to single-beat     │
│  WriteReq, WriteData256/beat,│                              │  accesses → axi_lite_mem     │
│  ReadReq; ReadData256 → R,   │                              │  R/B → ReadData256/WriteResp │
│  WriteResp → B; >16 beats →  │                              │  (one message per flit)      │
│  local SLVERR, no AoU msg    │                              │                              │
└──────────────────────────────┘                              └──────────────────────────────┘
```

Message granules (Basic Profile, §5.8): WriteReq 3, ReadReq 3, WriteData256 8,
ReadData256 8, WriteResp 1.  The datapath places **exactly one message per flit,
at payload granule 0** (`MsgStart` bit 0); multi-message flits and `MsgStart`
bitmap walking are **not** implemented in the bridges (the `aou_pkg` helpers
can place a message at any granule, and that layout is conformance-tested by
`dv/pack`, but no end-to-end test exercises it).  §6 credits: 128 WriteData /
ReadData granules = 16 data beats, which is the AXI burst-length limit.

### RTL files (`rtl/`)
- **`aou_pkg.sv`** — params + `MSGTYPE`/`MISCOP` enums, field widths & granule
  counts, byte-exact §5.8 message builders/getters (incl. 512b/1024b data) and
  the §4.3 protocol-header / flit helpers (`flit_assemble`, `payload_put`,
  `payload_get`, `msgstart_g`, credit helpers).  There is no separate flit
  pack/unpack module; each bridge builds and decodes its flits with these
  functions.
- **`ucie_stream_link.sv`** — one-directional 256 B flit pipe, valid/ready.
  **Not** a UCIe PHY/D2D — the FDI boundary is the modeled interface.
- **`aou_activation.sv`** — §8 interface state machine (bring-up with
  CrdtGrant, SW/peer deactivate incl. Option-2 quiescing, re-activation, ERROR
  + `err_clear` recovery).  In the integrated DUT both bridges tie `deact_trig`
  and `err_clear` off, so full-chain ERROR recovery requires `ARESETn`.
- **`aou_axi_initiator_bridge.sv`** — chiplet A: AXI4-subset **subordinate**;
  REQ_QD request queue (multiple outstanding), §6 credit counters, 16-beat
  burst limit with local SLVERR, in-order (`OOO_EN=0`) or reorder-buffer
  (`OOO_EN=1`) response path.
- **`aou_axi_target_bridge.sv`** — chiplet B: decodes one message per flit,
  expands bursts into single-beat memory accesses, returns
  ReadData256/WriteResp.
- **`aou_reorder.sv`** / **`aou_ooo_resp_src.sv`** — per-ID reorder buffer and
  the target-side out-of-order response source (`OOO_EN=1`).
- **`aou_rp_mux.sv`** — resource-plane arbiter / `FDId` router + per-plane RX
  queue (`NUM_RP>1`).
- **`axi_lite_mem.sv`** — the memory target: single-beat AXI-Lite-style 32-bit
  SRAM (word-addressed, zero-wait, `RRESP/BRESP=OKAY`).
- **`axi_ucie_mem_top.sv`** — wires the chain; flat AXI4-subset ports (no SV
  interface on the boundary, for cocotb/Verilator/SystemC portability).

## DV environments (the five in the brief) — `dv/`

Golden reference = the cocotb/PyUVM env (fully runnable here); all others
cross-check the same DUT and the same reference-memory scoreboard.

1. **cocotb + PyUVM** (`dv/cocotb/`) — AXI4-subset master BFM, driver/monitor/agent/
   scoreboard/env, sequences (write-read, constrained-random, walking edge
   cases), `@cocotb.test` entries. Mirrors `../uvm_review/tb/` structure. One sim
   per test (fresh memory), pass/fail gated on `results.xml`. Runs on Icarus.
   Carries the repo's **functional** coverage model (`dv/cocotb/axi_coverage.py`)
   — a stdlib-only covergroup helper sampled by a `uvm_subscriber` off the
   monitor's analysis port, merged across the per-test sims of one `make test`
   run, printed as a `[COV-FUNC]` table and gated on `FCOV_MIN` (default 100%).
   So the repo now has **both** coverage flavours: Verilator *line* coverage
   (`make coverage`, `COV_MIN`) and PyUVM *functional* coverage (`make test`,
   `FCOV_MIN`).
2. **Icarus SV** (`dv/sv/`) — a self-checking **SystemVerilog** directed TB (AXI
   master tasks + reference-memory checker) runnable under `iverilog`+`vvp`,
   independent of cocotb.
3. **Verilator** (`dv/sv/` + `sim/`) — the same portable SV TB run under
   Verilator, **plus** a C++ *line*-coverage harness (`sim/sim_main.cpp`, modeled
   on `../uvm_review/sim/`) → `sim/coverage.info` (lcov) with a `COV_MIN` floor.
   (Functional coverage lives in the PyUVM env — see 1 above.)
4. **SystemC** (`dv/systemc/`) — `verilator --sc` generates a SystemC model of
   the DUT; a hand-written `sc_main` testbench drives AXI + scoreboards
   reads. (Verilator-SystemC is the pragmatic OSS path; SystemC headers confirmed
   at `/usr/include/systemc.h`.)
5. **SystemVerilog UVM** (`uvm/`) — full UVM TB mirroring the PyUVM one
   component-for-component, **license-gated**: auto-detects VCS/Xcelium/Questa,
   prints skip + exits 0 when absent. Ships multi-file + single-file
   (`axi_ucie_tb_single.sv`) variants for EDA Playground, per `../uvm_review`.

**Shared assertions** (`dv/sva/`): `axi4_sva` AXI4-subset protocol checker on the
front door (VALID-hold + every stalled payload field stable, mutation-tested by
`dv/sva/mut/` / `make sva-mut`), AoU flit well-formedness (`aou_flit_sva`) and §6
credit bounds (`aou_credit_sva`),
`bind`-ed onto the DUT in the SV/UVM flows (Icarus/cocotb SVA is too weak to
carry the rich ones — same caveat `../uvm_review` documents).

**Formal** (`formal/`) — originally an optional stretch; now a gating tier of
four SymbiYosys proofs run by `make regress`/`make ci` (see F4).

## Build/CI
- **Root `Makefile`** mirroring `../uvm_review/Makefile` gate targets: `help`,
  `lint` (iverilog -Wall + Verilator lint), `test`/`test-*` (cocotb), `sv`
  (Icarus SV TB), `vlt` (Verilator SV TB), `pack`, `act`, `reorder`, `ooo`,
  `mrp`, `sva-mut`, `systemc`, `uvm`, `coverage`, `formal`, `check`, `regress`,
  `ci`, `clean`, `waves`/`wave`.  `check` = lint + eda-check + cocotb + sv + vlt
  + pack + act + reorder + ooo + mrp + sva-mut + systemc; `regress` = `check` +
  coverage + formal; `ci` = `regress`. Each degrades gracefully if
  its tool is absent.
- **Waveform debugging (dev-only) — DONE (SWARM_PLAN feature 2 of 3).** The single
  `dv/wave.gtkw` became `dv/waves/`, **one curated GTKWave layout per debug
  target** — `default` (generic cocotb fallback), `write_read`, `burst`,
  `multi_outstanding`, `sv`, `ooo`, `mrp`, `act` — sharing one group scheme
  (Clock/Reset → AXI front door → AoU bridge → UCIe flit link → §6 credits →
  memory) with `@800200`/`@1000200` group markers and `+{human alias}` names.
  `make wave [TEST=<name>]` picks `dv/waves/<key>.gtkw` (key = test name minus
  `_test`) and falls back to `default.gtkw`; `wave-sv|-ooo|-mrp|-act` and
  `waves-sv|-ooo|-mrp|-act|-all` extend the flow to the SV envs, which dump via
  `dv/common/aou_wave_dump.svh` under `-DAOU_WAVES` — a define only those targets
  pass, so the gate elaborates no dump logic and stays byte-identical.
  `make wave-check` is the drift-guard: it resolves every `.gtkw` net path against
  that target's real dump hierarchy (GTKWave's `fst2vcd`) and fails naming the
  orphan. It is **dev/opt-in and deliberately NOT in `check`/`regress`/`ci`**, so
  the gate stays wave-free and GTKWave-independent. It immediately caught real
  rot: 23 of the old `dv/wave.gtkw`'s 42 net paths had died when the single-plane
  chain moved under the `g_rp1` generate wrapper.
- **Metrics DB + dashboard (opt-in, off the gate path) — DONE (SWARM_PLAN
  feature 3 of 3).** `make metrics` collects one row per run into the committed
  SQLite `metrics/metrics.db` — design (per-module gate/flop/LOC counts from an
  out-of-gate yosys generic synth, Verilator warning count, an Fmax estimate),
  verification (line + functional coverage, the property inventory, per-env check
  counts, per-proof `sby` status/depth/solve time), compute (`/usr/bin/time -v`
  wall/core-seconds/peak RSS, per-step split, estimated cost + CPU energy) and
  AI/swarm (per-model **and** per-agent and per-(agent × model) tokens, turns,
  tool-error rate, modeled cost + energy). `make dashboard` renders it into the
  **single self-contained** `metrics/dashboard.html` (inlined CSS/JS/data,
  hand-rolled inline-SVG trend charts, regression flags) — the generator refuses
  to emit a page with any external asset reference, and that guard is
  mutation-tested.
  Two rules are structural, not stylistic: every value carries
  `kind ∈ {measured, estimated, not_attributable}` under a schema `CHECK`, so a
  modeled energy figure can never masquerade as a measurement; and a number the
  tooling cannot attribute is stored as a **NULL with its reason** rather than
  invented (per-agent tokens where the sidechain exposes no `usage`, per-model
  wall time, and per-env sim cycles — the last dropped because printing a cycle
  count would change every env's stdout and break the committed
  `dv/systemc/sc.log` golden diff, i.e. perturb the thing being measured).
  Nothing is on the gate path: `check`/`regress`/`ci` gained no dependency, and
  collection runs afterwards (CI post-gate step, `AOU_POST_METRICS=1` in the
  container, `make metrics-capture && make metrics` locally). Schema and
  coefficient provenance: [`docs/NOTES.md`](NOTES.md).
  **Moved to the shared dv-swarm-kit collector + dashboard (2026-12-03, kit v0.6.0)** so every RTL/DV repo
  has the same metrics and look: history converted row by row (`metrics/legacy/`), coefficients carried over,
  the gate now measured as the `ci` flow (rusage + per-env step timestamps) instead of `metrics-capture`;
  per-agent AI rows (from a swarm stream-json) not carried over, tokens / cost per changed line added.
- **`.github/workflows/ci.yml`** — GitHub Actions running `make ci`.
- **`README.md`** — mirror `../uvm_review/README.md` depth: architecture +
  mermaid diagrams, a spec→RTL field-mapping table, per-env run instructions, a
  step-by-step tutorial, and the EDA-Playground/UVM section.

## Execution phases
0. **Commit `docs/PLAN.md`** (this plan) as the first commit. Scaffold + `aou_pkg`
   + `axi_lite_mem` + top with a pass-through link; **create private GitHub repo,
   push initial commit.**
1. Real message pack/unpack + flit PLP (header/MsgStart); cocotb write-read /
   random / walking green end-to-end. Push.
2. Icarus SV TB + Verilator SV TB + SVA + Verilator coverage harness. Push.
3. SystemC (`verilator --sc`) env. Push.
4. UVM mirror (license-gated) + single-file variant. Push.
5. README + CI polish; final push. (Formal is now a landed, gating tier — see F4.)

Resource planes and multi-message QoS are explicitly **out of scope for this
pass** (documented as future phases in the README).  (UPDATE: §6 credit flow
control, byte-exact §4.3/§5.8 packing, the full §8 activation FSM — bring-up
(§6.4.2 `CrdtGrant` / §6.4.3 reset credit exchange), teardown, re-activation, and
`ERROR` recovery — **AXI4 INCR/WRAP/FIXED bursts** (`AxLEN`/`AxSIZE`/burst type
in FLEX[1:0], per-beat target expansion, `{B,R}ID` echo), and
**multiple-outstanding transactions with in-order completion** (initiator request
queue), **Deactivate quiescing Option 2** (§8.3.2 hardware-managed), **wide data
(512/1024b)**, the **out-of-order-by-ID reorder block** *and its opt-in
full-datapath integration* (`OOO_EN`), **multiple resource planes** *and their
opt-in full-datapath integration* (`NUM_RP`: per-plane credit banks, a
round-robin plane arbiter and `FDId` routing), and a **formal-verification tier**
(yosys-slang; flit + credit proofs, activation in progress) have all since been
implemented.)

## Remaining follow-ons (actionable backlog)

Each item below is self-contained and ordered by rough priority / value. For
each: **Spec** = driving spec sections, **Touch** = files to change, **Approach**
= a starting sketch, **Verify** = how to prove it. The baseline these
items were written against was RP0-only, 32-bit, with the full §8 activation FSM
(bring-up + teardown + ERROR) in `aou_activation`,
**AXI4 INCR/WRAP/FIXED bursts**, and **multiple-outstanding transactions with
in-order completion** (initiator request queue) already in place.

### F0 — Scan follow-ups (docs/SCAN_ISSUES.md, 2026-08-25) — DONE / partly open
- **Long bursts (#1) — DONE.** `AxLEN+1 > 16` would exhaust the §6 data
  credits mid-burst and deadlock (no mid-burst replenishment).  The initiator
  now accepts such a burst but never queues it: once every earlier transaction
  has completed it answers locally with `SLVERR` (write: sink all W beats, one
  B; read: `AxLEN+1` R beats, `RLAST` on the last) and emits no AoU message;
  AW/AR accept is held while that response is owed, preserving per-ID order.
  In-range bursts are cycle-identical.  Verified by `dv/sv` section 6 (17- and
  256-beat W/R, memory untouched, link still usable; 275 checks) and `dv/ooo`
  `long_phase` (same-ID 16-beat then 17-beat read must not be overtaken);
  mutation: original RTL times out, dropping the idle-wait lets the SLVERR
  overtake.  **Open:** completing long bursts (mid-burst credit replenishment).
- **Integrated ERROR recovery (#2) — reset-only, documented.**  Both bridges tie
  `err_clear`/`deact_trig` off.  A one-sided `err_clear` is not a safe fix (the
  recovering end re-sends `ActivateReq` to a still-`ENABLED` peer, driving it
  into `ERROR`, and in-flight transactions are stranded), so the contract is:
  an `ERROR` in the integrated DUT is sticky until `ARESETn`.  Verified by
  `dv/sv` section 7 (inject an inconsistent `ActivateReq` → `ERROR`, AXI write
  stalls, reset → traffic OK).  **Open:** a both-ends recovery/deactivate
  control routed through `axi_ucie_mem_top`.
- **AXI SVA coverage (#4) — DONE.** `axi_lite_sva` replaced by `axi4_sva`
  (every stalled payload field on AW/W/B/AR/R, bound on the full AXI4-subset
  port list incl. IDs and burst controls); `dv/sva/mut/` + `make sva-mut` kills
  26 mutants (each field, each VALID drop), in `check`.

### F1 — Multiple resource planes (RP0..RP3) — DONE (2 planes proven, generalises to 4)
- **Spec:** §3 (resource planes / FDId routing), §4.3 (FDId header field), §6
  (per-plane credits), Table 16 (`MsgCredit` RP subfield `[15:14]`), §8.3.4
  Table 25 (per-RP Profile fields in `ActivateReq`), Table 18 (per-RP
  `CrdtGrant` slots).
- **DONE — opt-in `NUM_RP` (default 1), `NUM_RP=1` byte-identical:**
  - **Plane id end-to-end.** `aou_pkg` gained per-plane `CrdtGrant` (Table 18)
    and `ActivateReq` (Table 25) slot builders/getters — `mk_crdtgrant_rp`,
    `mk_activate_req_rp`, `cg_{wreq,rreq,wdata,rdata,wresp}(m,rp)`,
    `ar_prof_{id,rev,opt}(m,rp)` — with the old RP0 entry points kept as `rp=0`
    wrappers, proven **byte-identical** in `dv/pack`. Both bridges and
    `aou_activation` take an `RP_ID` parameter (default 0) that is stamped into
    the §4.3 `FDId` (`flit_assemble`'s existing `fdid` input), the §5.8 `RP`
    field of every message, and the Table-16 `MsgCredit` RP subfield; the peer's
    `CrdtGrant` is decoded from **that plane's own slot**, so a grant addressed
    to another plane seeds nothing.
  - **Per-plane credit banks + outstanding tracking.** Realised by replicating
    the whole chain per plane: at `NUM_RP>1` each plane owns an initiator
    bridge, a target bridge, its §8 activation FSM, its `cr_*` counters, its
    request queue and its memory image. That is stronger isolation than an
    indexed bank inside a shared bridge (there is no shared state to leak
    through) and it leaves the `NUM_RP==1` generate branch elaborating the
    existing single-plane logic **verbatim** — the F2 pattern.
  - **Plane arbiter + FDId routing** — new `rtl/aou_rp_mux.sv`. `aou_rp_arb` is
    a round-robin N→1 egress arbiter (a ready plane waits at most `NUM_RP-1`
    grants; the grant is locked while the link stalls so the presented flit
    stays stable for the §4.3 flit SVA). `aou_rp_route` is the 1→N ingress: it
    routes each arriving flit by its `FDId` into that plane's **own** receive
    queue. §6.1 says a credit guarantees the receiver has room, so the queue is
    sized to the largest grant (128 granules / 8 = 16 flits) — owning that room
    is what stops a stalled plane back-pressuring the SHARED link and turning
    one plane's stall into every plane's stall (head-of-line blocking). An
    unroutable `FDId` is consumed and dropped so it can never wedge the link;
    `aou_rp_sva` proves that path is dead.
  - **Top-level wiring.** `axi_ucie_mem_top` takes `NUM_RP` (default 1). Of the
    plan's two options — replicate the AXI front end, or add a plane-select
    side-band — the replication was chosen and the replicas were **flattened
    into the existing boundary ports** (plane `p` owns bit slice `[p*W +: W]`).
    That adds **no port at all**, so at `NUM_RP=1` every port keeps its
    historical width (`[0:0]` control ports still map to `sc_in<bool>` for the
    SystemC env) and no existing testbench changes; and it gives each plane its
    own AXI request/response channels, so a response delivered to the wrong
    plane is directly observable at the boundary rather than needing an internal
    probe.
  - **Activation.** Per-plane rather than per-chain: each plane runs the §8 FSM
    over the shared link with its own `FDId`, so RP1 brings its own credits and
    profile up through the existing (unchanged) Table-25/Table-18 machinery.
  - **Verified.** New `dv/mrp` env (`make mrp`, Icarus + Verilator + bound SVA)
    at `NUM_RP=2`: interleaved single-beat traffic then CONCURRENT multi-beat
    bursts that saturate the shared link, checking (a) per-plane routing — both
    planes write the SAME addresses with DIFFERENT data and each must read back
    its own, plus a per-flit `FDId` / `MsgCredit`-RP delivery monitor; (b) no
    cross-plane credit leakage — plane 1's five §6 counters must not move by a
    single count while only plane 0 runs, and a deliberately jammed plane 0
    (never accepts an R beat, so its ReadData credits run out) must not stop
    plane 1 completing; (c) arbiter fairness measured only on **contended**
    cycles; (d) every transaction completes. Mutation-tested: mis-tagging the
    `MsgCredit` RP, routing every flit to plane 0, a fixed-priority arbiter and
    an undersized per-plane receive queue each make the env fail.
    `dv/pack` grew 63 → 229 checks (per-plane slot round-trips + the RP0
    byte-identity proof); `dv/sva/aou_flit_sva.sv`'s `a_fdid_rp0` /
    `a_credit_rp0` became the per-plane bounds `a_fdid_range` /
    `a_credit_rp_range`, which at `NUM_RP=1` are exactly the old properties.
- **Not done / follow-on:** only 2 planes are exercised (the format ceiling
  `MAX_RP=4` is implemented and `dv/pack` round-trips all four slots, but no
  4-plane end-to-end run is in the gate), and planes share the link but not a
  memory — each plane has its own image, which is what makes cross-plane data
  leakage observable. A shared target behind a per-plane AXI arbiter is the
  natural next step.

### F2 — Full AXI4 (bursts ✅, multiple-outstanding ✅, wide data ✅, OOO-by-ID ✅ end-to-end) — DONE
- **Spec:** AoU §5 message formats for `WriteData512/1024` and multi-beat
  Read/Write data; AXI4 (`AxLEN>0`, `AxSIZE`, burst types, ID-based reordering).
- **DONE (sub-stages b + in-order c + wide data + OOO-by-ID reorder block):**
  - **INCR/WRAP/FIXED bursts** — `AxLEN`/`AxSIZE` carried in the request, burst
    type in `FLEX[1:0]` (AoU has no `AxBURST`); the target expands each burst into
    single-beat memory accesses (per-beat `axi_burst_next`), `{B,R}ID` echoed,
    `RLAST` on the final beat. Credit ceilings raised to 128 granules (16 beats).
  - **Multiple-outstanding, in-order** — a `REQ_QD`-deep request queue in
    `aou_axi_initiator_bridge` decouples AW/AR accept from the FSM, so several
    transactions (distinct IDs) can be outstanding at once. Verified in cocotb
    (`multi_outstanding_test`), SV, SystemC, and the coverage harness.
  - **Wide data (512b/1024b)** — `aou_pkg` gained `mk_writedata512/1024`,
    `mk_readdata512/1024` and matching width-specific getters (`wd_data512/1024`,
    `rd_data512/1024`, `msg_dlength`), with `MSG_MAX_BITS` widened to 1200b / 30
    granules (WriteData1024, Table 6) — every message stays left-justified, so
    the 256b end-to-end path is byte-identical.  The wide builders/getters are
    off the 32-bit AXI end-to-end path (kept out of coverage line accounting) and
    are byte-exactly conformance-tested in `dv/pack` (DLENGTH byte-map, data-field
    byte offset, full field round-trip; 63 checks, Icarus + Verilator).
  - **Out-of-order-by-ID reorder block** — `rtl/aou_reorder.sv` allocates a slot
    per transaction in issue order, accepts completions addressed by tag in ANY
    order, and releases each response as the oldest un-released of its ID — so a
    younger different-ID response overtakes an older uncompleted one while
    same-ID responses stay in issue order (the AXI rule).  Verified standalone in
    `dv/reorder` (cross-ID overtake, same-ID ordering, capacity/reclaim, and a
    scrambled-completion per-ID reference-FIFO drain; 76 checks, Icarus +
    Verilator).
  - **Full-datapath OOO integration (`OOO_EN`, opt-in, default 0)** — the
    in-order topology (single serialized flit link + single in-order memory) has
    **no natural OOO source**, so one was added, and the reorder buffer was wired
    into the response path behind it:
    * **OOO source (target).** `rtl/aou_ooo_resp_src.sv` sits on the target
      bridge's response flit path.  It may HOLD one completed single-flit
      response (a `WriteResp`, or a single-beat `ReadData`) and forward a later
      response of a **different ID** past it, so that response really does
      overtake on the link.  The held one is released as soon as one whole
      transaction has passed it, or a **same-ID** response arrives (same-ID order
      is inviolable), or a bounded hold timer expires (liveness when there is
      nothing to overtake).  Multi-flit read bursts are always forwarded whole
      and are never held, so a transaction's flits are never split or
      interleaved.  Bounded state: one flit register, one ID, one down-counter.
    * **Transaction tag.** No new message field: the tag rides in `FLEX[15:12]`,
      a slice of an existing §5.2 FLEX field (`FLEX[1:0]` already carries
      `AxBURST`).  The initiator stamps the reorder-slot index on the
      `WriteReq`/`ReadReq`; the target echoes it into the `WriteResp`/`ReadData`.
      At `OOO_EN=0` the initiator stamps 0 and the target echoes 0, so the §4.3 /
      §5.8 byte map is unchanged (`dv/pack` 63 checks unchanged).
    * **Reorder wiring (initiator).** At `OOO_EN=1` the initiator FSM issues a
      request and returns to idle instead of blocking on its response, so up to
      `OOO_DEPTH` transactions are in flight.  Two `aou_reorder` instances —
      reads → R, writes → B, so neither channel head-of-line blocks the other —
      allocate a slot per issue keyed by AXI ID, take `cmp_*` by tag as
      completions arrive in any order, and present `out_*` (oldest-of-its-ID)
      onto the AXI R/B channels through registered output stages (the buffer's
      `out_*` select is combinational and can re-point, so it is latched before a
      burst is streamed).  `DEPTH = REQ_QD` (power of two); no new unbounded
      state.  §6 credit accounting is folded into a single next-value so a send
      and a replenish landing in the same cycle cannot drop a credit, and the
      request-message credit grants scale with the outstanding capacity **only**
      in OOO mode.  Issue is additionally throttled by the §6 ReadData credit
      ceiling: because this bridge only returns response credits piggybacked on
      its next request flit, an unthrottled OOO issue path can leave the target
      stalled at zero credits with no further request behind it to carry the
      returns — so each read is charged its `(AxLEN+1)*READDATA_GRAN` granules at
      issue and released per beat, and a read that would push the in-flight total
      past the granted ceiling waits.  A lone transaction is always let through,
      so the worst case degenerates to the in-order path.
    * **Default-off invariant.** All of the above lives in `generate` branches /
      a separate module that are **not elaborated** at `OOO_EN=0`, so the
      shipping default chain is bit- and cycle-identical to the in-order build
      (`dv/sv` reaches `$finish` on the same cycle, 18920, as before).
- **Verify:** per-beat burst scoreboards in cocotb/SV/SystemC; multiple-
  outstanding tests fill the queue and check in-order completion; `dv/pack` for
  wide data; `dv/reorder` for the standalone reorder block; and `dv/ooo`
  (`make ooo`, Icarus + Verilator) for the end-to-end OOO chain — interleaved
  multi-ID traffic against `axi_ucie_mem_top #(.OOO_EN(1))`, checking same-ID
  in-order delivery against a per-ID reference FIFO, **a real different-ID
  overtake** (counted; the test FAILS at zero), no cross-ID leakage, and that
  every response is delivered:
  `[OOO-TB] PASS: 80 read beats checked, 4 R + 6 B different-ID overtakes, 0 errors`.
  Negative control: the same TB at `OOO_EN=0` observes `0 R + 0 B` overtakes and
  fails, so the check observes reordering rather than merely tolerating it.

### F3 — Deactivate quiescing Option 2 (hardware-managed quiescing) — DONE
- **Spec:** §8.3.2 (Option 2 is OPTIONAL; Option 1 already implemented).
- **DONE:** `aou_activation` gained a `data_idle` input and a `quiescing` output.
  `deact_trig` may now be asserted at any time: the FSM latches the intent
  (`deact_pending`), raises `quiescing` (the bridge's hook to stop accepting new
  AXI requests), and holds in ENABLED — letting in-flight Data/WriteResp drain,
  which the spec permits after the flag is set — entering DEACTIVATE to emit
  `DeactivateReq` only once `data_idle` asserts.  Option 1 is the degenerate case
  where `data_idle` is tied high (as both bridges tie it in the full chain, where
  no SW teardown is driven).  A peer-initiated `DeactivateReq` is still answered
  immediately, independent of the local quiescing gate.
- **Verify (done):** `dv/act` case 2b raises `deact_trig` mid-transaction with
  `data_idle=0`, checks the DUT stays ENABLED with `quiescing` high, then asserts
  `data_idle` and checks teardown proceeds to DISABLED (30 checks, Icarus +
  Verilator).  Full-chain envs unchanged (deact tied off) — all five green,
  coverage floor still met.
- **REMAINING:** wiring `quiescing`/`data_idle` into real bridge request-accept
  and drain logic (a full-chain SW teardown) is left for when a use case needs
  it; the mechanism is proven in `dv/act`.

### F4 — Whole-chain formal — DONE
- **Spec:** n/a (methodology).
- **DONE — tooling blocker resolved.** Yosys's **built-in slang**
  frontend (`read_slang`) reads the full SV the RTL uses (`module … import
  aou_pkg::*;`, packed structs, functions in `always_comb`, `bind`), so **no
  Verific and no hand-abstraction are needed** — the original blocker is gone.
  Formal is now a **first-class gating tier**: `make regress` / `make ci` run it,
  with the pinned prover (`sby` on `PATH`), `bmc`+`cover`
  gating and `prove` best-effort. Proven:
  - `formal/aou_flit*` — §4.3 byte-exact header map + §5.8 packing round-trip,
    checked against an independent Figure-5 transcription.
  - `formal/aou_credit*` — §6 credit invariants on the **real bridges**
    (`aou_axi_initiator_bridge` / `aou_axi_target_bridge`, fully adversarial peer):
    counters never exceed their ceilings; credit is spent only for the message
    type actually sent.
  - `formal/aou_activation*` — the **§8 activation-FSM invariants**, with the
    FSM driven by a fully adversarial peer (free 2000-bit RX flit) and free
    `deact_trig`/`data_idle`/`err_clear` controls: never `ENABLED` before the
    peer's `CrdtGrant` (proven both from the FSM's own flags *and* from an
    independent link-level decode of the raw flit); no data-transfer enable
    (`d_tx_ready`/`d_rx_valid`/`quiescing`) in a non-`ENABLED` state, and only
    Misc Activation/CrdtGrant messages on the link while not `ENABLED`; only
    legal Table-24 transitions, with `DEACTIVATE` entered solely from `ENABLED`
    and solely on a peer `DeactivateReq` or with `data_idle` high (the F3
    Option-2 gate); and `ERROR` sticky until `err_clear`, then always back to a
    fully re-armed `DISABLED`. Covers: bring-up → `ENABLED`, credit seeding,
    Option-2 quiescing, teardown → `DISABLED`, `ERROR` entry and recovery.
  - `formal/axi_lite_mem*` — the memory target (unchanged, stock `read_verilog`).
- **Verify:** `make formal` (all four proofs, `bmc`+`cover` gate; `prove`
  best-effort — the activation proof also converges under unbounded k-induction).
  All three AoU proofs are mutation-tested for non-vacuity.
- **REMAINING:** only an end-to-end *datapath* proof (an AXI write reappearing in
  memory through the 2000-bit flit path) is still simulation-only; the memory
  target, packing map, flow control and interface state machine are all formal.

### F5 — PyUVM functional-coverage closure — DONE
- **Spec:** n/a (methodology).
- **DONE.** The PyUVM env now carries the repo's functional coverage model,
  `dv/cocotb/axi_coverage.py`: a stdlib-only covergroup helper (no new pip
  dependency) with eight coverpoints — direction, address partition (derived from
  the DUT's `MEM_ADDR_W`, not a hardcoded size), first/last-word boundary,
  payload pattern (zero / all-ones / walking-1 / walking-0 / alternating /
  other), observed `BRESP`/`RRESP` encoding, burst-length bucket, outstanding
  depth, and the direction × address-region cross. `AxiCoverageCollector`
  (a `uvm_subscriber`) hangs off the **monitor's** analysis port, so only traffic
  the DUT actually completed on the bus is credited — never stimulus, never RTL
  internals. Because `make test-all` runs each test in its own simulation, the
  model merges through a small JSON database (`FCOV_DB`), prints a `[COV-FUNC]`
  table per test, and the new `coverage_test` — which runs last and whose
  `AxiCoverageCloseSeq` closes every bin on its own — gates the merged result
  against `FCOV_MIN` (default **100%**) with a `[COV-FUNC] PASS/FAIL` banner.
- **Verify (done):** `make test` → 26/26 goal bins = 100.0%, `[COV-FUNC] PASS`;
  the floor really gates (`make test-coverage FCOV_MIN=101` fails the sim).
- **NOT REACHABLE HERE:** the `EXOKAY`/`SLVERR`/`DECERR` response encodings are
  kept as *excluded* bins with a recorded reason rather than deleted —
  `rtl/axi_lite_mem.sv` ties `BRESP`/`RRESP` to `RESP_OKAY` and the bridges
  transport that value verbatim, so hitting them needs an RTL behaviour change
  (out of scope for an additive-DV task). AoU-protocol state (message type,
  credits, activation) is not observable at this env's AXI interface; it stays
  covered by `dv/pack`, `dv/act`, `dv/reorder` and the formal tier.

## Verification (how to check end-to-end)
- `make test` — six cocotb/PyUVM tests PASS (fresh memory per test), ending with
  the `[COV-FUNC]` functional-coverage report and its `FCOV_MIN` floor.
- `make sv` / `make vlt` — SV directed TB self-checks under Icarus / Verilator.
- `make systemc` — SystemC TB reports 0 mismatches.
- `make coverage` — Verilator lcov ≥ `COV_MIN` floor.
- `make uvm` — prints clean skip here (no license), runs real on a licensed host.
- `make sva-mut` — every `axi4_sva` stability/hold property is killed by its
  mutant (26), the clean run passes.
- `make ci` — `regress` = `check` (lint + eda-check + cocotb + sv + vlt + pack
  + act + reorder + ooo + mrp + sva-mut + systemc) + coverage + formal, as one
  pass/fail gate.
- Spot-check waveforms: `make wave TEST=write_read_test` opens pre-populated with
  `dv/waves/write_read.gtkw` and shows AXI AW/W handshake → a `WriteReq` flit
  then one `WriteData256` flit per beat (each a single message, `MsgStart` bit 0)
  → far-side memory write → `WriteResp` flit → AXI B. `make wave-ooo` / `wave-mrp` / `wave-act` open their own layouts.
- `make wave-check` — every committed `.gtkw` net path still resolves in its dump
  (dev-only; not part of the gate).

## Key references reused
- `../uvm_review/rtl/apb_mem.sv` (memory-array idioms, re-fronted as AXI-Lite),
  `../uvm_review/Makefile`
  (gate-target template), `../uvm_review/tb/*` (cocotb TB structure),
  `../uvm_review/uvm/*` (UVM mirror + single-file pattern),
  `../uvm_review/sim/sim_main.cpp` (Verilator coverage harness),
  `../uvm_review/README.md` (doc depth/style).

## UVM-on-Verilator smoke (`uvm/vlt`) — DONE (was: "credit-piggyback deadlock (F2)")

**Added 2026-08-28 (PR `ci/uvm-verilator`).** A license-free Verilator 5.050 UVM
flow was added under `uvm/vlt` (Makefile + shim) with CI in
`.github/workflows/verilator-uvm.yml` (builds Verilator from source, installs the
**z3** SMT solver so `randomize()` constraints solve, `ccache`, then lint +
`axi_write_read_test`). Lint and the full `--binary` build were green, but the
smoke **hung**: zero AXI transactions completed before `[PH_TIMEOUT]`.

**Resolved 2026-09-28 — it was not an RTL/credit deadlock.** The hang was
diagnosed as the F2 credit-piggyback deadlock, but the real causes were three
TB/CI defects (no RTL changed):

1. **Unconnected AXI4 inputs.** The UVM tops (`uvm/axi_ucie_tb_top.sv`,
   `uvm/axi_ucie_tb_single.sv`) wired only the AXI4-Lite subset of the DUT's
   AXI4-subset boundary. `WLAST` floated (0 under Verilator, z/x on 4-state
   sims), so the initiator bridge never left `S_WDATA` after the first W beat
   (`rtl/aou_axi_initiator_bridge.sv`, `if (wlast_q) state <= S_WWAIT`) → **0
   transactions**. Fix: `axi_lite_if` carries `Ax{ID,LEN,SIZE,BURST}`, `WLAST`,
   `{B,R}ID`, `RLAST`; every port is connected; the driver holds single-beat
   values (ID=0, LEN=0, SIZE=2, BURST=INCR, WLAST=1) and the monitor
   `UVM_ERROR`s on `BID`/`RID` ≠ 0 or `RLAST` ≠ 1.
2. **Driver held AWVALID until AWREADY && WREADY coincided.** The bridge accepts
   AW into its request queue (`AWREADY` = queue space) before it opens W
   (`WREADY` only in `S_WDATA`), so every waiting cycle enqueued a **duplicate
   AW** whose W beat never came → 1 transaction, then stall. Fix: AW and W are
   handshaken independently (`fork`/`join`), as AXI requires.
3. **CI timeout plusarg.** UVM parses `+UVM_TIMEOUT` with `$sscanf("%d,%s")`, so
   `2000us,NO` became `2000` (ns) = **2 µs** with override on, which cut the
   healthy run short. Fix: `+UVM_TIMEOUT=2000000,NO` (2 ms) in the workflow and
   as the `uvm/vlt` default.

**Result (Verilator 5.050, measured locally):** `axi_write_read_test` 32 reads /
0 errors, `axi_random_test` 35 / 0, `axi_walking_test` 24 / 0; `UVM_ERROR : 0`,
`UVM_FATAL : 0`, clean `$finish`. The **hard gate is re-enabled**: `uvm/vlt`'s run
recipe fails unless `UVM_ERROR`/`UVM_FATAL` are 0 and the scoreboard reports
`0 errors` (banner `[UVM-VLT] PASS: <test>`). Mutation-tested: `WLAST=0` (0 txns),
reverting to the joint AW+W wait (1 txn), and `ARID=1` (32 × RID `UVM_ERROR`)
each fail the gate.

The F2 credit-piggyback gotcha in `CLAUDE.md` is still a real design constraint;
it just wasn't what this smoke hit.

**Note:** this repo already has a mature DV gate (`make ci`, 8 envs); the
`uvm/vlt` flow is an additional license-free SV-UVM path, not a replacement.

## Random regression (`dv/random`) — DONE (bootstrap, 2026-11-05)

Seeded constrained-random Verilator regression (`make rr-build / rr / rr-triage /
rr-replay`), opt-in and outside `check/regress/ci`, no RTL change. Reuses the
`dv/sv` scoreboard checks + bound SVA; randomizes burst type/length, addresses,
data, gaps and RREADY back-pressure over 6 configs. Mutation-tested (read-data bit
flip -> 20/20 `data-mismatch`). Stimulus backlog B1..B7 is in `dv/random/README.md`.

Backlog B1 (random WSTRB with byte-strobe reference model) and B2 (outstanding reads with RREADY held low) DONE 2026-12-29: opt-in `+strb/+outst/+hold`, configs `strb`, `outst`, `outst_strb`; first six configs bit-identical; no RTL change; mutation-tested (see `dv/random/README.md`).
