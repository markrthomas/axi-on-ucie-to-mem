#!/bin/sh
# tools/build_jobs.sh - print a safe parallel build job count (dv-swarm-kit; kit-owned, do not fork).
#
#   JOBS = max(1, min(CPUs this process may use, usable memory / BUILD_JOB_MB))
#
# CPUs:   the cgroup v2 CPU quota (/sys/fs/cgroup/cpu.max) when one is set, else nproc.  In a container
#         (Railway, CI) nproc reports the HOST's cores, not the service's vCPU limit.
# Memory: the cgroup memory limit (memory.max, or v1 memory.limit_in_bytes) when one is set, else
#         MemAvailable.  A verilated-UVM g++ peaks at ~2.5 GB, so a many-core / small-RAM box (16 cores,
#         5.7 GB WSL) running `-j $(nproc)` gets OOM-killed; BUILD_JOB_MB (default 3072) is the per-job budget.
# Use in a DV Makefile:  JOBS ?= $(shell $(TOP_DIR)/tools/build_jobs.sh 2>/dev/null || nproc)
# docker/entrypoint.sh exports JOBS from this in the container (an env/command-line JOBS always wins).
# Prints the integer only; `-v` adds the inputs on stderr.
per_job_mb="${BUILD_JOB_MB:-3072}"
# test hooks (tools/test_build_jobs.sh): point at fake cgroup / meminfo / core count
cg="${BUILD_JOBS_CGROUP:-/sys/fs/cgroup}"; meminfo="${BUILD_JOBS_MEMINFO:-/proc/meminfo}"
n="${BUILD_JOBS_NPROC:-$(nproc 2>/dev/null || echo 2)}"
q="" ; p=""
if [ -r "$cg/cpu.max" ]; then read -r q p < "$cg/cpu.max" || true; fi
if [ -n "$q" ] && [ "$q" != max ] && [ -n "$p" ] && [ "$p" -gt 0 ] 2>/dev/null; then
  c=$(( (q + p - 1) / p )); [ "$c" -lt "$n" ] && n="$c"
fi
m="$(cat "$cg/memory.max" 2>/dev/null || cat "$cg/memory/memory.limit_in_bytes" 2>/dev/null || echo)"
# "max", empty, or an absurd v1 "unlimited" value (>= 1 TiB) -> fall back to MemAvailable
if ! [ "$m" -gt 0 ] 2>/dev/null || [ "$m" -ge 1099511627776 ] 2>/dev/null; then
  m="$(awk '/^MemAvailable:/{printf "%d", $2*1024}' "$meminfo" 2>/dev/null || echo)"
fi
if [ "$m" -gt 0 ] 2>/dev/null; then
  k=$(( m / (per_job_mb * 1048576) )); [ "$k" -lt "$n" ] && n="$k"
fi
[ "$n" -lt 1 ] && n=1
[ "${1:-}" = "-v" ] && echo "build_jobs: cpus(nproc=${BUILD_JOBS_NPROC:-$(nproc 2>/dev/null)}, cpu.max='${q:-} ${p:-}') mem_bytes=${m:-?} per_job_mb=$per_job_mb -> $n" >&2
echo "$n"
