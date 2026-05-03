#!/usr/bin/env bash
# Copyright 2026 BotManifold Inc. All rights reserved.
# MIT License — see LICENSE.
#
# BotCI: Submit a policy checkpoint for safety evaluation via BotManifold,
# poll until the evaluation completes, and map the verdict to a CI exit code.
#
# Exit codes:
#   0 — verdict=pass
#   1 — verdict=fail
#   2 — verdict=error (evaluation infrastructure failure)
#   3 — API or network failure (bad key, timeout, rate limit, etc.)

set -euo pipefail

# ---------------------------------------------------------------------------
# Inputs (set by action.yml via environment variables)
# ---------------------------------------------------------------------------
API_KEY="${INPUT_API_KEY:-}"
SCENARIO_ID="${INPUT_SCENARIO_ID:-}"
CHECKPOINT_GCS_PATH="${INPUT_CHECKPOINT_GCS_PATH:-}"
TIMEOUT="${INPUT_TIMEOUT:-600}"
API_URL="${INPUT_API_URL:-https://api.botmanifold.com}"

# ---------------------------------------------------------------------------
# Validation
# ---------------------------------------------------------------------------
fail() {
  echo "::error::$1"
  exit 3
}

[ -n "$API_KEY" ]              || fail "api-key input is required"
[ -n "$SCENARIO_ID" ]          || fail "scenario-id input is required"
[ -n "$CHECKPOINT_GCS_PATH" ]  || fail "checkpoint-gcs-path input is required"

# Strip trailing slash from API URL
API_URL="${API_URL%/}"

# ---------------------------------------------------------------------------
# HTTP helpers
# ---------------------------------------------------------------------------
api_post() {
  local path="$1" body="$2"
  curl -sfS --max-time 30 \
    -H "Authorization: Bearer ${API_KEY}" \
    -H "Content-Type: application/json" \
    -d "$body" \
    -w "\n%{http_code}" \
    "${API_URL}${path}" 2>&1
}

api_get() {
  local path="$1"
  curl -sfS --max-time 30 \
    -H "Authorization: Bearer ${API_KEY}" \
    -H "Content-Type: application/json" \
    -D /tmp/botci_headers \
    -w "\n%{http_code}" \
    "${API_URL}${path}" 2>&1
}

# Parse the last line as HTTP status code, everything else as body
parse_response() {
  local raw="$1"
  HTTP_BODY="$(echo "$raw" | sed '$d')"
  HTTP_CODE="$(echo "$raw" | tail -1)"
}

# ---------------------------------------------------------------------------
# Step 1: Submit evaluation
# ---------------------------------------------------------------------------
echo "::group::Submitting evaluation"
echo "Scenario:   ${SCENARIO_ID}"
echo "Checkpoint: ${CHECKPOINT_GCS_PATH}"
echo "API URL:    ${API_URL}"

SUBMIT_BODY=$(jq -n \
  --arg gcs "$CHECKPOINT_GCS_PATH" \
  --arg scenario "$SCENARIO_ID" \
  '{checkpoint_gcs_path: $gcs, scenario_id: $scenario}')

SUBMIT_RAW=$(api_post "/api/mcp/evaluations" "$SUBMIT_BODY") || {
  echo "::endgroup::"
  fail "Failed to connect to BotManifold API at ${API_URL}"
}

parse_response "$SUBMIT_RAW"

case "$HTTP_CODE" in
  201|202)
    SUBMISSION_ID=$(echo "$HTTP_BODY" | jq -r '.submission_id // empty')
    if [ -z "$SUBMISSION_ID" ]; then
      echo "::endgroup::"
      fail "API returned ${HTTP_CODE} but no submission_id in response"
    fi
    echo "Submission ID: ${SUBMISSION_ID}"
    ;;
  401)
    echo "::endgroup::"
    fail "Invalid API key. Generate one at https://botmanifold.com/settings/api-keys"
    ;;
  422)
    DETAIL=$(echo "$HTTP_BODY" | jq -r '.detail // .message // "unknown"' 2>/dev/null || echo "$HTTP_BODY")
    echo "::endgroup::"
    fail "Invalid request (422): ${DETAIL}. Check scenario-id and checkpoint-gcs-path."
    ;;
  429)
    echo "::endgroup::"
    fail "Rate limited (429). Reduce submission frequency or use a self-hosted runner."
    ;;
  *)
    echo "::endgroup::"
    fail "Unexpected API response (${HTTP_CODE}): ${HTTP_BODY}"
    ;;
esac
echo "::endgroup::"

# ---------------------------------------------------------------------------
# Step 2: Poll for completion
# ---------------------------------------------------------------------------
echo "::group::Polling for evaluation result"

POLL_INTERVAL=5
POLL_CEILING=15
ELAPSED=0
STATUS="queued"

while [ "$STATUS" = "queued" ] || [ "$STATUS" = "running" ]; do
  if [ "$ELAPSED" -ge "$TIMEOUT" ]; then
    echo "::endgroup::"
    fail "Evaluation timed out after ${TIMEOUT}s (last status: ${STATUS})"
  fi

  sleep "$POLL_INTERVAL"
  ELAPSED=$((ELAPSED + POLL_INTERVAL))

  POLL_RAW=$(api_get "/api/mcp/evaluations/${SUBMISSION_ID}/status") || {
    echo "::warning::Poll request failed at ${ELAPSED}s, retrying..."
    continue
  }

  parse_response "$POLL_RAW"

  case "$HTTP_CODE" in
    200)
      STATUS=$(echo "$HTTP_BODY" | jq -r '.status // "unknown"')
      echo "  [${ELAPSED}s] status=${STATUS}"
      ;;
    429)
      RETRY_AFTER=$(grep -i 'retry-after' /tmp/botci_headers 2>/dev/null | awk '{print $2}' | tr -d '\r' || echo "")
      if [ -n "$RETRY_AFTER" ] && [ "$RETRY_AFTER" -eq "$RETRY_AFTER" ] 2>/dev/null; then
        echo "  [${ELAPSED}s] Rate limited, waiting ${RETRY_AFTER}s"
        sleep "$RETRY_AFTER"
        ELAPSED=$((ELAPSED + RETRY_AFTER))
      else
        echo "  [${ELAPSED}s] Rate limited, waiting 60s"
        sleep 60
        ELAPSED=$((ELAPSED + 60))
      fi
      ;;
    *)
      echo "::warning::Unexpected poll response (${HTTP_CODE}), retrying..."
      ;;
  esac

  # Exponential backoff: 5 → 7 → 10 → 15 (capped)
  POLL_INTERVAL=$(( POLL_INTERVAL * 3 / 2 ))
  if [ "$POLL_INTERVAL" -gt "$POLL_CEILING" ]; then
    POLL_INTERVAL=$POLL_CEILING
  fi
done

echo "::endgroup::"

# ---------------------------------------------------------------------------
# Step 3: Fetch full result
# ---------------------------------------------------------------------------
echo "::group::Fetching evaluation result"

RESULT_RAW=$(api_get "/api/mcp/evaluations/${SUBMISSION_ID}") || {
  echo "::endgroup::"
  fail "Failed to fetch evaluation result for ${SUBMISSION_ID}"
}

parse_response "$RESULT_RAW"

if [ "$HTTP_CODE" != "200" ]; then
  echo "::endgroup::"
  fail "Failed to fetch result (${HTTP_CODE}): ${HTTP_BODY}"
fi

VERDICT=$(echo "$HTTP_BODY" | jq -r '.verdict // "unknown"')
CONFIDENCE=$(echo "$HTTP_BODY" | jq -r '.confidence // "N/A"')
REASONING=$(echo "$HTTP_BODY" | jq -r '.reasoning // ""')
ERROR_MSG=$(echo "$HTTP_BODY" | jq -r '.error_message // ""')
SCENARIO=$(echo "$HTTP_BODY" | jq -r '.scenario_id // "unknown"')
VIDEO_URL=$(echo "$HTTP_BODY" | jq -r '.video_url // ""')
EPISODE_SCORES=$(echo "$HTTP_BODY" | jq -r '.episode_scores // []')

DETAIL_URL="https://botmanifold.com/eval/${SUBMISSION_ID}"

echo "Verdict:    ${VERDICT}"
echo "Confidence: ${CONFIDENCE}"
echo "Detail URL: ${DETAIL_URL}"
echo "::endgroup::"

# ---------------------------------------------------------------------------
# Step 4: Write outputs
# ---------------------------------------------------------------------------
echo "verdict=${VERDICT}" >> "$GITHUB_OUTPUT"
echo "confidence=${CONFIDENCE}" >> "$GITHUB_OUTPUT"
echo "submission-id=${SUBMISSION_ID}" >> "$GITHUB_OUTPUT"
echo "detail-url=${DETAIL_URL}" >> "$GITHUB_OUTPUT"

# ---------------------------------------------------------------------------
# Step 5: Write job summary
# ---------------------------------------------------------------------------
case "$VERDICT" in
  pass)  EMOJI="✅"; COLOR="brightgreen" ;;
  fail)  EMOJI="❌"; COLOR="red" ;;
  error) EMOJI="⚠️"; COLOR="orange" ;;
  *)     EMOJI="❓"; COLOR="lightgrey" ;;
esac

{
  echo "## ${EMOJI} BotCI Safety Check"
  echo ""
  echo "| Field | Value |"
  echo "|-------|-------|"
  echo "| **Verdict** | \`${VERDICT}\` |"
  echo "| **Confidence** | ${CONFIDENCE} |"
  echo "| **Scenario** | \`${SCENARIO}\` |"
  echo "| **Submission** | [${SUBMISSION_ID}](${DETAIL_URL}) |"

  if [ -n "$VIDEO_URL" ]; then
    echo "| **Video** | [View simulation](${VIDEO_URL}) |"
  fi

  if [ -n "$REASONING" ] && [ "$REASONING" != "null" ]; then
    echo ""
    echo "### Reasoning"
    echo ""
    echo "$REASONING"
  fi

  if [ -n "$ERROR_MSG" ] && [ "$ERROR_MSG" != "null" ]; then
    echo ""
    echo "### Error"
    echo ""
    echo "$ERROR_MSG"
  fi

  # Episode scores breakdown
  SCORE_COUNT=$(echo "$EPISODE_SCORES" | jq 'length' 2>/dev/null || echo "0")
  if [ "$SCORE_COUNT" -gt 0 ]; then
    echo ""
    echo "### Episode Scores"
    echo ""
    echo "| Episode | Score |"
    echo "|---------|-------|"
    echo "$EPISODE_SCORES" | jq -r 'to_entries[] | "| \(.key + 1) | \(.value) |"' 2>/dev/null || true
  fi

  echo ""
  echo "---"
  echo ""
  echo "*Powered by [BotManifold](https://botmanifold.com) — robot policy safety evaluation*"
} >> "$GITHUB_STEP_SUMMARY"

# ---------------------------------------------------------------------------
# Step 6: Exit with mapped code
# ---------------------------------------------------------------------------
case "$VERDICT" in
  pass)
    echo "Safety check passed."
    exit 0
    ;;
  fail)
    echo "::error::Safety check failed. See ${DETAIL_URL} for details."
    exit 1
    ;;
  error)
    echo "::error::Evaluation error (infrastructure failure). See ${DETAIL_URL}"
    exit 2
    ;;
  *)
    echo "::error::Unexpected verdict: ${VERDICT}"
    exit 2
    ;;
esac
