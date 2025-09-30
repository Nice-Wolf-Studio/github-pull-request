codex-pr-runner (prototype)

Overview
- Discovers open PRs for a GitHub repo, uses a label lock to avoid duplicate work, runs Codex non-interactively per PR to make it merge-ready, optionally commits/pushes changes, and attempts auto-merge.
- Optional ChatGPT integration generates a tailored prompt per PR.

Requirements
- gh (GitHub CLI) authenticated: `gh auth login` or `GITHUB_TOKEN`.
- jq.
- Codex CLI in PATH (or set `CODEX_BIN`).
- For ChatGPT prompts: `OPENAI_API_KEY` and network access.

Install/Location
- Script path: `~/dev/github-pull-request/codex-pr-runner.sh`
- Make it executable: `chmod +x ~/dev/github-pull-request/codex-pr-runner.sh`

Quick Start
- Dry run: `~/dev/github-pull-request/codex-pr-runner.sh run --repo owner/repo --concurrency 2 --dry-run`
- Real run: `~/dev/github-pull-request/codex-pr-runner.sh run --repo owner/repo --concurrency 2`
- With ChatGPT: `OPENAI_API_KEY=sk-... ~/dev/github-pull-request/codex-pr-runner.sh run --repo owner/repo --use-chatgpt true`

Flags
- `--repo <owner/name|url>`: Target repository.
- `--concurrency <n>`: Parallel workers (default 2).
- `--prompt-file <path>`: Use static prompt file (overrides ChatGPT).
- `--merge-method squash|merge|rebase` (default squash).
- `--auto-merge true|false` (default true; uses `gh pr merge --auto`).
- `--auto-commit true|false` (default true; commits/pushes Codex changes).
- `--codex-timeout-seconds <n>`: Kill Codex after n seconds (0=disabled).
- `--use-chatgpt true|false` (default false).
- `--chatgpt-model <model>` (default `gpt-4o-mini`).
- `--chatgpt-max-files <n>` (default 100; for context).
- `--chatgpt-max-body-chars <n>` (default 4000; truncates PR body).

Environment
- `CODEX_BIN` and optional `CODEX_ARGS`.
- `OPENAI_API_KEY`, `OPENAI_API_BASE` (default `https://api.openai.com/v1`).
- `OPENAI_CHATGPT_MODEL`, `CHATGPT_TEMPERATURE`.

Commands
- `run`: main controller; lists eligible PRs, label-locks, and spawns workers.
- `process-pr`: internal worker for a single PR.
- `cleanup-stale`: releases `codex:in-progress` locks older than 6h by default.
  - Example: `STALE_HOURS=6 ~/dev/github-pull-request/codex-pr-runner.sh cleanup-stale --repo owner/repo`

Locking & Labels
- `codex:in-progress`: claimed by the runner before work.
- `codex:done`: added on success/merge.
- `codex:needs-attention`: added when Codex or merge fails.

Notes
- Avoid running multiple instances in parallel against the same repo (label locks help but are not a full distributed lock).
- Auto-merge requires repo permissions and CI/branch policies; otherwise, merge may fail and the script labels `needs-attention`.


Wolf Prompt Engine
- Generate for one issue: `./wolf-prompt-engine.sh --repo owner/repo --issue 123 --role coder-agent --out prompts/ISS-123-coder-agent.txt`
- Generate for all open issues: `./wolf-prompt-engine.sh --repo owner/repo --open --out-dir prompts/`
- Generate for a range: `./wolf-prompt-engine.sh --repo owner/repo --range 100 110 --out-dir prompts/`
- Defaults: role=`coder-agent`, out-dir=`prompts/`, WolfAgents at `../WolfAgents` (override with `--wolf`)

Run Wolf on Issues (execute agents)
- Dry-run plan: `./run-wolf-on-issues.sh --repo owner/repo --state orchestrator-state.json --filter "^\[P2\]" --dry-run`
- Real run (stubs by default): `./run-wolf-on-issues.sh --repo owner/repo --state orchestrator-state.json`
- Use real binaries: `AGENT_CODEX_BIN=/path/to/codex AGENT_CLAUDE_BIN=/path/to/claude-code ./run-wolf-on-issues.sh --repo owner/repo --state orchestrator-state.json`
