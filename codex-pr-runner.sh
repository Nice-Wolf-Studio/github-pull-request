#!/usr/bin/env bash

set -Eeuo pipefail

usage() {
  cat <<'USAGE'
codex-pr-runner: Prototype PR worker that locks PRs via label, runs Codex non-interactively, pushes changes, and (optionally) auto-merges.

Requirements:
  - gh (GitHub CLI) authenticated (gh auth login or GITHUB_TOKEN)
  - jq
  - codex CLI in PATH (or set CODEX_BIN)

Usage:
  ./codex-pr-runner.sh run \
    --repo <owner/name|https-url> \
    [--prompt-file prompt.txt] \
    [--concurrency 2] \
    [--merge-method squash|merge|rebase] \
    [--auto-merge true|false] \
    [--auto-commit true|false] \
    [--label-in-progress "codex:in-progress"] \
    [--label-done "codex:done"] \
    [--label-failed "codex:needs-attention"] \
    [--dry-run]

Internal (spawned by runner):
  ./codex-pr-runner.sh process-pr --repo <repo> --pr <number> [same flags]

Notes:
  - Concurrency is within a single script instance (uses xargs -P).
  - Label-based locking prevents duplicate work across runs; still avoid running multiple instances simultaneously for now.
  - The Codex invocation is a placeholder; customize via CODEX_BIN and CODEX_ARGS.
USAGE
}

require_cmd() {
  command -v "$1" >/dev/null 2>&1 || { echo "missing required command: $1" >&2; exit 1; }
}

INFO() { echo "[INFO] $*"; }
WARN() { echo "[WARN] $*" >&2; }
ERR()  { echo "[ERROR] $*" >&2; }

# Defaults
REPO=""
PROMPT_FILE=""
CONCURRENCY=2
LABEL_IN_PROGRESS="codex:in-progress"
LABEL_DONE="codex:done"
LABEL_FAILED="codex:needs-attention"
CODEX_BIN="${CODEX_BIN:-codex}"
CODEX_ARGS="${CODEX_ARGS:-}"
CODEX_TIMEOUT_SECONDS="${CODEX_TIMEOUT_SECONDS:-0}"
MERGE_METHOD="squash"
AUTO_MERGE="true"
AUTO_COMMIT="true"
DRY_RUN="false"

# ChatGPT options (for generating tailored prompts)
USE_CHATGPT="${USE_CHATGPT:-false}"
OPENAI_API_KEY="${OPENAI_API_KEY:-}"
OPENAI_API_BASE="${OPENAI_API_BASE:-https://api.openai.com/v1}"
OPENAI_CHATGPT_MODEL="${OPENAI_CHATGPT_MODEL:-gpt-4o-mini}"
CHATGPT_MAX_FILES="${CHATGPT_MAX_FILES:-100}"
CHATGPT_MAX_BODY_CHARS="${CHATGPT_MAX_BODY_CHARS:-4000}"
CHATGPT_TEMPERATURE="${CHATGPT_TEMPERATURE:-0.2}"

RUN_ID="runner-$(date +%s)-$$-$(hostname -s 2>/dev/null || echo host)"

parse_common_flags() {
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --repo) REPO="$2"; shift 2;;
      --prompt-file) PROMPT_FILE="$2"; shift 2;;
      --concurrency) CONCURRENCY="$2"; shift 2;;
      --merge-method) MERGE_METHOD="$2"; shift 2;;
      --auto-merge) AUTO_MERGE="$2"; shift 2;;
      --auto-commit) AUTO_COMMIT="$2"; shift 2;;
      --label-in-progress) LABEL_IN_PROGRESS="$2"; shift 2;;
      --label-done) LABEL_DONE="$2"; shift 2;;
      --label-failed) LABEL_FAILED="$2"; shift 2;;
      --dry-run) DRY_RUN="true"; shift 1;;
      --codex-timeout-seconds) CODEX_TIMEOUT_SECONDS="$2"; shift 2;;
      --skip-merge) SKIP_MERGE="true"; shift 1;;
      --use-chatgpt) USE_CHATGPT="$2"; shift 2;;
      --chatgpt-model) OPENAI_CHATGPT_MODEL="$2"; shift 2;;
      --chatgpt-max-files) CHATGPT_MAX_FILES="$2"; shift 2;;
      --chatgpt-max-body-chars) CHATGPT_MAX_BODY_CHARS="$2"; shift 2;;
      --chatgpt-temperature) CHATGPT_TEMPERATURE="$2"; shift 2;;
      --) shift; break;;
      -h|--help) usage; exit 0;;
      *) WARN "unknown flag: $1"; shift;;
    esac
  done
}

ensure_pr_label() {
  local repo="$1" pr="$2" label="$3"
  if [[ "$DRY_RUN" == "true" ]]; then
    INFO "DRY RUN: would add label '$label' to PR #$pr"
    return 0
  fi
  gh pr edit "$pr" --repo "$repo" --add-label "$label" >/dev/null 2>&1 || true
}

remove_pr_label() {
  local repo="$1" pr="$2" label="$3"
  if [[ "$DRY_RUN" == "true" ]]; then
    INFO "DRY RUN: would remove label '$label' from PR #$pr"
    return 0
  fi
  gh pr edit "$pr" --repo "$repo" --remove-label "$label" >/dev/null 2>&1 || true
}

pr_has_label() {
  local repo="$1" pr="$2" label="$3"
  gh pr view "$pr" --repo "$repo" --json labels 2>/dev/null | jq -e --arg L "$label" '.labels | map(.name) | index($L) != null' >/dev/null
}

generate_default_prompt() {
  local repo="$1" pr="$2" out="$3"
  local meta
  meta=$(gh pr view "$pr" --repo "$repo" --json number,title,body,url,headRefName,baseRefName 2>/dev/null || echo '{}')
  local title url head base
  title=$(echo "$meta" | jq -r '.title // ""')
  url=$(echo "$meta" | jq -r '.url // ""')
  head=$(echo "$meta" | jq -r '.headRefName // ""')
  base=$(echo "$meta" | jq -r '.baseRefName // ""')
  cat >"$out" <<EOF
You are Codex running non-interactively on PR #$pr for $repo.
PR Title: $title
PR URL: $url
Branch: $head -> $base

Objective:
- Review the PR changes and repository context.
- Fix build/test issues and address obvious review comments.
- Keep changes minimal and focused on getting this PR merge-ready.
- Update/adjust tests as needed.
- Push commits to the PR branch.
- When CI is green, mark the PR ready to merge.

Constraints:
- Do not introduce unrelated refactors.
- Preserve backwards compatibility unless the PR explicitly targets a breaking change.
- Keep messages concise and conventional.

Deliverables:
- Commits pushed to the PR branch.
- A short summary comment posted on the PR describing what changed.
EOF
}

generate_prompt_chatgpt() {
  local repo="$1" pr="$2" out="$3"
  if [[ -z "$OPENAI_API_KEY" ]]; then
    WARN "OPENAI_API_KEY not set; falling back to default prompt"
    generate_default_prompt "$repo" "$pr" "$out"
    return 0
  fi
  local meta title url head base body additions deletions changedFiles
  meta=$(gh pr view "$pr" --repo "$repo" --json number,title,body,url,headRefName,baseRefName,additions,deletions,changedFiles 2>/dev/null || echo '{}')
  title=$(echo "$meta" | jq -r '.title // ""')
  url=$(echo "$meta" | jq -r '.url // ""')
  head=$(echo "$meta" | jq -r '.headRefName // ""')
  base=$(echo "$meta" | jq -r '.baseRefName // ""')
  body=$(echo "$meta" | jq -r '.body // ""' | head -c "$CHATGPT_MAX_BODY_CHARS")
  additions=$(echo "$meta" | jq -r '.additions // 0')
  deletions=$(echo "$meta" | jq -r '.deletions // 0')
  changedFiles=$(echo "$meta" | jq -r '.changedFiles // 0')

  # Get changed file list (fallback to diff parsing if files is unavailable)
  local files
  if files=$(gh pr view "$pr" --repo "$repo" --json files 2>/dev/null | jq -r '.files[].path' 2>/dev/null); then
    :
  else
    files=$(gh pr diff "$pr" --repo "$repo" 2>/dev/null | sed -n 's/^\+\+\+ b\///p')
  fi
  local file_list
  file_list=$(printf '%s\n' "$files" | head -n "$CHATGPT_MAX_FILES" | paste -sd "," -)

  local sys_prompt user_prompt
  sys_prompt="You are an expert software maintainer and release engineer. You produce concise, actionable, non-interactive prompts for an autonomous coding agent (Codex) to make a PR merge-ready. Output ONLY the final prompt text, no code fences or commentary."
  read -r -d '' user_prompt <<EOT || true
Repository: $repo
PR: #$pr
Title: $title
URL: $url
Branch: $head -> $base
Stats: +$additions / -$deletions across $changedFiles files
Files (truncated): $file_list
PR description (truncated):
$body

Please write a concise, step-by-step Codex prompt to:
- Fix failing builds/tests, address obvious issues, keep scope minimal
- Update or add tests as necessary
- Adjust docs/changelog if applicable
- Push commits to the PR branch
- Ensure CI green and prepare for merge

Constraints:
- No unrelated refactors; maintain backward compatibility unless PR indicates otherwise
- Keep the instructions concrete and deterministic
- Max ~250 lines; omit generic fluff
EOT

  local payload response content
  payload=$(jq -n --arg m "$OPENAI_CHATGPT_MODEL" \
                 --arg s "$sys_prompt" \
                 --arg u "$user_prompt" \
                 --argjson t "$CHATGPT_TEMPERATURE" '{model:$m, messages:[{role:"system",content:$s},{role:"user",content:$u}], temperature:$t}')

  response=$(curl -sS -X POST \
    -H "Authorization: Bearer $OPENAI_API_KEY" \
    -H "Content-Type: application/json" \
    "$OPENAI_API_BASE/chat/completions" \
    -d "$payload" || true)

  if [[ -z "$response" ]] || [[ "$(echo "$response" | jq -r '.choices[0].message.content // empty' | wc -c)" -le 1 ]]; then
    WARN "ChatGPT prompt generation failed; falling back to default prompt"
    generate_default_prompt "$repo" "$pr" "$out"
    return 0
  fi

  content=$(echo "$response" | jq -r '.choices[0].message.content')
  # strip code fences if present
  content=$(printf '%s' "$content" | sed '/^```/d')
  printf '%s\n' "$content" >"$out"
}

maybe_auto_commit_and_push() {
  local repo_dir="$1"
  if [[ "$AUTO_COMMIT" != "true" || "$DRY_RUN" == "true" ]]; then
    return 0
  fi
  pushd "$repo_dir" >/dev/null
  if [[ -n "$(git status --porcelain)" ]]; then
    git add -A
    git -c user.name="codex-runner" -c user.email="actions@users.noreply.github.com" \
      commit -m "Automated fixes via Codex runner [skip ci]"
    git push origin HEAD
  fi
  popd >/dev/null
}

run_codex() {
  local repo_dir="$1" prompt_path="$2"
  if [[ "$DRY_RUN" == "true" ]]; then
    INFO "DRY RUN: would invoke Codex with repo=$repo_dir prompt=$prompt_path"
    return 0
  fi
  local cmd=("$CODEX_BIN" run --non-interactive)
  if [[ -n "$CODEX_ARGS" ]]; then
    # shellcheck disable=SC2206
    cmd+=( $CODEX_ARGS )
  fi
  cmd+=( --cwd "$repo_dir" )
  if [[ -f "$prompt_path" ]]; then
    cmd+=( --prompt-file "$prompt_path" )
  fi
  INFO "Starting Codex: ${cmd[*]}"
  if [[ "$CODEX_TIMEOUT_SECONDS" != "0" ]]; then
    # Portable timeout wrapper using background + sleep + kill
    set +e
    ( "${cmd[@]}" ) &
    local pid=$!
    local elapsed=0
    while kill -0 "$pid" >/dev/null 2>&1; do
      sleep 1
      elapsed=$((elapsed+1))
      if (( elapsed >= CODEX_TIMEOUT_SECONDS )); then
        WARN "Codex timed out after ${CODEX_TIMEOUT_SECONDS}s; killing pid $pid"
        kill -TERM "$pid" 2>/dev/null || true
        sleep 2
        kill -KILL "$pid" 2>/dev/null || true
        wait "$pid" 2>/dev/null || true
        set -e
        return 124
      fi
    done
    wait "$pid"
    local rc=$?
    set -e
    return $rc
  else
    "${cmd[@]}"
  fi
}

merge_pr() {
  local repo="$1" pr="$2"
  local method_flag
  case "$MERGE_METHOD" in
    squash) method_flag="--squash";;
    merge) method_flag="--merge";;
    rebase) method_flag="--rebase";;
    *) method_flag="--squash";;
  esac
  if [[ "$DRY_RUN" == "true" ]]; then
    if [[ "$AUTO_MERGE" == "true" ]]; then
      INFO "DRY RUN: would gh pr merge $pr ${method_flag} --delete-branch --auto"
    else
      INFO "DRY RUN: would gh pr merge $pr ${method_flag} --delete-branch"
    fi
    return 0
  fi
  if [[ "$AUTO_MERGE" == "true" ]]; then
    gh pr merge "$pr" --repo "$repo" "$method_flag" --delete-branch --auto
  else
    gh pr merge "$pr" --repo "$repo" "$method_flag" --delete-branch
  fi
}

process_pr() {
  local pr=""
  # default local flag
  SKIP_MERGE="${SKIP_MERGE:-false}"
  # parse flags for process-pr (reusing common flags)
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --repo) REPO="$2"; shift 2;;
      --pr) pr="$2"; shift 2;;
      *) # pass-through to common parser
         break;;
    esac
  done
  parse_common_flags "$@"

  if [[ -z "$REPO" || -z "$pr" ]]; then
    ERR "process-pr requires --repo and --pr"
    exit 2
  fi

  if pr_has_label "$REPO" "$pr" "$LABEL_DONE"; then
    INFO "PR #$pr already done; skipping"
    return 0
  fi
  if pr_has_label "$REPO" "$pr" "$LABEL_IN_PROGRESS"; then
    INFO "PR #$pr already in progress; skipping"
    return 0
  fi

  ensure_pr_label "$REPO" "$pr" "$LABEL_IN_PROGRESS"
  if [[ "$DRY_RUN" != "true" ]]; then
    gh pr comment "$pr" --repo "$REPO" --body "Codex runner starting (\`$RUN_ID\`)." >/dev/null || true
  else
    INFO "DRY RUN: would comment start on PR #$pr"
  fi

  local workdir
  workdir=$(mktemp -d -t codex-run)
  INFO "Working PR #$pr in $workdir"
  trap '[ -n "${workdir:-}" ] && rm -rf "$workdir" || true' EXIT

  gh repo clone "$REPO" "$workdir/repo" >/dev/null 2>&1
  pushd "$workdir/repo" >/dev/null
  gh pr checkout "$pr" >/dev/null 2>&1 || {
    ERR "Failed to checkout PR #$pr"
    popd >/dev/null
    remove_pr_label "$REPO" "$pr" "$LABEL_IN_PROGRESS"
    ensure_pr_label "$REPO" "$pr" "$LABEL_FAILED"
    if [[ "$DRY_RUN" != "true" ]]; then
      gh pr comment "$pr" --repo "$REPO" --body "Runner failed to checkout PR (\`$RUN_ID\`)." >/dev/null || true
    else
      INFO "DRY RUN: would comment checkout failure on PR #$pr"
    fi
    return 1
  }
  popd >/dev/null

  local prompt_path="$workdir/prompt.txt"
  if [[ -n "$PROMPT_FILE" && -f "$PROMPT_FILE" ]]; then
    cp "$PROMPT_FILE" "$prompt_path"
  elif [[ "$USE_CHATGPT" == "true" ]]; then
    INFO "Generating prompt via ChatGPT ($OPENAI_CHATGPT_MODEL)"
    generate_prompt_chatgpt "$REPO" "$pr" "$prompt_path"
  else
    generate_default_prompt "$REPO" "$pr" "$prompt_path"
  fi

  if run_codex "$workdir/repo" "$prompt_path"; then
    maybe_auto_commit_and_push "$workdir/repo"
    if [[ "$SKIP_MERGE" == "true" ]]; then
      remove_pr_label "$REPO" "$pr" "$LABEL_IN_PROGRESS"
      if [[ "$DRY_RUN" != "true" ]]; then
        gh pr comment "$pr" --repo "$REPO" --body "Codex/agent run completed (\`$RUN_ID\`). Merge step skipped as requested." >/dev/null || true
      else
        INFO "DRY RUN: would comment completion (merge skipped) on PR #$pr"
      fi
      INFO "PR #$pr completed (merge skipped)"
      return 0
    fi
    if merge_pr "$REPO" "$pr"; then
      ensure_pr_label "$REPO" "$pr" "$LABEL_DONE"
      remove_pr_label "$REPO" "$pr" "$LABEL_IN_PROGRESS"
      if [[ "$DRY_RUN" != "true" ]]; then
        gh pr comment "$pr" --repo "$REPO" --body "Codex runner completed (\`$RUN_ID\`). PR merged or set to auto-merge." >/dev/null || true
      else
        INFO "DRY RUN: would comment completion on PR #$pr"
      fi
      INFO "PR #$pr marked done"
      return 0
    else
      WARN "Merge step failed for PR #$pr; labeling as needs-attention"
      ensure_pr_label "$REPO" "$pr" "$LABEL_FAILED"
      remove_pr_label "$REPO" "$pr" "$LABEL_IN_PROGRESS"
      if [[ "$DRY_RUN" != "true" ]]; then
        gh pr comment "$pr" --repo "$REPO" --body "Runner finished (\`$RUN_ID\`) but merge failed; please review." >/dev/null || true
      else
        INFO "DRY RUN: would comment merge failure on PR #$pr"
      fi
      return 1
    fi
  else
    ERR "Codex run failed for PR #$pr"
    ensure_pr_label "$REPO" "$pr" "$LABEL_FAILED"
    remove_pr_label "$REPO" "$pr" "$LABEL_IN_PROGRESS"
    if [[ "$DRY_RUN" != "true" ]]; then
      gh pr comment "$pr" --repo "$REPO" --body "Codex run failed (\`$RUN_ID\`). Labeled as needs-attention." >/dev/null || true
    else
      INFO "DRY RUN: would comment codex failure on PR #$pr"
    fi
    return 1
  fi
}

run_controller() {
  parse_common_flags "$@"
  if [[ -z "$REPO" ]]; then
    ERR "--repo is required"
    usage
    exit 2
  fi

  require_cmd gh
  require_cmd jq

  INFO "Listing open PRs for $REPO"
  prs=()
  while IFS= read -r _pr; do
    [[ -n "$_pr" ]] && prs+=("$_pr")
  done < <(
    gh pr list --repo "$REPO" --state open --json number,labels,isDraft 2>/dev/null \
      | jq -r --arg LIP "$LABEL_IN_PROGRESS" --arg LD "$LABEL_DONE" '
        map(select(.isDraft == false))
        | map(select((.labels | map(.name) | index($LIP)) == null))
        | map(select((.labels | map(.name) | index($LD)) == null))
        | .[].number
      '
  )

  if (( ${#prs[@]} == 0 )); then
    INFO "No eligible open PRs found."
    exit 0
  fi

  INFO "Queueing ${#prs[@]} PR(s) with concurrency=$CONCURRENCY"
  printf '%s\n' "${prs[@]}" | xargs -n1 -P "$CONCURRENCY" -I {} \
    bash "$0" process-pr --repo "$REPO" --pr {} \
      --merge-method "$MERGE_METHOD" \
      --auto-merge "$AUTO_MERGE" \
      --auto-commit "$AUTO_COMMIT" \
      --label-in-progress "$LABEL_IN_PROGRESS" \
      --label-done "$LABEL_DONE" \
      --label-failed "$LABEL_FAILED" \
      ${PROMPT_FILE:+--prompt-file "$PROMPT_FILE"} \
      ${DRY_RUN:+--dry-run} \
      ${CODEX_TIMEOUT_SECONDS:+--codex-timeout-seconds "$CODEX_TIMEOUT_SECONDS"}
}

main() {
  if [[ $# -lt 1 ]]; then
    usage; exit 2
  fi
  local cmd="$1"; shift || true
  case "$cmd" in
    run) run_controller "$@" ;;
    process-pr) process_pr "$@" ;;
    cleanup-stale)
      # Remove in-progress label from PRs that appear stale by updatedAt
      parse_common_flags "$@"
      local STALE_HOURS="${STALE_HOURS:-6}"
      local cutoff_ts
      cutoff_ts=$(date -u -v -"${STALE_HOURS}"H +%s 2>/dev/null || date -u -d "-${STALE_HOURS} hours" +%s)
      require_cmd gh; require_cmd jq
      prs=()
      while IFS= read -r _pr; do
        [[ -n "$_pr" ]] && prs+=("$_pr")
      done < <(
        gh pr list --repo "$REPO" --state open --json number,labels,updatedAt 2>/dev/null \
          | jq -r --arg LIP "$LABEL_IN_PROGRESS" --argjson cutoff "$cutoff_ts" '
            map(select((.labels | map(.name) | index($LIP)) != null))
            | map(select(((.updatedAt | sub("Z$";"+00:00")) as $u | ($u | fromdateiso8601)) < $cutoff))
            | .[].number
          '
      )
      if (( ${#prs[@]} == 0 )); then
        INFO "No stale in-progress PRs found (>${STALE_HOURS}h)"
        exit 0
      fi
      for pr in "${prs[@]}"; do
        WARN "Releasing stale lock on PR #$pr"
        remove_pr_label "$REPO" "$pr" "$LABEL_IN_PROGRESS"
        if [[ "$DRY_RUN" != "true" ]]; then
          gh pr comment "$pr" --repo "$REPO" --body "Releasing stale codex:in-progress after ${STALE_HOURS}h." >/dev/null || true
        else
          INFO "DRY RUN: would comment stale lock release on PR #$pr"
        fi
      done
      ;;
    -h|--help|help) usage ;;
    *) ERR "unknown command: $cmd"; usage; exit 2 ;;
  esac
}

main "$@"
