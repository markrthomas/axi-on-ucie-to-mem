#!/usr/bin/env python3
"""axi-on-ucie-to-mem: repo-specific metrics rows for the shared kit collector (metrics/collect.py).
[repo-owned: the kit never overwrites this file]

collect(r, ctx): from the captured `make ci` output (metrics/_capture/flow-ci.log), only when `ci` ran in this
collection: functional coverage from the LAST [COV-FUNC] banner (else the raw bins of dv/cocotb/fcov.json, which do
not model EXCLUDED bins - a different number, so a different name), and the count of `[TEST] <name> passed` lines.
Per-env checks, step timing, line coverage, formal, SVA counts, synthesis and lint are declarative / automatic
(metrics/metrics.json).  A DV env prints no cycle count, and adding one would change env stdout and break the
committed dv/systemc/sc.log golden diff - so sim cycles stay not attributable (measurement must not perturb).
"""
import json
import os
import re


def collect(r, ctx):
    lp = os.path.join(ctx.root, "metrics", "_capture", "flow-ci.log")
    blob = open(lp, errors="replace").read() if ("ci" in ctx.ran_flows and os.path.exists(lp)) else ""
    src = "metrics/_capture/flow-ci.log"
    fc = re.findall(r"\[COV-FUNC\] overall: (\d+)/(\d+) goal bins = ([\d.]+)%", blob)
    if fc:
        hit, tot, pct = fc[-1]
        r.add("coverage", "func_coverage_pct", float(pct), "%", "measured", None, src, "[COV-FUNC] banner (last of the run)")
        r.add("coverage", "func_goal_bins", float(tot), "bins", "measured", None, src, "[COV-FUNC] banner")
        r.add("coverage", "func_goal_bins_hit", float(hit), "bins", "measured", None, src, "[COV-FUNC] banner")
    else:
        fp = os.path.join(ctx.root, "dv", "cocotb", "fcov.json")
        fcov = json.load(open(fp)) if os.path.exists(fp) else None
        if fcov and fcov.get("groups"):
            bins = [n for g in fcov["groups"].values() for n in g.values()]
            r.add("coverage", "func_bins_hit_pct", round(100.0 * sum(1 for n in bins if n) / len(bins), 2), "%",
                  "measured", None, "dv/cocotb/fcov.json", "raw bins; EXCLUDED bins not modeled - differs from the "
                  "[COV-FUNC] goal-bin %")
        else:
            r.add("coverage", "func_coverage_pct", kind="not_attributable", status="NOT_RUN",
                  detail="no [COV-FUNC] banner in this run's capture and no dv/cocotb/fcov.json")
    passed = re.findall(r"^\[TEST\] (\S+) passed", blob, re.M)
    if passed:
        r.add("test", "cocotb_tests_passing", float(len(passed)), "tests", "measured", None, src,
              "[TEST] <name> passed lines")
    r.add("test", "sim_cycles", kind="not_attributable", source="DV env stdout",
          detail="no DV env prints a cycle count; adding one would change env stdout and break the committed "
                 "dv/systemc/sc.log golden diff - dropped rather than perturb a timed run")
