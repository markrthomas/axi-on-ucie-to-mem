#!/usr/bin/env python3
"""docker/swarm_progress.py - live progress for a headless swarm run.  [swarm-kit: shared file, do not fork per repo]

    claude -p ... --output-format stream-json --verbose | python3 docker/swarm_progress.py RESULT.json STREAM.jsonl

Reads Claude Code's stream-json events on stdin and
  * prints one short line per tool call (and per sub-agent dispatch), so a Railway / Actions log shows what the
    swarm is doing instead of nothing until the very end;
  * keeps every raw event in STREAM.jsonl (for debugging a stuck or odd run);
  * writes the final `result` event to RESULT.json - the same object `--output-format json` used to print, which
    docker/swarm.sh turns into docker/last-run-metrics.json.  No result event (killed, timed out) -> RESULT.json
    is left empty and swarm.sh records the run without usage numbers.
Never fails the run: malformed lines are kept in STREAM.jsonl and skipped.
"""
import json
import sys
import time

MAX = 150


def short(v, n=MAX):
    s = " ".join(str(v).split())
    return s if len(s) <= n else s[: n - 1] + "…"


def describe(name, inp):
    if not isinstance(inp, dict):
        return name
    if name == "Bash":
        return f"$ {short(inp.get('command', ''))}"
    if name in ("Agent", "Task"):
        return f"dispatch {inp.get('subagent_type') or inp.get('agent') or 'agent'}: {short(inp.get('description', ''), 90)}"
    for key in ("file_path", "path", "pattern", "url"):
        if key in inp:
            return f"{name} {short(inp[key], 120)}"
    return name


def main():
    result_path, stream_path = sys.argv[1], sys.argv[2]
    t0 = time.time()
    agents = {}            # tool_use id of an Agent/Task dispatch -> sub-agent label, to tag that sub-agent's calls
    result = None
    with open(stream_path, "w") as raw:
        for line in sys.stdin:
            raw.write(line)
            raw.flush()
            try:
                ev = json.loads(line)
            except ValueError:
                continue
            kind = ev.get("type")
            stamp = time.strftime("%H:%M:%S", time.gmtime())
            if kind == "system" and ev.get("subtype") == "init":
                print(f"[swarm {stamp}] session started: model {ev.get('model', '?')}, "
                      f"{len(ev.get('tools') or [])} tools, agents: {', '.join(ev.get('agents') or []) or '-'}", flush=True)
            elif kind == "assistant":
                parent = ev.get("parent_tool_use_id")
                who = agents.get(parent, "sub-agent") if parent else "manager"
                for block in (ev.get("message") or {}).get("content") or []:
                    if block.get("type") != "tool_use":
                        continue
                    name, inp = block.get("name", "?"), block.get("input") or {}
                    if name in ("Agent", "Task"):
                        agents[block.get("id")] = inp.get("subagent_type") or inp.get("agent") or "agent"
                    print(f"[swarm {stamp}] {who}: {describe(name, inp)}", flush=True)
            elif kind == "result":
                result = ev
                mins = (time.time() - t0) / 60
                print(f"[swarm {stamp}] session ended: {ev.get('subtype', '?')} after {mins:.1f} min, "
                      f"{ev.get('num_turns', '?')} turns", flush=True)
    with open(result_path, "w") as f:
        if result is not None:
            json.dump(result, f)


if __name__ == "__main__":
    main()
