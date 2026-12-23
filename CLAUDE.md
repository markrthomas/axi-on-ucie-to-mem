# CLAUDE.md — working conventions for this repo

Guidance auto-loaded into every Claude session (including each headless **swarm**
run) that works in this repo. It captures the **non-obvious** conventions and
hard-won gotchas so a run doesn't re-derive or re-trip them. It is not a spec —
`README.md` and `docs/PLAN.md` are; this is the "how we work here" layer.

**This repo:** a digital-only, open-source DV suite for an AXI-Lite-over-UCIe
(AoU) bridge to an AXI-Lite memory. No commercial simulator on the host; every
license-gated flow degrades gracefully (prints a skip, exits 0). See
`docs/PLAN.md` for the design + backlog and `README.md` for usage.

---

## Golden rules (do not violate)

1. **Every new feature is opt-in with a byte-identical default.** New capability
   goes behind a parameter/knob that defaults OFF (`OOO_EN=0`, `NUM_RP=1`,
   `VERBOSE=0`, …). At the default, the chain must be **bit-and-cycle identical**
   to before — proven *structurally* (put the new logic in a `generate` branch
   that isn't elaborated at the default) and *empirically* (every existing env's
   banners/read-counts are unchanged; SystemC even diffs a committed
   `dv/systemc/sc.log`). Prefer structural byte-identity over an assertion.

2. **Additive DV — never change RTL behavior to force a test green.** If a property
   exposes a real RTL bug, or an invariant genuinely can't be met, **STOP and
   report it in the PR** (mark it "PARTIAL — design blocker"). Never weaken an SVA,
   delete a coverage bin, or hack the memory/RTL to get a green. A faithful partial
   beats a fake pass. (This has repeatedly been the right call — e.g. RESP-code
   bins that need an RTL change, and the OOO credit deadlock that was a real bug.)

3. **Never commit on `main`.** Branch, push incrementally, open a PR; a human
   reviews and merges. Checkpoint continuously so an interrupted run loses at most
   the last increment (draft PR early; mark "PARTIAL — resume needed" on cutoff).

4. **Report results faithfully.** Quote the real banner/log. Never claim green
   without the actual run. **Mutation-test** any new DV env (prove a plausible bug
   makes it fail) so the test has teeth — a test that can't fail is a defect.

5. **Update docs in the same PR as the code.** For every change, update as
   applicable: `README.md` (usage/features), `docs/PLAN.md` (mark the item done +
   what shipped), `docs/DOCKER.md` (container/CI/gate, any new env or knob),
   `docs/NOTES.md` (design notes), and the root `Makefile` `help:` lines for any
   new target/knob. Skip a file only with a one-line reason it doesn't apply.

---

## Build & gate essentials

- **Pinned tools, all from the `Dockerfile`.** Verilator `v5.048`, Yosys (with its
  built-in slang frontend) + SymbiYosys (`sby`) + `btormc` (Boolector 3.2.4) are
  **built from source** into `/opt/*` and put on `PATH`; Icarus + SystemC 2.3.3 are
  from apt. CI builds the same image (`--target tools`) and runs the gate in it.
  `python3-dev` is required (cocotb VPI needs `libpython*.so`).
- **Don't set `VERILATOR_ROOT`.** The Makefile derives it (`:=`) from the
  `verilator` on `PATH`; env can't override it, and none is needed.
- **Formal uses Yosys's built-in slang** (`read_slang`; no `plugin -i slang`),
  because the stock Verilog frontend can't parse `module … import aou_pkg::*;` /
  concurrent SVA. `sby` is on `PATH`. When a bridge starts
  instantiating a new module, **add that module to the `read_slang` file list** in
  the relevant `formal/*.sby` or the proof won't elaborate.
- **`VL_JOBS`** caps each Verilator build's parallel `cc1plus` (cloud builders have
  many cores but little RAM → OOM). Image default is 2; the swarm also throttles
  how many envs build at once (`SWARM_MAX_PARALLEL`).
- **The gate:**
  - `make check` = `lint eda-check` + the **8 DV envs**: `test-all` (cocotb/PyUVM),
    `sv` (Makefile targets `sv` + `vlt` + `sva-mut`), `pack`, `act`, `reorder`,
    `ooo`, `mrp`, `systemc`.  This 8-env grouping is the one `docker/swarm.sh`,
    `docker/swarm-task.md` and `.claude/agents/*.md` use; the README's "five DV
    environments" are the five *simulator/framework* flavours, a different axis.
  - `make regress` = `check` + `coverage` (Verilator lcov ≥ `COV_MIN`, floor 85) +
    `formal` (**4 proofs**: `axi_lite_mem`, `aou_flit`, `aou_credit`,
    `aou_activation`; bmc+cover gate, prove best-effort).
  - `make ci` = `regress`. The Dockerfile/CI/Railway all run `make ci`.
- **After any `rtl/` change, run `make -C uvm eda` and commit** the regenerated
  `eda/vcs_uvm/design.sv` — `make check` runs `eda-check`, which **fails** if that
  single EDA-Playground design file is stale vs `rtl/`.
- **Metrics are NOT on the gate.** `metrics/` (`make metrics`, `make dashboard`;
  the shared dv-swarm-kit collector since 2026-12-03) is opt-in and runs *after* a completed gate.
  Never fold it into `check`/`regress`/`ci`, and never make a DV env do extra work
  to produce a number — *measurement must not change the thing it measures*. Every
  value is tagged `measured | estimated | not_attributable` (a schema `CHECK`), and
  a metric that could only be had by perturbing a timed run is **dropped with the
  reason recorded**, never taken. See `docs/NOTES.md` → "Metrics DB" and `metrics/README.md`.

## DV env map (what each proves)

| env | dir | proves | banner |
|-----|-----|--------|--------|
| cocotb/PyUVM | `dv/cocotb` | end-to-end AXI + functional coverage (`FCOV_MIN`) | `[COV-FUNC]` / cocotb PASS |
| sv | `dv/sv` + `dv/sva/mut` | directed SV TB, Icarus + Verilator(+bound SVA); SVA mutation (`make sva-mut`) | `[SV-TB] PASS: N reads`, `[SVA-MUT] PASS` |
| pack | `dv/pack` | §4.3/§5.8 byte-exact flit/message packing | `[PACK-TB] PASS` |
| act | `dv/act` | §8 activation FSM (bring-up/teardown/ERROR, quiescing) | `[ACT-TB] PASS` |
| reorder | `dv/reorder` | standalone per-ID reorder buffer | `[ROB-TB] PASS` |
| ooo | `dv/ooo` | full-chain OOO-by-ID (`OOO_EN=1`) | `[OOO-TB] PASS` |
| mrp | `dv/mrp` | multiple resource planes (`NUM_RP=2`) | `[MRP-TB] PASS` |
| systemc | `dv/systemc` | SystemC model, diffs committed `sc.log` | `[SC-TB] PASS: 145 reads` |

## Adding a new DV env (checklist)

1. `dv/<env>/` with its `Makefile`; add an `<env>:` target to the root `Makefile`
   and fold it into `check` (and thus `regress`/`ci`).
2. Bump the "N envs" text in `.claude/swarm.env` (`DV_ENVS`),
   `Dockerfile`, `railway.toml` where they enumerate the env list.
3. If the RTL grew a module, add it to the `formal/*.sby` `read_slang` list.
4. Mutation-test it. Update docs (rule 5).

## Known gotchas (expensive; don't rediscover)

- **cocotb + iverilog `always_comb` wedge:** a wide, self-referential `always_comb`
  hangs *only* under the cocotb VPI (fine in pure Icarus/Verilator). Use continuous
  `assign`s for wide combinational fan-in on signals cocotb touches.
- **Credit piggyback deadlock (the F2 class of bug):** the initiator returns
  ReadData/WriteResp credits **only** piggybacked on its next request flit. With
  several responses owed and no request behind them, the target can drain its
  credit pool and stall forever. Any change that lets more responses be outstanding
  must bound them against the granted ceiling (a lone transaction must always pass).
- **`sc.log` baseline:** the SystemC env diffs a committed golden log — any change
  to its stdout (even a new print) fails it. Gate new prints behind `VERBOSE`.
- **ASCII-stdout crash in the cloud (locale trap):** the cloud (Railway/CI Docker
  image) starts under a bare `C`/POSIX locale, so Python's stdout falls back to the
  **ASCII** codec — `print()` of any non-ASCII byte then raises `UnicodeEncodeError`
  and aborts the run. It never reproduces on a dev host (already UTF-8). Bit us via
  the em-dash in `[COV-FUNC] AXI functional coverage —`. Fixed **once, at the root**
  in the `Dockerfile` (`ENV LANG=C.UTF-8 LC_ALL=C.UTF-8 PYTHONIOENCODING=UTF-8
  PYTHONUTF8=1`), so all envs are covered — don't chase individual characters. Keep
  that ENV; if you add a non-Docker cloud path, set the same there.
- **Don't `stdbuf`/`unbuffer` the gate.** For live cloud logs use Python-only
  `PYTHONUNBUFFERED=1` (cocotb is the leg that matters); the C tools block-buffer
  under a pipe — accepted. See [[docker-railway-dv-gate]].

## Conventions

- Log banners use the `[ENV-TB]` / `[STAGE]` bracket style already in the repo;
  match it. Keep the passing PASS banners on stdout; verbose detail goes to logs.
- One clean, logical commit per step. End commit messages with the repo's
  `Co-Authored-By:` trailer. Tools come from `PATH` (the image/CI toolchain).
- The **plan-driven swarm**: `docs/SWARM_PLAN.md` with `status: ready` pushed to
  `main` triggers `.github/workflows/plan-swarm.yml`, which implements the plan and
  opens a PR. Reset to `status: draft` after it lands. The swarm agents are defined
  in `.claude/agents/` (shared dv-swarm-kit: Swarm A + Swarm B; see the block below).

## Cross-run memory (why this file exists)

Each swarm run starts **cold** — there is no per-swarm scratchpad. Durable learning
lives only in files a run reads: **this `CLAUDE.md`**, `.claude/agents/*.md`, the
`docs/`, and the code/tests themselves. When a run discovers a reusable convention
or a costly gotcha, the fix is to **write it here** (or into the relevant agent
playbook), so the next run is faster. Keep this file curated and high-signal.

## UVM on open-source Verilator (`uvm/vlt`)

License-free UVM-on-Verilator flow added 2026-08-28 (CI:
`.github/workflows/verilator-uvm.yml`; Verilator 5.050 from source + **z3** for
`randomize()` + `ccache`). Lint, build and all three tests **pass** with a hard
gate (`[UVM-VLT] PASS: <test>`; fails on any `UVM_ERROR`/`UVM_FATAL` or a missing
clean `[SCOREBOARD]` line). The earlier "F2 deadlock" hang was three TB/CI bugs,
not RTL (history in `docs/PLAN.md`). Gotchas it taught:

- **Connect every DUT port in a TB top.** The boundary is an AXI4 subset;
  a floating `WLAST` reads 0 under Verilator (z/x on 4-state sims) and parks the
  initiator bridge in `S_WDATA`. `uvm/vlt` lint shows no PINMISSING for this, so
  check the port list by hand.
- **Handshake AW and W independently.** `AWREADY` (queue space) and `WREADY`
  (`S_WDATA` only) are not simultaneous; holding `AWVALID` until both are high
  enqueues duplicate AWs.
- **`+UVM_TIMEOUT` is a bare integer** in time units (`2000000,NO` = 2 ms).
  A suffix (`2000us`) is silently parsed as `2000` with override forced on.
- Mirror every `uvm/` change into `uvm/axi_ucie_tb_single.sv`, then
  `make -C uvm eda` (`eda-check` diffs `eda/vcs_uvm/testbench.sv`).

## Random regression (`dv/random`)

Opt-in, outside `check/regress/ci`: `make rr-build`, `make rr N=<n> JOBS=<j> [SEED=<s>]`
(writes `dv/random/runs/<ts>/results.jsonl`, non-zero iff any FAIL), `make rr-triage
RUN=<dir>`, `make rr-replay` (`corpus.json`, `fixed:true` entries must PASS). Same
scoreboard as `dv/sv` + bound SVA; seeded by `+seed` (own xorshift PRNG). Build uses
`VL_JOBS=2` (memory-safe; `VL_JOBS=1` if cc1plus is OOM-killed). Details and stimulus
backlog: `dv/random/README.md`. Never weaken the checker to get a run green.

## Agent swarms (repo notes)
The swarm itself is the shared kit described in the block below; this repo's profile is `.claude/swarm.env`
(the 8-env gate as `DV_ENVS`, with `sv` split into `sv vlt sva-mut`; gate: `make check`; at most 2 testers at once).
Repo gotchas the agents must keep: a cocotb post-PASS teardown segfault is benign, a `<failure>`/`<error>` in
`results.xml` is real; an OOM-killed `cc1plus` is re-run alone with `VL_JOBS=1` before it counts; after any `rtl/`
change regenerate `eda/vcs_uvm/design.sv` (`make -C uvm eda`). The old per-repo swarm scripts are retired - mapping
in `docs/DOCKER.md`. Random regression present (`RR_STATUS=present`): `make rr*` under `dv/random/`, bootstrapped by Swarm B 2026-11-05.
Railway: this repo's service(s) `axi-on-ucie-to-mem` live in the one Railway project `GitHub-Container-Runs`, whose settings are Infrastructure as Code in **dv-swarm-kit's `.railway/railway.ts`** (one file for the whole project; `railway.toml` stops being read 2027-01-01). Never add a `.railway/railway.ts` to this repo (applied, it would drop the other repos' services) and don't run `railway config pull` here; change Railway settings in the kit file (dv-swarm-kit `docs/railway-iac.md`).

<!-- swarm-kit:begin (managed by markrthomas/dv-swarm-kit sync.sh — edit the kit, not this block) -->
## Agent swarms, run targets and tokens (swarm-kit)

This repo carries the shared **DV swarm kit** (`markrthomas/dv-swarm-kit`, version in `.claude/swarm-kit.version`).
Its repo-specific settings are **`.claude/swarm.env`** (`make swarm-profile` prints them); everything else in the
kit is identical across repos — change it in the kit and re-sync, never fork it here.

- **Swarm A** — end-to-end re-verification: `make swarm` (`docker/swarm-task.md`; swarm-manager + one
  dv-env-tester per `DV_ENVS` entry + infra-agent + dv-runner).
- **Swarm B** — random regression: `make swarm-rr` (`docker/rr-swarm-task.md`; rr-manager + rr-runner / rr-triage /
  rr-debugger / rr-test-author). With `RR_STATUS=bootstrap` it first builds `make rr-build/rr/rr-triage/rr-replay`
  (the `rr-bootstrap` skill), then flips the flag to `present`.
- **Plan-driven swarm** — write `docs/SWARM_PLAN.md` with front-matter `status: ready` and push it to `main`
  (`.github/workflows/plan-swarm.yml` runs `docker/plan-swarm-task.md`; reset to `status: draft` after it lands).
- Model provider: `SWARM_MODEL_PROVIDER=anthropic` (default) or `kimi` (`docker/provider-env.sh`; kimi sends repo
  contents to Moonshot - never for proprietary IP). One-off headless task: `docker/entrypoint.sh agent "<task>"`.
- Status board: `make board`; workers report via `python3 tools/swarm/board.py` (the `board-report` skill).
- Heavy targets (`HEAVY_TARGETS`) run one at a time: `make heavy T=<target>`. Headless Bash is limited to
  `.claude/settings.json`. `make swarm-dry` shows what a swarm run would execute; `make swarm-kit-check` checks drift.

Doctrine (all agents): verify every claim against a real artifact ("no artifact = not verified"); never weaken or skip
a checker to get green; a skip is "not run", not a pass; keep the RTL assertion-free; DUT behaviour changes are the
owner's call (write them up, don't merge them); branches `swarm/<date>-<topic>`; never push to `main`, never force-push.
Return findings as verdict + evidence (file:line / command + 3-10 line excerpt) + next step — no log dumps.

**Where it runs** (same image everywhere: the Dockerfile `tools` stage, plus the repo for `full`):
| where | how | credentials |
|---|---|---|
| GitHub Actions | Actions → **swarm** → Run workflow (task: Swarm A or B) | repo secret `CLAUDE_CODE_OAUTH_TOKEN` |
| Codespaces | open a Codespace (`.devcontainer/`), then `make swarm`, `make swarm-rr` or `make batch` | Codespaces secret `CLAUDE_CODE_OAUTH_TOKEN`; `GITHUB_TOKEN` is injected |
| Railway | batch service built from `railway.toml` (`docker/Dockerfile.railway` = CI's public `dv-tools:tools-main` toolchain + the repo; on demand: Redeploy, or a non-docs push); swarm service: start command `docker/entrypoint.sh swarm [--task docker/rr-swarm-task.md]` | service variables `CLAUDE_CODE_OAUTH_TOKEN` (swarm only) and `GITHUB_TOKEN` (fine-grained PAT: this repo, Contents read+write) |

**DV metrics + dashboard** (`metrics/`, kit-owned code; this repo's `metrics/metrics.json` says what it measures):
`make metrics` (runs + measures `METRICS_FLOWS`, parses real artifacts, runs an out-of-gate yosys generic synth +
verilator lint into `metrics/metrics.db`: verification / design / compute / AI domains incl. tokens and cost per
changed line, advisory regression flags),
`make dashboard` (`metrics/dashboard.html`), `make rr-metrics RUN=..`, `make railway-import`. Every value is measured / estimated /
not_attributable; a missing artifact is NOT_RUN, never filled in. Metrics are **not on the gate**: never add them to
`regress`/`check`/`ci`, never make a DV env do extra work for a number. `METRICS_IMPL=repo` = the repo keeps its own
collector. Details: `metrics/README.md`.

Batch results go to the `metrics-data` branch (`runs/<UTC>-<sha>/`), never to `main`: automatically on Railway
(when `GITHUB_TOKEN` is set), elsewhere only with `PUBLISH_METRICS=1`. Tokens live only in
GitHub/Codespaces/Railway secret stores — never in the repo, the image, a log or a chat.
<!-- swarm-kit:end -->
