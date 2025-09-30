#!/usr/bin/env bash
set -Eeuo pipefail

usage() {
  cat <<'USAGE'
Run WolfAgents-aligned agent on a set of GitHub Issues.

Inputs:
  --repo <owner/name>            Target repository
  --state <file>                 Orchestrator state (default: orchestrator-state.json)
  --filter <regex>               Only issues whose title matches regex
  --dry-run                      Plan only, no writes

Env:
  WOLFAGENTS_DIR                 Default ../WolfAgents
  AGENT_CODEX_BIN                Agent binary for codex (default: ./bin/codex-stub)
  AGENT_CLAUDE_BIN               Agent binary for claude (default: ./bin/claude-code-stub)
USAGE
}

require_cmd(){ command -v "$1" >/dev/null 2>&1 || { echo "missing: $1" >&2; exit 1; }; }

REPO=""; STATE="orchestrator-state.json"; FILTER=""; DRY_RUN="false"
while [[ $# -gt 0 ]]; do
  case "$1" in
    --repo) REPO="$2"; shift 2;;
    --state) STATE="$2"; shift 2;;
    --filter) FILTER="$2"; shift 2;;
    --dry-run) DRY_RUN="true"; shift 1;;
    -h|--help) usage; exit 0;;
    *) echo "unknown flag: $1" >&2; usage; exit 2;;
  esac
done

if [[ -z "$REPO" ]]; then echo "--repo required" >&2; exit 2; fi
require_cmd gh; require_cmd jq

if [[ ! -f "$STATE" ]]; then
  if [[ -f "$(pwd)/orchestrator-state.json" ]]; then STATE="$(pwd)/orchestrator-state.json"; else
    echo "state not found: $STATE" >&2; exit 2; fi
fi

AGENT_CODEX_BIN="${AGENT_CODEX_BIN:-$(pwd)/bin/codex-stub}"
AGENT_CLAUDE_BIN="${AGENT_CLAUDE_BIN:-$(pwd)/bin/claude-code-stub}"
WOLF_ENGINE="$(pwd)/wolf-prompt-engine.sh"
[[ -x "$WOLF_ENGINE" ]] || chmod +x "$WOLF_ENGINE" 2>/dev/null || true

select_jq='. as $s | to_entries | map(select(.value.agent_response_id != "" and (.value.issue_number|type=="number")))'
if [[ -n "$FILTER" ]]; then
  items=$(jq -c --arg re "$FILTER" "$select_jq | map(select(.value.title | test(\$re))) | .[]" "$STATE")
  total=$(jq -r --arg re "$FILTER" "$select_jq | map(select(.value.title | test(\$re))) | length" "$STATE")
else
  items=$(jq -c "$select_jq | .[]" "$STATE")
  total=$(jq -r "$select_jq | length" "$STATE")
fi
if [[ -z "$items" ]]; then echo "No matching issues in state"; exit 0; fi

echo "[INFO] Starting Wolf runs for $total issue(s)"

while IFS= read -r item; do
  issue=$(printf '%s' "$item" | jq -r '.value.issue_number')
  agent=$(printf '%s' "$item" | jq -r '.value.agent')
  title=$(printf '%s' "$item" | jq -r '.value.title')
  echo "[INFO] Issue #$issue ($agent): $title"
  if [[ "$DRY_RUN" == "true" ]]; then
    echo "[DRY-RUN] Would claim issue, create branch, generate prompt, and run $agent"
    continue
  fi

  gh issue edit "$issue" --repo "$REPO" --add-label codex:in-progress >/dev/null || true
  gh issue comment "$issue" --repo "$REPO" --body "Wolf run starting (auto)." >/dev/null || true

  workdir=20 20 12 61 79 80 81 98 33 100 204 250 395 398 399 400 701mktemp -d -t wolf-issue)
  CLEANUPS+=("")
  trap '[ -n "${workdir:-}" ] && rm -rf "$workdir" || true' EXIT
  gh repo clone "$REPO" "$workdir/repo" >/dev/null 2>&1
  pushd "$workdir/repo" >/dev/null
  git checkout -q main 2>/dev/null || git checkout -q -B main
  git pull --ff-only || true
  body=$(gh issue view "$issue" --repo "$REPO" --json body | jq -r '.body // ""')
  branch=$(printf '%s\n' "$body" | sed -n 's/^.*\b[Bb]ranch\s*:\s*\([^ ]\+\).*/\1/p' | head -n1)
  if [[ -z "$branch" ]]; then
    safe=$(gh issue view "$issue" --repo "$REPO" --json title | jq -r '.title' | tr '[:upper:]' '[:lower:]' | sed 's/[^a-z0-9]+/-/g; s/[^a-z0-9-]/-/g; s/--\+/-/g; s/^-\|-$//g')
    branch="issue-${issue}-${safe:0:40}"
  fi
  git switch -c "$branch" >/dev/null 2>&1 || git checkout -B "$branch"
  popd >/dev/null

  prompt="$workdir/prompt-wolf.txt"
  "$WOLF_ENGINE" --repo "$REPO" --issue "$issue" --role coder-agent --out "$prompt" --wolf "${WOLFAGENTS_DIR:-../WolfAgents}"

  if [[ "$agent" == "claude" ]]; then BIN="$AGENT_CLAUDE_BIN"; else BIN="$AGENT_CODEX_BIN"; fi
  echo "[INFO] Running $agent with prompt=$prompt"
  "$BIN" run --non-interactive --cwd "$workdir/repo" --prompt-file "$prompt" || true

  (cd "$workdir/repo" && if [[ -n "$(git status --porcelain)" ]]; then git add -A && git -c user.name="wolf-bot" -c user.email="bot@users.noreply.github.com" commit -m "wolf: initial work for issue #$issue [skip ci]" && git push origin HEAD || true; fi)

  gh issue edit "$issue" --repo "$REPO" --remove-label codex:in-progress --add-label codex:done >/dev/null || true
  gh issue comment "$issue" --repo "$REPO" --body "Wolf run completed. Branch: \`$branch\`." >/dev/null || true

done <<< "$items"

echo "[INFO] Completed Wolf runs."
