#!/usr/bin/env python3
"""One-time converter: the pre-kit AoU metrics store (metrics/collect.py v1.0: `run` + design / verif / compute / ai
domain tables) -> the dv-swarm-kit metrics schema (runs + metrics rows).

  python3 metrics/legacy/convert_axi_v1.py metrics/legacy/aou_store_v1.db metrics/metrics.db

Kinds (measured / estimated / not_attributable), values and sources are copied verbatim; only names / categories /
scopes are mapped onto what the kit collector writes for this repo, so trends continue across the switch.
Run once (2026-12-03, kit v0.6.0 migration); kept for provenance next to the original store.
"""
import os
import sqlite3
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
RESOURCE = {"cells", "flops", "gate_equivalents", "memory_bits", "memory_cells", "netlist_wire_bits",
            "comb_path_levels", "fmax_mhz", "cells_unweighted", "instances"}
DESIGN = {"rtl_loc_code": "rtl_lines", "rtl_loc": "rtl_lines_incl_comments", "rtl_modules": "rtl_modules",
          "verilator_warnings": "lint_warnings", "verilator_errors": "lint_errors"}
SVA = {"sva_assertions": "sva_assert", "cover_properties": "sva_cover", "assume_properties": "sva_assume",
       "immediate_assertions": "immediate_assert", "immediate_covers": "immediate_cover",
       "immediate_assumes": "immediate_assume"}


def main(src, dst):
    sys.path.insert(0, os.path.dirname(HERE))
    sys.dont_write_bytecode = True
    import collect
    con = collect.open_db(dst)
    s = sqlite3.connect(src)
    for (rid0, key, sha, br, dirty, ts, trig, runner, vcpu, ram, ver, notes) in s.execute(
            "SELECT id, run_key, git_sha, git_branch, git_dirty, ts_utc, trigger, runner, runner_vcpu, runner_ram_mb, "
            "collector_ver, notes FROM run ORDER BY id"):
        cur = con.execute("INSERT INTO runs (ts_utc, git_sha, git_branch, git_dirty, host, tools, note, run_key, trig, "
                          "runner, runner_vcpu, runner_ram_mb, collector_ver) VALUES (?,?,?,?,?,?,?,?,?,?,?,?,?)",
                          (ts, sha[:7], br, dirty, runner, "{}", "; ".join(x for x in [
                              notes, f"converted from the pre-kit AoU store (run {rid0}, collector {ver})"] if x),
                           key, trig, runner, vcpu, ram, f"aou-metrics-{ver}"))
        rid = cur.lastrowid

        def add(cat, name, v, unit, kind, status=None, source="", scope=""):
            con.execute("INSERT INTO metrics (run_id, category, name, value, unit, status, kind, source, detail, "
                        "scope) VALUES (?,?,?,?,?,?,?,?,?,?)", (rid, cat, name, None if kind == "not_attributable"
                                                                 else v, unit, status, kind, source, None, scope))
        for sc, n, v, u, k, src_ in s.execute("SELECT scope, name, value, unit, kind, source FROM design_metric "
                                               "WHERE run_id=?", (rid0,)):
            if n in RESOURCE:
                add("resource", n, v, u, k, None, src_, sc)
            else:
                add("design", DESIGN.get(n, n), v, u, k, None, src_, sc)
        passes = {sc: v for sc, v in s.execute("SELECT scope, value FROM verif_metric WHERE run_id=? AND "
                                               "name='proof_pass'", (rid0,))}
        for sc, n, v, u, k, src_ in s.execute("SELECT scope, name, value, unit, kind, source FROM verif_metric "
                                               "WHERE run_id=?", (rid0,)):
            if n in SVA:
                add("design", SVA[n], v, "count", k, None, src_)
            elif n == "line_coverage_pct":
                add("coverage", "line:sim/coverage.info", v, u, k, None, src_)
            elif n == "line_coverage_points":
                add("coverage", "line_points:sim/coverage.info", v, u, k, None, src_)
            elif n in ("func_coverage_pct", "func_goal_bins", "func_goal_bins_hit", "func_bins_hit_pct", "func_samples"):
                add("coverage", n, v, u, k, None, src_)
            elif n == "proof_tasks_run":
                add("formal", "jobs_run", v, "jobs", k, None, src_)
            elif n == "proofs_passing":
                add("formal", "jobs_pass", v, "jobs", k, None, src_)
            elif n == "bmc_depth" and ":" in sc:
                job = sc.replace(":", ".")
                p = passes.get(sc)
                add("formal", job, v, "depth", k, None if p is None else ("PASS" if p else "FAIL"), src_)
            elif n == "solve_s":
                add("compute", "wall_s", v, "s", k, None, src_, "formal/" + sc.replace(":", "."))
            elif n == "proof_pass":
                continue
            elif n == "tests_passing":
                add("test", "cocotb_tests_passing", v, u, k, None, src_)
            else:
                add("test", n, v, u, k, None, src_, sc)
        for sc, n, v, u, k, src_ in s.execute("SELECT scope, name, value, unit, kind, source FROM compute_metric "
                                               "WHERE run_id=?", (rid0,)):
            if sc == "gate":
                m = {"core_seconds": "core_s", "wall_s": "wall_s", "peak_rss_mb": "peak_rss_mb",
                     "cpu_utilization_pct": "cpu_util_pct"}
                add("compute", m.get(n, n), v, u, k, None, src_, "" if n in m else "gate")
            elif sc:
                add("compute", n, v, u, k, None, src_, f"ci/{sc}")
            else:
                add("compute", n, v, u, k, None, src_)
        for ag, mo, n, v, u, k, src_ in s.execute("SELECT agent, model, name, value, unit, kind, source FROM ai_metric "
                                                   "WHERE run_id=?", (rid0,)):
            n2 = {"pr_files_changed": "branch_files_changed", "pr_lines_added": "branch_lines_added",
                  "pr_lines_removed": "branch_lines_removed"}.get(n, n)
            add("ai", n2, v, u, k, None, src_, mo or ag)
    con.commit()
    print(f"converted {s.execute('SELECT COUNT(*) FROM run').fetchone()[0]} run(s) from {src} -> {dst}")


if __name__ == "__main__":
    main(sys.argv[1], sys.argv[2])
