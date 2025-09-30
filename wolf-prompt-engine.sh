#!/usr/bin/env bash
set -Eeuo pipefail

usage() {
  cat <<'USAGE'
wolf-prompt-engine: Compose verbose WolfAgents-aligned prompts from Issues.

Inputs:
  --repo <owner/name>             GitHub repository
  --issue <number>                Single issue number
  --open                          All open issues
  --range <start> <stop>          Inclusive range of issue numbers
  --role <id>                     Wolf role id (default: coder-agent)
  --out <file>                    Output file (single issue only)
  --out-dir <dir>                 Output directory for multiple issues (default: prompts)
  --wolf <dir>                    WolfAgents dir (default: ../WolfAgents)
USAGE
}

require_cmd() { command -v "$1" >/dev/null 2>&1 || { echo "missing: $1" >&2; exit 1; }; }

REPO=""; ROLE="coder-agent"; OUT=""; OUT_DIR=""; WOLF="${WOLFAGENTS_DIR:-../WolfAgents}"
MODE=""; RANGE_START=""; RANGE_STOP=""; ISSUE=""

while [[ $# -gt 0 ]]; do
  case "$1" in
    --repo) REPO="$2"; shift 2;;
    --issue) ISSUE="$2"; MODE="single"; shift 2;;
    --open) MODE="open"; shift 1;;
    --range) RANGE_START="$2"; RANGE_STOP="$3"; MODE="range"; shift 3;;
    --role) ROLE="$2"; shift 2;;
    --out) OUT="$2"; shift 2;;
    --out-dir) OUT_DIR="$2"; shift 2;;
    --wolf) WOLF="$2"; shift 2;;
    -h|--help) usage; exit 0;;
    *) echo "unknown flag: $1" >&2; usage; exit 2;;
  esac
done

if [[ -z "$REPO" ]]; then echo "--repo is required" >&2; usage; exit 2; fi
if [[ -z "$MODE" ]]; then echo "one of --issue, --open, or --range is required" >&2; usage; exit 2; fi
require_cmd gh

ROLE_CARD="$WOLF/agents/roles/$ROLE/role-card.md"
IDENTITY="$WOLF/agents/instructions/global/identity-heartbeat.md"
WOLF8="$WOLF/agents/instructions/global/eight-phase-methodology.md"
LABELS="$WOLF/agents/instructions/global/labels.md"
JOURNAL="$WOLF/agents/instructions/global/journaling.md"
ROLESWITCH="$WOLF/agents/instructions/global/role-switching.md"
if [[ ! -f "$ROLESWITCH" ]]; then ROLESWITCH="$WOLF/docs/guides/role-switching.md"; fi
REPORT="$WOLF/agents/instructions/global/report-template.md"
for f in "$ROLE_CARD" "$IDENTITY" "$WOLF8" "$LABELS" "$JOURNAL" "$ROLESWITCH" "$REPORT"; do
  [[ -f "$f" ]] || { echo "missing Wolf file: $f" >&2; exit 2; }
done

emit_prompt() {
  local iss="$1" out="$2"
  local ISSUE_JSON TITLE BODY URL
  ISSUE_JSON=$(gh issue view "$iss" --repo "$REPO" --json number,title,body,url,labels,author,createdAt 2>/dev/null)
  TITLE=$(echo "$ISSUE_JSON" | jq -r '.title')
  BODY=$(echo "$ISSUE_JSON" | jq -r '.body // ""')
  URL=$(echo "$ISSUE_JSON" | jq -r '.url')
  mkdir -p "$(dirname "$out")"
  {
    echo "System: You are a Wolf Agent executing role '$ROLE'."
    echo "Follow role identity and global overlays. Keep identity heartbeat and the Wolf‑8 phases."
    echo
    echo "# Role Card ($ROLE)"; sed 's/^/> /' "$ROLE_CARD"; echo
    echo "# Global Overlays"
    echo "## Identity Heartbeat"; sed 's/^/> /' "$IDENTITY"; echo
    echo "## Wolf‑8 Methodology"; sed 's/^/> /' "$WOLF8"; echo
    echo "## Labels Policy"; sed 's/^/> /' "$LABELS"; echo
    echo "## Journaling"; sed 's/^/> /' "$JOURNAL"; echo
    echo "## Role Switching"; sed 's/^/> /' "$ROLESWITCH"; echo
    echo "## Report Template (reference)"; sed 's/^/> /' "$REPORT"; echo
    echo
    echo "# Task Context"
    echo "Issue: #$iss — $TITLE"; echo "URL: $URL"; echo "Raw Description:"; echo '```'; echo "$BODY"; echo '```'; echo
    cat <<'OPS'
# Operating Instructions
1) Sync repo: checkout main; pull --ff-only; create branch per spec in the Issue.
2) Implement minimal, testable increments; keep scope to Acceptance Criteria.
3) Use fixtures only in CI (no live network). Keep deterministic outputs.
4) Lint/typecheck/test locally; produce a small PR; include: Fixes #<issue>, ADR, Journal, Output Summary.
5) Apply Wolf labels per policy; keep journals and report template current.
6) Do not merge; rely on orchestrator for gating and merge.
OPS
  } > "$out"
  echo "[wolf-prompt-engine] Wrote prompt: $out"
}

issues=()
case "$MODE" in
  single)
    issues=("$ISSUE")
    ;;
  open)
    while IFS= read -r n; do [[ -n "$n" ]] && issues+=("$n"); done < <(gh issue list --repo "$REPO" --state open --json number --limit 1000 | jq -r '.[].number' | sort -n)
    ;;
  range)
    if [[ -z "$RANGE_START" || -z "$RANGE_STOP" ]]; then echo "--range requires <start> <stop>" >&2; exit 2; fi
    for n in $(seq "$RANGE_START" "$RANGE_STOP"); do issues+=("$n"); done
    ;;
esac

if (( ${#issues[@]} == 0 )); then echo "No issues to process"; exit 0; fi

if (( ${#issues[@]} == 1 )); then
  out_path="${OUT:-prompt-wolf.txt}"
  emit_prompt "${issues[0]}" "$out_path"
else
  dir="${OUT_DIR:-prompts}"
  for n in "${issues[@]}"; do
    emit_prompt "$n" "$dir/ISS-$n-$ROLE.txt"
  done
fi
