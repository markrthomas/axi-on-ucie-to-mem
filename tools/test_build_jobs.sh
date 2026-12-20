#!/bin/sh
# tools/test_build_jobs.sh - table test for tools/build_jobs.sh (fake cgroup/meminfo/nproc). Exit 1 on mismatch.
here="$(cd "$(dirname "$0")" && pwd)"; t="$(mktemp -d)"; trap 'rm -rf "$t"' EXIT; fail=0
# case: name | nproc | cpu.max ("" = none) | memory.max ("" = none) | MemAvailable kB | expected
while IFS='|' read -r name np cpu mem avail want; do
  [ -z "$name" ] && continue
  d="$t/$name"; mkdir -p "$d"
  [ -n "$cpu" ] && echo "$cpu" > "$d/cpu.max"
  [ -n "$mem" ] && echo "$mem" > "$d/memory.max"
  echo "MemAvailable:   $avail kB" > "$d/meminfo"
  got="$(BUILD_JOBS_CGROUP="$d" BUILD_JOBS_MEMINFO="$d/meminfo" BUILD_JOBS_NPROC="$np" sh "$here/build_jobs.sh")"
  [ "$got" = "$want" ] && r=ok || { r="FAIL (want $want)"; fail=1; }
  printf '%-34s -> %s %s\n' "$name" "$got" "$r"
done <<'CASES'
wsl-16core-5.7GB-free|16|||5800000|1
workstation-16core-30GB-free|16|||30000000|9
railway-2vcpu-quota-8GB|32|200000 100000|8000000000|60000000|2
railway-8vcpu-quota-8GB|32|800000 100000|8000000000|60000000|2
railway-8vcpu-quota-32GB|32|800000 100000|34359738368|60000000|8
ci-2core-no-cgroup-7GB|2|max 100000|max|7000000|2
tiny-1GB|8|||1000000|1
cgroup-v1-unlimited-falls-back|8||9223372036854771712|12000000|3
CASES
exit "$fail"
