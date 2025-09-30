#!/usr/bin/env bash
set -Eeuo pipefail

usage() {
  cat <<'USAGE'
Orchestrate issue creation via agent CLIs (Codex/Claude).

Inputs:
  --repo <owner/name>                 GitHub repository where to create issues
  --input <tasks.json>                JSON array: [{"title":"...","description":"..."}, ...]
  --mode <alternate|codex|claude>     Agent assignment policy (default: alternate)
  --state <state.json>                State file to record the map (default: orchestrator-state.json)
  --dry-run                           Do not create issues; simulate and record plan

Env/flags:
  AGENT_CODEX_BIN                     Path to Codex agent CLI (default: ./bin/codex-stub)
  AGENT_CLAUDE_BIN                    Path to Claude agent CLI (default: ./bin/claude-code-stub)

Task Map Fields:
  id, task_index, agent, title, verify_attempted, verify_failed, issue_number, issue_url
USAGE
}

require_cmd() { command -v "$1" >/dev/null 2>&1 || { echo "missing: $1" >&2; exit 1; }; }

REPO=""
INPUT=""
MODE="alternate"
STATE_FILE="orchestrator-state.json"
DRY_RUN="false"

while [[ $# -gt 0 ]]; do
  case "$1" in
    --repo) REPO="$2"; shift 2;;
    --input) INPUT="$2"; shift 2;;
    --mode) MODE="$2"; shift 2;;
    --state) STATE_FILE="$2"; shift 2;;
    --dry-run) DRY_RUN="true"; shift 1;;
    -h|--help) usage; exit 0;;
    *) echo "unknown flag: $1" >&2; usage; exit 2;;
  esac
done

if [[ -z "$REPO" || -z "$INPUT" ]]; then
  echo "--repo and --input are required" >&2
  usage
  exit 2
fi

require_cmd jq
require_cmd gh

# Defaults to local bin in current directory
AGENT_CODEX_BIN="${AGENT_CODEX_BIN:-$(pwd)/bin/codex-stub}"
AGENT_CLAUDE_BIN="${AGENT_CLAUDE_BIN:-$(pwd)/bin/claude-code-stub}"

if [[ ! -f "$INPUT" ]]; then
  echo "input file not found: $INPUT" >&2
  exit 2
fi

init_state() {
  if [[ ! -f "$STATE_FILE" ]]; then
    echo "{}" > "$STATE_FILE"
  fi
}

save_entry() {
  local id="$1" entry_json="$2"
  tmp=$(mktemp)
  jq --arg id "$id" --argjson entry "$entry_json" '.[$id] = $entry' "$STATE_FILE" > "$tmp"
  mv "$tmp" "$STATE_FILE"
}

verify_issue() {
  local id="$1"
  gh issue list --repo "$REPO" --search "$id" --json number,title,url,state,updatedAt -L 100 2>/dev/null \
    | jq -c '.[0] // {}'
}

count=$(jq 'length' "$INPUT")
if (( count == 0 )); then
  echo "no tasks in $INPUT" >&2
  exit 0
fi

init_state

echo "[INFO] Starting orchestration for $count task(s) -> $REPO"

idx=0
jq -c '.[]' "$INPUT" | while IFS= read -r item; do
  idx=$((idx+1))
  title=$(echo "$item" | jq -r '.title')
  desc=$(echo "$item" | jq -r '.description')

  case "$MODE" in
    codex) agent="codex";;
    claude) agent="claude";;
    alternate) if (( idx % 2 == 0 )); then agent="claude"; else agent="codex"; fi;;
    *) agent="codex";;
  esac

  id=$(printf "ISS-%s-%04d" "$(date +%Y%m%d%H%M%S)" "$idx")
  body="$desc

Orchestrator-ID: $id"

  echo "[INFO] Task #$idx -> agent=$agent id=$id title='$title'"

  if [[ "$agent" == "codex" ]]; then
    BIN="$AGENT_CODEX_BIN"
  else
    BIN="$AGENT_CLAUDE_BIN"
  fi

  resp_id=""
  if [[ "$DRY_RUN" == "true" ]]; then
    echo "[DRY-RUN] Would invoke $agent to create issue in $REPO"
  else
    set +e
    out=$("$BIN" create-issue --repo "$REPO" --title "$title" --body "$body" --id "$id" 2>&1)
    rc=$?
    set -e
    if (( rc != 0 )); then
      echo "[ERROR] Agent $agent failed to create issue for id=$id; output:" >&2
      echo "$out" >&2
    fi
    resp_id=$(printf '%s' "$out" | sed -n 's/^AGENT_RESPONSE_ID: \(.*\)$/\1/p' | head -n1)
    echo "$out" | sed 's/^/[AGENT]/'
  fi

  verify_attempted=false
  verify_failed=true
  issue_number=null
  issue_url=null

  if [[ "$DRY_RUN" != "true" ]]; then
    verify_attempted=true
    info=$(verify_issue "$id")
    if [[ -n "$info" && "$info" != "{}" ]]; then
      verify_failed=false
      issue_number=$(echo "$info" | jq -r '.number')
      issue_url=$(echo "$info" | jq -r '.url')
      echo "[INFO] Verified: issue #$issue_number -> $issue_url"
    else
      echo "[WARN] Verification failed for id=$id"
      verify_failed=true
    fi
  fi

  entry=$(jq -n \
    --arg id "$id" \
    --arg agent "$agent" \
    --arg title "$title" \
    --arg resp_id "$resp_id" \
    --argjson idx "$idx" \
    --argjson verify_attempted "$verify_attempted" \
    --argjson verify_failed "$verify_failed" \
    --argjson issue_number "$issue_number" \
    --arg issue_url "$issue_url" '{
      id:$id, task_index:$idx, agent:$agent, title:$title,
      agent_response_id:$resp_id,
      verify_attempted:$verify_attempted, verify_failed:$verify_failed,
      issue_number:$issue_number, issue_url:$issue_url
    }')
  save_entry "$id" "$entry"

done

echo "[INFO] Done. State: $STATE_FILE"
