# task-board-runner

Public GitHub Actions runner for [`ons96/task-board`](https://github.com/ons96/task-board). Claims issues, runs [opencode](https://opencode.ai) with free-tier LLM providers, opens PRs. Free (unlimited public Actions minutes).

> **This is the active task-board runner.** Use this repo for free-model task-board work on GitHub runners. `ons96/autodev` + `ons96/autodev-sandbox` are a separate, private (2000 min/month) experiment with a self-hosted VPS-40 runner; do not use them for task-board work.

## Why public

Private repos get 2000 Actions minutes/month; public repos get unlimited. The runner needs no secrets from `task-board` itself — it only reads OPEN issues and claims via `gh` CLI using a PAT hosted as a secret here.

## How it works

1. A bounded `schedule` fires `claim-and-dispatch` every 6 hours (4 dispatches/day, 1 task per run), and manual `workflow_dispatch` works on demand. The dispatcher does nothing when the claimable queue is empty.
2. The short dispatcher claims at most one issue with `claim-task.sh` and starts a `task-worker` run for it.
3. Workers share a single global concurrency group, so exactly one worker runs at a time; the rest queue.
4. Each worker clones the target repo on `work/$ISSUE_NUM`, runs opencode, pushes the branch, and opens a draft PR.
5. After the verification gate passes, the worker moves the task to `status:needs-user` and leaves it open for review; merging the PR (which carries a closing reference) closes the task. A draft PR open is never recorded as done.
6. Issue locks survive dispatcher exit; workers release them on success, failure, or no-change paths.

## LLM providers used

Runner cannot reach the VPS-40 gateway (Tailscale-only) so it uses free DIRECT providers committed in `.github/runner-config.json`. Temporary providers may be listed in `provider-manifest.json`; the manifest is optional and empty by default. Entries marked non-free, expired, or missing their named GitHub Secret are ignored. Never add credentials to the manifest.

- `nvidia` — MiniMax M3.1 Flash (`minimaxai/minimax-m3.1-flash`, primary), Nemotron 3 Ultra (`nvidia/nemotron-3-ultra-550b-a55b`, fallback), DeepSeek V4.1 Flash (`deepseek-ai/deepseek-v4.1-flash`). GLM-5.3 is disabled (NIM HTTP 410 EOL) and all DLab lanes are disabled (keys expired/disabled after CI overuse). Chain truth lives in `config/providers.json`.
- `kiosapi` — DeepSeek V4.1 Flash free (`deepseek-v4.1-flash-free`), a second free vendor so one rate-limited NIM key does not stall the queue. Added 2026-12-25 after a live FREE_OK sweep. Falls in after the NVIDIA chain through provider rotation.

API keys live as GitHub Secrets in THIS repo:

- `NVIDIA_API_KEY` — NVIDIA NIM key for the models above
- `KIOSAPI_API_KEY` — Kios free key for `kiosapi/deepseek-v4.1-flash-free`
- `DLAB_API_KEY`, `DLAB_FREE_API_KEY` — retired DLab lanes in `runner-config.json`; passed to the workflow so their `{env:...}` entries still resolve during config validation
- `TASK_BOARD_PAT` — fine-grained PAT with `repo` scope on `ons96/task-board` (used by `gh` CLI for claim/push). The default `GITHUB_TOKEN` cannot act on other repos.

Workers try up to 3 providers per run from `config/providers.json` (MiniMax M3.1 Flash, then Nemotron 3 Ultra, then whichever of Kios DeepSeek V4.1 Flash or NIM DeepSeek V4.1 Flash the per-run rotation picks). A nonzero `opencode run` exit moves to the next model. Each attempt is capped at 900s; the worker job timeout is 60 minutes. After a successful run, the verification gate checks for a work product before the workflow opens a draft PR. SiliconFlow GLM-5.3 was tested but is paid, so it is not configured.

Workers use the stable configured chain above. Valid temporary providers are appended only when their manifest entry is free, unexpired, and its credential secret exists. Failures move to the next provider; no temporary provider is required for the stable chain to run.

### Temporary provider manifest

Each entry specifies `id`, `model`, HTTPS `base_url`, `credential_env` (secret name only), timezone-qualified `expires_at`, numeric `fallback_position`, and `free_tier: true`. The loader skips expired, non-free, or uncredentialed entries and merges eligible provider metadata into the OpenCode config without printing secret values. A manifest entry's `credential_env` must name a secret that is already passed to the workflow's `Load runner config` and `Run opencode` steps. Use `python3 scripts/provider-manifest.py --self-test` before onboarding; remove an entry to retire it. Runtime failures continue through the static fallback chain; GitHub secret rotation is manual and requires approval.

Provider failures are logged as `provider_failure` records without response bodies or credentials. Rate limits are classified separately and use bounded 1s/5s/25s/30s backoff before the next approved provider; auth failures are not retried against the same provider.

## Failure taxonomy

Every non-success worker run is classified by `scripts/failure-taxonomy.sh` into one canonical class from a closed set — `auth`, `provider`, `timeout`, `validation`, `test`, `no_change`, `lock`, `infrastructure` — so triage reads labels instead of run logs. Classification uses structured signals first (has-changes, verify-gate reason, job status), then a bounded NUL-safe grep of the agent log; the classifier emits only the class name, never log contents or secrets. The class is recorded as a `runner-fail:<class>` label on the issue (stale `runner-fail:*` labels are replaced on failure and cleared on success) and the requeue comment carries `failure_class=<class>` next to the one-line cause and run URL. Run `bash scripts/failure-taxonomy.sh --self-test` for the offline fixture set (one case per class).

## Reverting

```bash
gh repo delete ons96/task-board-runner --yes  # or archive it
```

## Scope filter

Only issues with `tag:cross-device` OR `tag:github-actions` are claimable. `device-local`, `device-<machine>`, `vps-155`, `gateway-40` are skipped — those need their specific hardware. Issues carrying `tag:human-blocker`, `status:needs-user`, `status:blocked`, `retry-exhausted`, `blocked-by:*`, or an existing lock are never claimed. Override the allowed scopes per workflow run via `workflow_dispatch` inputs.

## Manual run

GitHub → Actions tab → `Claim and Dispatch Tasks` → `Run workflow` → optional `scope_filter` (`cross-device,github-actions` default) and `max_tasks` (default `1`) inputs. The same workflow also runs on the 6-hour schedule.

## Costs

- GitHub Actions: $0 (unlimited public minutes).
- LLM API: $0 (all free-tier providers).
- Bandwidth/storage: $0.

## License

MIT — see LICENSE.
