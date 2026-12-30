#!/usr/bin/env bash
# docker/swarm.sh — run the Claude Code agent swarm on this repo.  [swarm-kit: shared file, do not fork per repo;
#   repo specifics come from .claude/swarm.env - see markrthomas/dv-swarm-kit]
#
#   docker/swarm.sh [--dry-run] [--task FILE | --prompt TEXT] [--model MODEL] [--agent NAME|none]
#
# Runs Claude Code non-interactively (-p) and NON-bare, so the project's
# .claude/agents/ definitions are discoverable; the task (default
# docker/swarm-task.md) tells the manager what to dispatch. The top-level session runs AS the
# manager agent (--agent; default swarm-manager, rr-manager for rr-swarm-task.md), so it keeps the
# Agent tool and can dispatch workers (sub-agents cannot spawn sub-agents). Bash is NOT in
# --allowedTools: only the commands in .claude/settings.json's allow list run headless, and its
# deny rules (force-push, push to main, ...) always apply. Add a pattern there if a worker needs more.
# Needs: `claude` on PATH (npm i -g @anthropic-ai/claude-code; the image has it
# when built with --build-arg WITH_CLAUDE=1), a credential in the environment -
# CLAUDE_CODE_OAUTH_TOKEN (what the Railway service uses; the Claude Code CLI reads it
# itself) or ANTHROPIC_API_KEY (or another provider via ANTHROPIC_BASE_URL +
# ANTHROPIC_AUTH_TOKEN, e.g. an Anthropic-compatible endpoint) - never put it in the
# repo or the image: set it as a Railway service variable / GitHub secret; and optionally GITHUB_TOKEN so it can push a
# branch / open a draft PR.  A human merges.
# Writes docker/last-run-metrics.json (tokens per model, from the CLI's result
# event) for metrics/collect.py.  Per-agent token split is not available from
# the CLI output, so the agent column is recorded as "all".
# Run-time behaviour (v0.9.0):
#   SWARM_TIMEOUT (default 4h; `timeout` syntax, 0 = none) stops a stuck session; the run still reports.
#   Progress: the CLI streams events (stream-json); docker/swarm_progress.py prints one line per tool call /
#     sub-agent dispatch, keeps the raw stream in docker/last-run-stream.jsonl.
#   Report: on EVERY exit (clean, failed, timed out, crashed) a `swarm-report` repository_dispatch carries the
#     result, PR links and the manager's report; .github/workflows/swarm-report.yml comments it on the repo's
#     "Swarm run reports" issue as the Actions bot with an @-mention of the owner (a PR opened with the owner's
#     own token notifies nobody).  Needs GITHUB_TOKEN (Contents write) + GH_REPO; SWARM_NOTIFY=0 turns it off.
#   DUT-fix proposals: branches swarm/*-dutfix-* pushed during the run get their own draft PRs (never merged into
#     the run's branch - an RTL behaviour change is the owner's call).
set -euo pipefail
cd "$(dirname "$0")/.."
# repo profile (PROJECT, DV_ENVS, ...): exported so the agents' Bash sees the same values; env vars win
. docker/profile.sh
PROJECT="${PROJECT:-$(basename "$PWD")}"

task=docker/swarm-task.md
prompt=""
model="${SWARM_MODEL:-}"
agent=""
dry=0
while [ $# -gt 0 ]; do
  case "$1" in
    --dry-run) dry=1 ;;
    --task) task="$2"; shift ;;
    --prompt) prompt="$2"; shift ;;          # one-off task text instead of a task file (entrypoint `agent` mode)
    --model) model="$2"; shift ;;
    --agent) agent="$2"; shift ;;           # `none` = plain session, no manager agent
    *) echo "swarm.sh: unknown arg $1" >&2; exit 2 ;;
  esac
  shift
done
if [ -z "$prompt" ]; then
  [ -f "$task" ] || { echo "swarm.sh: task file $task not found" >&2; exit 2; }
  prompt="$(cat "$task")"; src="$task"
  if [ -z "$agent" ]; then
    case "$task" in *rr-swarm-task*) agent=rr-manager ;; *) agent=swarm-manager ;; esac
  fi
else
  src="--prompt"; agent="${agent:-none}"
fi
if [ "$agent" != none ]; then
  [ -f ".claude/agents/$agent.md" ] || { echo "swarm.sh: agent $agent not found in .claude/agents" >&2; exit 2; }
fi

cmd=(claude -p "$prompt" --output-format stream-json --verbose --permission-mode "${SWARM_PERMISSION_MODE:-acceptEdits}"
     --allowedTools "Read Edit Write Glob Grep Agent")
[ "$agent" != none ] && cmd+=(--agent "$agent")
[ -n "$model" ] && cmd+=(--model "$model")

if [ "$dry" = 1 ]; then
  echo "swarm.sh (dry run): would run in $(pwd) [$PROJECT, envs: ${DV_ENVS:-none}, rr: ${RR_STATUS:-unset}, provider: ${SWARM_MODEL_PROVIDER:-anthropic}]:"
  echo "  claude -p <${#prompt} chars from $src> ${cmd[*]:3}"
  echo "  agents: $(ls .claude/agents/*.md | xargs -n1 basename | tr '\n' ' ')"
  exit 0
fi

home="$PWD"   # where the caller expects docker/last-run-metrics.json (the swarm workflow uploads it from here)
t_start=$(date +%s)
rm -f "$home/docker/last-run-metrics.json"   # a stale one from an earlier run must not be reported as this run's
PR_URLS=""
kind="${kind:-}"; SWARM_BRANCH="${SWARM_BRANCH:-}"

# Report every run to the repo (see the header).  Runs from the EXIT trap, so a crash or a timeout reports too;
# never changes the exit code and never blocks the run.
notify_run() {
  local rc="$1"
  [ -z "${_notified:-}" ] || return 0; _notified=1
  [ "${SWARM_NOTIFY:-1}" != 0 ] || return 0
  local repo="${GH_REPO:-${GITHUB_REPOSITORY:-}}"
  [ -n "${GITHUB_TOKEN:-}" ] && [ -n "$repo" ] || { echo "swarm.sh: no GITHUB_TOKEN/GH_REPO - run report not sent"; return 0; }
  local where=local
  [ -n "${RAILWAY_ENVIRONMENT_NAME:-${RAILWAY_PROJECT_ID:-}}" ] && where=railway
  [ -n "${GITHUB_ACTIONS:-}" ] && where="actions${GITHUB_RUN_ID:+ run $GITHUB_RUN_ID}"
  [ -n "${CODESPACES:-}" ] && where=codespaces
  local metrics="$home/docker/last-run-metrics.json" payload
  payload=$(FAIL_REASON="${FAIL_REASON:-}" DIAG_DIR="$home/docker" python3 - "$metrics" "$rc" "${kind:-unknown}" "${SWARM_BRANCH:-}" "$where" "$PR_URLS" \
                      "$(( $(date +%s) - t_start ))" "$(git rev-parse --short HEAD 2>/dev/null || echo -)" <<'PY'
import json, os, sys
path, rc, kind, branch, where, prs, secs, sha = sys.argv[1:9]
try:
    m = json.load(open(path))
except (OSError, ValueError):
    m = {}
note = os.environ.get("FAIL_REASON") or {"124": "stopped by SWARM_TIMEOUT"}.get(rc, "")
FENCE = "`" * 3


def tail(name, n):
    try:
        lines = open(os.path.join(os.environ.get("DIAG_DIR", "."), name), errors="replace").read().splitlines()
    except OSError:
        return []
    return [l[:300] for l in lines if l.strip()][-n:]


def last_error():
    # the stream's final result event (or an error event) usually names the cause: API error, rate limit, max turns
    for l in reversed(tail("last-run-stream.jsonl", 200)):
        try:
            ev = json.loads(l)
        except ValueError:
            continue
        if isinstance(ev, dict) and (ev.get("type") == "result" or "error" in str(ev.get("type", "")) or ev.get("is_error")):
            keep = {k: ev[k] for k in ("type", "subtype", "is_error", "error", "result", "num_turns", "duration_ms") if k in ev}
            return json.dumps(keep)[:600]
    return ""


report = m.get("result") or "(no manager report)"
if rc != "0":
    # A failed session: append the end of its output, so the cause is on the issue and not only in a Railway log.
    parts = []
    err = last_error()
    if err:
        parts += ["Last result/error event:", "", FENCE, err, FENCE]
    for title, name, n in (("Last progress lines", "last-run-progress.log", 20), ("Last stderr lines", "last-run-stderr.log", 30)):
        t = tail(name, n)
        if t:
            parts += ["", f"{title} ({name}):", "", FENCE, *(x.replace(FENCE, "` ` `") for x in t), FENCE]
    if parts:
        report = report[-1500:] + f"\n\n**Session failed (exit {rc}).**\n\n" + "\n".join(parts)
print(json.dumps({"event_type": "swarm-report", "client_payload": {
    "kind": kind, "branch": branch, "rc": rc, "note": note, "where": where, "sha": sha,
    "prs": " ".join(prs.split()), "minutes": round(int(secs) / 60, 1),
    "cost_usd": m.get("total_cost_usd"), "report": report[-6000:]}}))
PY
) || return 0
  local code
  code=$(printf '%s' "$payload" | curl -sS -o /dev/null -w '%{http_code}' -X POST \
           -H "Authorization: Bearer $GITHUB_TOKEN" -H "Accept: application/vnd.github+json" \
           "https://api.github.com/repos/$repo/dispatches" --data-binary @- 2>/dev/null || echo 000)
  if [ "$code" = 204 ]; then echo "swarm.sh: run report sent (swarm-report dispatch -> 'Swarm run reports' issue)"
  else echo "swarm.sh: run report NOT sent (HTTP $code; needs a GITHUB_TOKEN with Contents write)" >&2; fi
}
trap 'notify_run $?' EXIT   # set before the preflight checks below, so a misconfigured run reports why it stopped

# Preflight.  fail() records the reason for the run report, then exits 2.
FAIL_REASON=""
fail() { FAIL_REASON="$1"; echo "swarm.sh: $1" >&2; exit 2; }
command -v claude >/dev/null || fail "claude CLI not found - build the image with WITH_CLAUDE=1 (Railway: set the variable, then Redeploy, not Restart)"
. docker/provider-env.sh
swarm_resolve_provider || fail "no model credential - set CLAUDE_CODE_OAUTH_TOKEN (or the provider key; see docker/provider-env.sh)"

if [ -n "${GITHUB_TOKEN:-}" ]; then   # lets the swarm push a branch / open a draft PR (gh reads GITHUB_TOKEN itself)
  git config --global url."https://x-access-token:${GITHUB_TOKEN}@github.com/".insteadOf "https://github.com/"
  git config --global user.name  "${GIT_AUTHOR_NAME:-${PROJECT}-swarm}"
  git config --global user.email "${GIT_AUTHOR_EMAIL:-${PROJECT}-swarm@users.noreply.github.com}"
fi


# A checkout mounted into a container is owned by another uid (the CI runner), and git then refuses it as "dubious
# ownership" - which would look exactly like "no .git" below.  Trust this one directory and carry on.
probe="$(git rev-parse --is-inside-work-tree 2>&1 >/dev/null || true)"   # not a pipe: pipefail would mask the match
case "$probe" in *"dubious ownership"*)
  git config --global --add safe.directory "$PWD"
  echo "swarm.sh: trusting $PWD (checkout owned by another uid)" ;;
esac

# An image built from the repo has no .git (e.g. a Railway swarm service), so nothing could be committed or pushed.
# Clone the repo at run time - on the branch being run, not the default branch - and work there instead.
if ! git rev-parse --is-inside-work-tree >/dev/null 2>&1; then
  [ -n "${GITHUB_TOKEN:-}" ] && [ -n "${GH_REPO:-}" ] || {
    echo "swarm.sh: not a git checkout and GITHUB_TOKEN/GH_REPO unset - the swarm could not commit or push" >&2; exit 2; }
  work="${SWARM_WORKDIR:-$HOME/swarm-work}/${PROJECT}"
  rm -rf "$work"; mkdir -p "$(dirname "$work")"
  ref="${SWARM_REF:-${GITHUB_HEAD_REF:-${GITHUB_REF_NAME:-}}}"
  git clone -q --depth 50 ${ref:+--branch "$ref"} "https://github.com/${GH_REPO}.git" "$work"
  echo "swarm.sh: image has no .git - cloned ${GH_REPO}${ref:+@$ref} into $work"
  cd "$work"
fi

# The run's working branch.  Created here, not by the agent: headless approval may refuse branch creation, and the
# swarm must never commit on the default branch.  An existing swarm/* branch (a resumed run, or `--ref swarm/...`)
# is used as is.
case "$src" in *rr-swarm-task*) kind=rr ;; *plan-swarm-task*) kind=plan ;; --prompt) kind=agent ;; *) kind=verify ;; esac
cur="$(git symbolic-ref -q --short HEAD || true)"
case "$cur" in
  swarm/*) SWARM_BRANCH="$cur" ;;
  *) SWARM_BRANCH="swarm/$(date -u +%Y-%m-%d-%H%M)-${kind}${GITHUB_RUN_ID:+-$GITHUB_RUN_ID}"   # time: runs on one day never share a branch
     git switch -q -c "$SWARM_BRANCH" ;;
esac
export SWARM_BRANCH
echo "swarm.sh: working branch $SWARM_BRANCH (from ${cur:-detached HEAD})"
cmd[2]="Your working branch is \`$SWARM_BRANCH\` (docker/swarm.sh created it; you are on it). Commit and push your
integration work there (\`git push -u origin $SWARM_BRANCH\`); worker branches are other swarm/* branches.

${cmd[2]}"

# Headless Claude Code ignores the repo's .claude/settings.json allow list ("this workspace has not been trusted")
# until the trust dialog has been accepted once - which never happens in a fresh container, so every `make` was
# denied.  Running the swarm on this checkout is the trust decision: record it for this exact path only.
python3 - "${CLAUDE_CONFIG_DIR:-$HOME}/.claude.json" "$PWD" <<'TRUST'
import json, os, sys
path, repo = sys.argv[1], sys.argv[2]
try:
    cfg = json.load(open(path))
except (OSError, ValueError):
    cfg = {}
cfg.setdefault("projects", {}).setdefault(repo, {})["hasTrustDialogAccepted"] = True
os.makedirs(os.path.dirname(path) or ".", exist_ok=True)
json.dump(cfg, open(path, "w"), indent=1)
TRUST
echo "swarm.sh: workspace trusted for this headless run: $PWD (the .claude/settings.json allow list applies)"

out=$(mktemp)
rc=0
start_sha=$(git rev-parse HEAD 2>/dev/null || true)
start_epoch=$(date +%s)
dutfix_before="$(git ls-remote --heads origin 'refs/heads/swarm/*-dutfix-*' 2>/dev/null | awk '{print $2}' || true)"
swarm_before="$(git ls-remote --heads origin 'refs/heads/swarm/*' 2>/dev/null | awk '{print $2}' || true)"
tmo="${SWARM_TIMEOUT:-4h}"
echo "swarm.sh: starting the session (time limit ${tmo/#0/none}; progress below, raw stream -> docker/last-run-stream.jsonl)"
set +e
# stderr and the progress lines are also kept (docker/last-run-{stderr,progress}.log) so a failed run's report can
# show the end of its output - a Railway log may be gone by the time anyone looks (axi, 2026-12-30: exit 1, no logs).
: > docker/last-run-stderr.log
if [ "$tmo" = 0 ]; then
  "${cmd[@]}" < /dev/null 2> >(tee docker/last-run-stderr.log >&2) \
    | python3 docker/swarm_progress.py "$out" docker/last-run-stream.jsonl | tee docker/last-run-progress.log
else
  timeout --kill-after=120 "$tmo" "${cmd[@]}" < /dev/null 2> >(tee docker/last-run-stderr.log >&2) \
    | python3 docker/swarm_progress.py "$out" docker/last-run-stream.jsonl | tee docker/last-run-progress.log
fi
rc=${PIPESTATUS[0]}
set -e
[ "$rc" = 124 ] && echo "swarm.sh: the session hit SWARM_TIMEOUT=$tmo and was stopped" >&2
end_sha=$(git rev-parse HEAD 2>/dev/null || true)
python3 - "$out" "$rc" "$start_sha" "$end_sha" "$SWARM_BRANCH" > docker/last-run-metrics.json <<'PY'
import json, sys
path, rc = sys.argv[1], int(sys.argv[2])
start_sha, end_sha, branch = sys.argv[3], sys.argv[4], sys.argv[5]
try:
    d = json.load(open(path))
except Exception:
    d = {}
rows, models = [], {}
for model, u in (d.get("modelUsage") or {}).items():
    tok = sum(u.get(k, 0) for k in ("inputTokens", "outputTokens", "cacheReadInputTokens", "cacheCreationInputTokens"))
    rows.append({"agent": "all", "model": model, "tokens": tok, "status": "PASS" if rc == 0 else "FAIL"})
    models[model] = {"input": u.get("inputTokens", 0), "output": u.get("outputTokens", 0),
                     "cache_read": u.get("cacheReadInputTokens", 0),
                     "cache_creation": u.get("cacheCreationInputTokens", 0), "cost_usd": u.get("costUSD")}
# `models` (per-model token kinds + cost), duration and turns feed metrics/collect.py's AI section (kit v0.5.0)
json.dump({"rc": rc, "agents": rows, "models": models, "total_cost_usd": d.get("total_cost_usd"),
           "duration_ms": d.get("duration_ms"), "num_turns": d.get("num_turns"),
           # the commits this run made (metrics: tokens / cost per changed line, generated vs fixed)
           "start_sha": start_sha, "end_sha": end_sha, "branch": branch,
           "result": (d.get("result") or "")[-4000:]}, sys.stdout, indent=2)
PY
[ "$PWD" != "$home" ] && mkdir -p "$home/docker" && cp -f docker/last-run-metrics.json docker/last-run-stream.jsonl docker/last-run-stderr.log docker/last-run-progress.log "$home/docker/" 2>/dev/null || true
echo "swarm.sh: claude exited $rc; usage -> $home/docker/last-run-metrics.json"

# Open the run's draft PR here, not in the agents: `gh` is not in the headless allow list, so a manager told to
# "open a draft PR" could only push.  Draft only, never merged; a PR-opening problem never changes the exit code.
# SWARM_OPEN_PR=0 turns it off.  In Actions, GITHUB_TOKEN may open PRs only if the repo allows it
# (Settings -> Actions -> General -> "Allow GitHub Actions to create and approve pull requests").
open_pr() {
  [ "${SWARM_OPEN_PR:-1}" != 0 ] || { echo "swarm.sh: SWARM_OPEN_PR=0 - not opening a PR"; return 0; }
  [ -n "${GITHUB_TOKEN:-}" ] || { echo "swarm.sh: no GITHUB_TOKEN - not opening a PR"; return 0; }
  command -v gh >/dev/null || { echo "swarm.sh: gh not installed - not opening a PR"; return 0; }
  local base n url bf
  base="$(gh repo view ${GH_REPO:+"$GH_REPO"} --json defaultBranchRef -q .defaultBranchRef.name 2>/dev/null || true)"
  base="${base:-main}"
  git fetch -q origin "$base" 2>/dev/null || { echo "swarm.sh: cannot fetch origin/$base - not opening a PR"; return 0; }
  # checkpoint committed work the agents did not push (never uncommitted files; a non-fast-forward just fails)
  if [ "$(git rev-list --count "origin/$base..HEAD" 2>/dev/null || echo 0)" -gt 0 ]; then
    git push -q -u origin "$SWARM_BRANCH" 2>/dev/null || echo "swarm.sh: did not push $SWARM_BRANCH from here (already pushed or diverged)"
  fi
  git fetch -q origin "$SWARM_BRANCH" 2>/dev/null || { echo "swarm.sh: $SWARM_BRANCH was never pushed - no PR (nothing to review)"; return 0; }
  n="$(git rev-list --count "origin/$base..FETCH_HEAD" 2>/dev/null || echo 0)"
  [ "$n" -gt 0 ] || { echo "swarm.sh: $SWARM_BRANCH has no commits beyond $base - no PR"; return 0; }
  # Workers commit their status-board files (tools/swarm/board.py) to the branch; a clean run that changed nothing
  # else is not worth a PR (the run report still goes out).  Board dir = $RR_DIR/board (board.py's default dv/random).
  local board="${RR_DIR:-dv/random}/board/" other
  other="$(git diff --name-only "origin/$base...FETCH_HEAD" 2>/dev/null | grep -v "^${board}" || true)"
  [ -n "$other" ] || { echo "swarm.sh: $SWARM_BRANCH only updated status-board files ($board) - no PR (see the run report)"; return 0; }
  url="$(gh pr list ${GH_REPO:+--repo "$GH_REPO"} --head "$SWARM_BRANCH" --state open --json url -q '.[0].url' 2>/dev/null || true)"
  if [ -n "$url" ]; then echo "swarm.sh: PR already open: $url"; PR_URLS="$PR_URLS $url"; return 0; fi
  bf="$(mktemp)"
  {
    echo "Swarm run (\`$kind\`, claude exit $rc) on \`$SWARM_BRANCH\`: $n commit(s) beyond \`$base\`. Draft - review before merging."
    [ -n "${GITHUB_RUN_ID:-}" ] && [ -n "${GH_REPO:-}" ] && echo "Run: https://github.com/$GH_REPO/actions/runs/$GITHUB_RUN_ID"
    echo; echo "## Manager report (last 4000 chars)"; echo
    python3 -c 'import json,sys; print(json.load(open(sys.argv[1])).get("result") or "(no report)")' docker/last-run-metrics.json 2>/dev/null || echo "(no report)"
    echo; echo "---"; echo "🤖 Generated with [Claude Code](https://claude.com/claude-code) (dv-swarm-kit \`docker/swarm.sh\`)"
  } > "$bf"
  if url="$(gh pr create ${GH_REPO:+--repo "$GH_REPO"} --draft --base "$base" --head "$SWARM_BRANCH" \
              --title "swarm ($kind): $SWARM_BRANCH" --body-file "$bf" 2>"$bf.err")"; then
    echo "swarm.sh: opened draft PR $url"; PR_URLS="$PR_URLS $url"
  else
    echo "swarm.sh: could not open the PR: $(cat "$bf.err")" >&2
    echo "swarm.sh:   open it by hand: https://github.com/${GH_REPO:-<owner/repo>}/compare/$base...$SWARM_BRANCH" >&2
  fi
  rm -f "$bf" "$bf.err"
}
open_pr || true

# DUT-fix proposals (rr-debugger pushes a proposed RTL fix to swarm/<date>-dutfix-<cluster>, never into the run's
# branch): one draft PR each, labelled as a proposal.  Only branches that appeared during this run.
open_dutfix_prs() {
  [ "${SWARM_OPEN_PR:-1}" != 0 ] && [ -n "${GITHUB_TOKEN:-}" ] && command -v gh >/dev/null || return 0
  local base b url bf
  base="$(gh repo view ${GH_REPO:+"$GH_REPO"} --json defaultBranchRef -q .defaultBranchRef.name 2>/dev/null || echo main)"
  for b in $(git ls-remote --heads origin 'refs/heads/swarm/*-dutfix-*' 2>/dev/null | awk '{print $2}'); do
    printf '%s\n' "$dutfix_before" | grep -qxF "$b" && continue
    b="${b#refs/heads/}"
    url="$(gh pr list ${GH_REPO:+--repo "$GH_REPO"} --head "$b" --state open --json url -q '.[0].url' 2>/dev/null || true)"
    if [ -z "$url" ]; then
      bf="$(mktemp)"
      git fetch -q origin "$b" 2>/dev/null || continue
      {
        echo "**Proposed DUT fix - the owner's call. Not merged into the run's branch; review it like any RTL change.**"
        echo; echo "From swarm run \`$SWARM_BRANCH\` (\`$kind\`). The branch's commits:"; echo
        git log --format='### %s%n%n%b' "origin/$base..FETCH_HEAD" 2>/dev/null | head -c 6000
        echo; echo "---"; echo "🤖 Generated with [Claude Code](https://claude.com/claude-code) (dv-swarm-kit \`docker/swarm.sh\`)"
      } > "$bf"
      url="$(gh pr create ${GH_REPO:+--repo "$GH_REPO"} --draft --base "$base" --head "$b" \
               --title "swarm (DUT fix proposal): $b" --body-file "$bf" 2>/dev/null || true)"
      rm -f "$bf"
    fi
    [ -n "$url" ] && { echo "swarm.sh: DUT-fix proposal PR: $url"; PR_URLS="$PR_URLS $url"; }
  done
}
open_dutfix_prs || true

# Safety net for a manager that forgets to merge a worker branch (ucie2, 2026-12-29: the bootstrap lived only on
# swarm/<date>-rr-bootstrap while the run branch had no commits).  Any swarm/* branch pushed during this run - not the
# run branch, not a dutfix branch - with commits the run branch lacks and changes outside the status board gets
# its own draft PR, so no worker's work is stranded.
open_unmerged_worker_prs() {
  [ "${SWARM_OPEN_PR:-1}" != 0 ] && [ -n "${GITHUB_TOKEN:-}" ] && command -v gh >/dev/null || return 0
  local base b url bf other board="${RR_DIR:-dv/random}/board/"
  base="$(gh repo view ${GH_REPO:+"$GH_REPO"} --json defaultBranchRef -q .defaultBranchRef.name 2>/dev/null || echo main)"
  git fetch -q origin "$base" "$SWARM_BRANCH" 2>/dev/null || true
  for b in $(git ls-remote --heads origin 'refs/heads/swarm/*' 2>/dev/null | awk '{print $2}'); do
    printf '%s\n' "$swarm_before" | grep -qxF "$b" && continue
    b="${b#refs/heads/}"
    case "$b" in "$SWARM_BRANCH"|*-dutfix-*) continue ;; esac
    git fetch -q origin "$b" 2>/dev/null || continue
    # commits the run branch (or, if it was never pushed, the base) does not already contain
    local into="origin/$SWARM_BRANCH"; git rev-parse -q --verify "$into" >/dev/null || into="origin/$base"
    [ -n "$(git rev-list "$into..FETCH_HEAD" 2>/dev/null | head -1)" ] || continue
    other="$(git diff --name-only "origin/$base...FETCH_HEAD" 2>/dev/null | grep -v "^${board}" || true)"
    [ -n "$other" ] || continue
    url="$(gh pr list ${GH_REPO:+--repo "$GH_REPO"} --head "$b" --state open --json url -q '.[0].url' 2>/dev/null || true)"
    if [ -z "$url" ]; then
      bf="$(mktemp)"
      {
        echo "**Worker branch not merged into the run branch \`$SWARM_BRANCH\`** - opened by \`docker/swarm.sh\` so the work is not stranded. Check the run report before merging."
        echo; git log --format='### %s%n%n%b' "origin/$base..FETCH_HEAD" 2>/dev/null | head -c 6000
        echo; echo "---"; echo "🤖 Generated with [Claude Code](https://claude.com/claude-code) (dv-swarm-kit \`docker/swarm.sh\`)"
      } > "$bf"
      url="$(gh pr create ${GH_REPO:+--repo "$GH_REPO"} --draft --base "$base" --head "$b" \
               --title "swarm (unmerged worker branch): $b" --body-file "$bf" 2>/dev/null || true)"
      rm -f "$bf"
    fi
    [ -n "$url" ] && { echo "swarm.sh: unmerged worker branch PR: $url"; PR_URLS="$PR_URLS $url"; }
  done
}
open_unmerged_worker_prs || true

# Record the run in the DV metrics (METRICS=yes).  Done here, not by the manager: the rr task's "make metrics at
# the end" step was skipped (tilelink, 2026-12-30), and only now does docker/last-run-metrics.json (tokens, cost,
# changed lines) exist.  Light by design - nothing is re-run or re-timed for a number: collect.py without --run
# records the AI rows + repo artifacts (--no-synth: the batch service measures design metrics), then the newest
# random-regression run of this session is added (make rr-metrics), then the dashboard.  Published to metrics-data
# on Railway (GITHUB_TOKEN set) or with PUBLISH_METRICS=1.  SWARM_METRICS=0 turns it off.  Never changes the exit code.
record_metrics() {
  [ "${METRICS:-no}" = yes ] && [ "${SWARM_METRICS:-1}" != 0 ] || return 0
  # Swarm A (verify) runs the full `make metrics` itself as part of its task; only the rr swarm is recorded here.
  [ "${kind:-}" = rr ] || return 0
  [ -f metrics/collect.py ] || { echo "swarm.sh: METRICS=yes but metrics/collect.py is missing - not recorded"; return 0; }
  local rrd newest pub
  echo "swarm.sh: recording the run in metrics/metrics.db"
  timeout 20m python3 metrics/collect.py --trigger swarm --no-synth --quiet \
      --note "swarm ${kind:-run} ${SWARM_BRANCH} (claude exit $rc)" || echo "swarm.sh: metrics collection reported a FAIL row or an error (see above)"
  rrd="${RR_DIR:-dv/random}/runs"
  newest="$(find "$rrd" -mindepth 1 -maxdepth 1 -type d -newermt "@$start_epoch" 2>/dev/null | sort | tail -1)"
  if [ -n "$newest" ]; then
    timeout 20m make --no-print-directory rr-metrics RUN="$newest" || echo "swarm.sh: rr-metrics failed for $newest"
  else
    make --no-print-directory dashboard || true
  fi
  pub="${PUBLISH_METRICS-}"
  if [ "$pub" = 1 ] || { [ -z "${PUBLISH_METRICS+x}" ] && [ -n "${RAILWAY_ENVIRONMENT:-${RAILWAY_ENVIRONMENT_NAME:-}}" ]; }; then
    docker/publish_metrics.sh "$rc" || echo "swarm.sh: WARNING: publishing the metrics failed (see above)"
  else
    echo "swarm.sh: metrics recorded locally (publish: on Railway or PUBLISH_METRICS=1)"
  fi
}
record_metrics || true

# the manager's final report, in the job log too (the artifact holds the same text plus token usage)
echo "===== swarm report (last 4000 chars) ====="
python3 -c 'import json,sys; print(json.load(open(sys.argv[1])).get("result") or "(no result - see the claude output above)")' docker/last-run-metrics.json || true
exit "$rc"
