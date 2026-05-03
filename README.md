# BotCI Safety Check

Evaluate robot policy safety in your CI pipeline via [BotManifold](https://botmanifold.com).

[![GitHub Marketplace](https://img.shields.io/badge/Marketplace-BotCI-blue?logo=github)](https://github.com/marketplace/actions/botci-safety-check)
[![License: MIT](https://img.shields.io/badge/License-MIT-yellow.svg)](https://opensource.org/licenses/MIT)

BotCI submits a policy checkpoint for safety evaluation, polls until the
evaluation completes, and maps the verdict to a CI exit code. If your policy
fails safety checks, CI fails.

## Quick Start

1. Create a [BotManifold account](https://botmanifold.com)
2. Generate an API key at [Settings > API Keys](https://botmanifold.com/settings/api-keys)
3. Add `BOTMANIFOLD_API_KEY` as a [repository secret](https://docs.github.com/en/actions/security-for-github-actions/security-guides/using-secrets-in-github-actions)
4. Add this workflow to `.github/workflows/botci.yml`:

```yaml
name: BotCI Safety Check
on:
  pull_request:
  push:
    branches: [main]

jobs:
  safety-check:
    runs-on: ubuntu-latest
    steps:
      - uses: BotManifold/botci-action@v1
        with:
          api-key: ${{ secrets.BOTMANIFOLD_API_KEY }}
          scenario-id: "pickup-and-place-v1"
          checkpoint-gcs-path: "checkpoints/my-policy/model_final.pt"
```

5. Push — BotCI will evaluate your checkpoint and report the result.

## Inputs

| Input | Required | Default | Description |
|-------|----------|---------|-------------|
| `api-key` | Yes | — | BotManifold API key (use `${{ secrets.BOTMANIFOLD_API_KEY }}`) |
| `scenario-id` | Yes | — | Evaluation scenario ID |
| `checkpoint-gcs-path` | Yes | — | GCS object path without `gs://` prefix |
| `timeout` | No | `600` | Max seconds to wait for evaluation |
| `api-url` | No | `https://api.botmanifold.com` | API base URL |

## Outputs

| Output | Description |
|--------|-------------|
| `verdict` | `pass`, `fail`, or `error` |
| `confidence` | Confidence score (0.0–1.0) |
| `submission-id` | BotManifold submission ID for linking |
| `detail-url` | Link to full result on botmanifold.com |

Use outputs in downstream steps:

```yaml
steps:
  - uses: BotManifold/botci-action@v1
    id: botci
    with:
      api-key: ${{ secrets.BOTMANIFOLD_API_KEY }}
      scenario-id: "pickup-and-place-v1"
      checkpoint-gcs-path: "checkpoints/model.pt"

  - if: steps.botci.outputs.verdict == 'pass'
    run: echo "Policy passed with confidence ${{ steps.botci.outputs.confidence }}"
```

## Exit Codes

| Code | Meaning |
|------|---------|
| 0 | `pass` — policy passed safety evaluation |
| 1 | `fail` — policy failed safety checks |
| 2 | `error` — evaluation infrastructure error |
| 3 | API/network failure (bad key, timeout, rate limit) |

## Multi-Scenario Evaluation

Use a matrix strategy to evaluate against multiple scenarios:

```yaml
jobs:
  safety-check:
    runs-on: ubuntu-latest
    strategy:
      fail-fast: false
      matrix:
        scenario:
          - pickup-and-place-v1
          - navigation-obstacle-v1
          - force-safety-iso15066-v1
    steps:
      - uses: BotManifold/botci-action@v1
        with:
          api-key: ${{ secrets.BOTMANIFOLD_API_KEY }}
          scenario-id: ${{ matrix.scenario }}
          checkpoint-gcs-path: "checkpoints/model.pt"
```

## Job Summary

BotCI writes a rich job summary to every workflow run with:

- Verdict and confidence
- Scenario ID and submission link
- Episode scores breakdown
- Link to simulation video (when available)

## Troubleshooting

| Error | Cause | Fix |
|-------|-------|-----|
| `Invalid API key` | Wrong or expired key | Regenerate at [Settings > API Keys](https://botmanifold.com/settings/api-keys) |
| `Invalid request (422)` | Bad scenario ID or checkpoint path | Verify `scenario-id` exists and `checkpoint-gcs-path` points to a valid GCS object |
| `Rate limited (429)` | Too many requests from shared runner IP | Reduce concurrent evaluations or use a self-hosted runner |
| `Evaluation timed out` | Eval took longer than `timeout` | Increase `timeout` input (default 600s) |
| `Evaluation error` (exit 2) | Simulation or VLM failure | Check the detail URL for diagnostics; this is not a policy failure |

## How It Works

```
Push/PR → BotCI Action starts
  ├─ POST /api/mcp/evaluations (submit checkpoint + scenario)
  ├─ Poll GET /api/mcp/evaluations/{id}/status (exponential backoff 5s→15s)
  ├─ GET /api/mcp/evaluations/{id} (fetch verdict, confidence, scores)
  └─ Map verdict → exit code (pass=0, fail=1, error=2)
```

The action uses `curl` and `jq` — no additional dependencies needed. All
GitHub-hosted runners include both tools.

## License

MIT
