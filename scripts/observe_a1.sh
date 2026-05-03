#!/usr/bin/env bash
# observer-a1: collect evidence using the gh CLI.
# Inputs (env): REPO, UPSTREAM_RUN_ID, UPSTREAM_RUN_ATTEMPT, UPSTREAM_CONCLUSION, GH_TOKEN.
# Output: ./evidence-out/<run-id>/{run.json,jobs.json,artifacts.json,logs/,artifacts/,failure-report-partial.json,collector-meta.json}
set -eo pipefail

LOG_EXCERPT_LINES=200
LOG_EXCERPT_BYTES=4096

OUT="evidence-out/${UPSTREAM_RUN_ID}-${UPSTREAM_RUN_ATTEMPT}"
mkdir -p "$OUT/logs" "$OUT/artifacts"

started_at_epoch=$(date +%s)
collector_status=ok
collector_errors=()

trap 'echo "::warning::observe_a1 exiting with status=$collector_status"' EXIT

# --- 1. Run metadata ---
if ! gh run view "$UPSTREAM_RUN_ID" --repo "$REPO" \
      --json databaseId,name,displayTitle,workflowName,workflowDatabaseId,event,headBranch,headSha,status,conclusion,createdAt,updatedAt,startedAt,attempt,url,number \
      > "$OUT/run.json" 2> "$OUT/run.err"; then
  collector_status=partial
  collector_errors+=("run-view-failed")
  echo '{}' > "$OUT/run.json"
fi

# --- 2. Job list (with steps + conclusion) ---
if ! gh run view "$UPSTREAM_RUN_ID" --repo "$REPO" \
      --json jobs \
      > "$OUT/jobs.json" 2> "$OUT/jobs.err"; then
  collector_status=partial
  collector_errors+=("jobs-view-failed")
  echo '{"jobs":[]}' > "$OUT/jobs.json"
fi

# --- 3. Failed-job logs (--log-failed dumps only failed steps' logs to stdout) ---
gh run view "$UPSTREAM_RUN_ID" --repo "$REPO" --log-failed \
  > "$OUT/logs/failed-steps.log" 2> "$OUT/logs/failed-steps.err" || {
    collector_status=partial
    collector_errors+=("log-failed-download-failed")
}

# --- 4. Artifacts: list, then bulk-download ---
if ! gh api "repos/$REPO/actions/runs/$UPSTREAM_RUN_ID/artifacts?per_page=100" \
      > "$OUT/artifacts.json" 2> "$OUT/artifacts.err"; then
  collector_status=partial
  collector_errors+=("artifacts-list-failed")
  echo '{"total_count":0,"artifacts":[]}' > "$OUT/artifacts.json"
fi

# Bulk download via gh CLI; missing/expired artifacts surface as a non-zero exit but we capture stderr for the contract.
gh run download "$UPSTREAM_RUN_ID" --repo "$REPO" --dir "$OUT/artifacts" \
  > "$OUT/artifacts.dl.out" 2> "$OUT/artifacts.dl.err" || {
    # Distinguish "no artifacts" (not an error) from a real failure
    if grep -qiE 'no artifacts|no valid artifacts' "$OUT/artifacts.dl.err"; then
      :
    else
      collector_status=partial
      collector_errors+=("artifact-download-failed")
    fi
}

# --- 5. Build the partial failure-report.json (the slice this layer owns) ---
duration_seconds=$(jq -r '
  (.startedAt // .createdAt // empty) as $s
  | (.updatedAt // empty) as $e
  | if $s and $e then ((($e | fromdate) - ($s | fromdate))) else null end
' "$OUT/run.json" 2>/dev/null || echo null)

# Build failed_jobs[] with last-N log excerpt per failed job. The combined --log-failed output mixes
# all failed jobs into one stream, so we slice per-job by section markers in the gh log format.
jq_input_logs=$(cat "$OUT/logs/failed-steps.log" 2>/dev/null || true)
# Cap excerpt to last LOG_EXCERPT_BYTES, then last LOG_EXCERPT_LINES, redact obvious secrets shapes.
excerpt=$(printf '%s' "$jq_input_logs" \
  | tail -c "$LOG_EXCERPT_BYTES" \
  | tail -n "$LOG_EXCERPT_LINES" \
  | sed -E 's/(ghp_|gho_|ghu_|github_pat_)[A-Za-z0-9_]{20,}/[REDACTED-TOKEN]/g; s/AKIA[0-9A-Z]{16}/[REDACTED-AWS]/g')

# failed_jobs partial: job_id, name, conclusion, html_url, started_at, completed_at,
# failed_step.{name,number,log_excerpt}. We cannot reliably split the combined log per-job
# without parsing gh's own headers, so we attach the same excerpt to every failed job and
# document this in CONTRACT.md as an A1 limitation.
failed_jobs_json=$(jq --arg excerpt "$excerpt" '
  [ .jobs[]
    | select(.conclusion=="failure" or .conclusion=="cancelled" or .conclusion=="timed_out")
    | {
        job_id: .databaseId,
        name: .name,
        conclusion: .conclusion,
        started_at: .startedAt,
        completed_at: .completedAt,
        html_url: .url,
        failed_step: (
          ( .steps // [] )
          | map(select(.conclusion=="failure" or .conclusion=="cancelled" or .conclusion=="timed_out"))
          | first
          | if . == null then null
            else { name: .name, number: .number, log_excerpt: $excerpt }
            end
        )
      }
  ]
' "$OUT/jobs.json" 2>/dev/null || echo '[]')

# evidence[] entries:
#  - one log_excerpt (kind=log_excerpt, source=github_log) referencing the saved file
#  - one entry per downloaded artifact file (kind=other, source=failure_context_artifact)
log_excerpt_size=$(stat -c %s "$OUT/logs/failed-steps.log" 2>/dev/null || echo 0)
log_evidence=$(jq -n \
  --arg uri "logs/failed-steps.log" \
  --arg size "$log_excerpt_size" \
  '{
    kind: "log_excerpt",
    label: "failed-steps combined log",
    source: "github_log",
    uri: $uri,
    size_bytes: ($size|tonumber),
    content_type: "text/plain",
    summary: "gh run view --log-failed combined output"
  }')

artifact_evidence=$(if [ -d "$OUT/artifacts" ]; then
  find "$OUT/artifacts" -type f -printf '%P\t%s\n' 2>/dev/null | jq -R -s '
    split("\n") | map(select(length>0)) | map(
      split("\t") as $p |
      {
        kind: "other",
        label: ("artifact: " + $p[0]),
        source: "failure_context_artifact",
        uri: ("artifacts/" + $p[0]),
        size_bytes: ($p[1]|tonumber),
        content_type: "application/octet-stream",
        summary: null
      }
    )'
else
  echo '[]'
fi)

evidence_array=$(jq -n --argjson l "$log_evidence" --argjson a "$artifact_evidence" '[$l] + $a')

repo_owner_name="$REPO"
report_id="${repo_owner_name//\//-}-${UPSTREAM_RUN_ID}-${UPSTREAM_RUN_ATTEMPT}"
generated_at=$(date -u +%Y-%m-%dT%H:%M:%SZ)

run_obj=$(jq --arg repo "$REPO" --arg report_id "$report_id" --arg gen "$generated_at" \
  --arg dur "$duration_seconds" --arg attempt "$UPSTREAM_RUN_ATTEMPT" \
  '{
    repo: $repo,
    workflow_name: (.workflowName // .name // "unknown"),
    workflow_file: null,
    run_id: (.databaseId // null),
    run_attempt: ($attempt|tonumber),
    run_url: (.url // null),
    event: (.event // null),
    branch: (.headBranch // null),
    commit_sha: (.headSha // null),
    commit_short: ((.headSha // "")[0:7]),
    commit_message_first_line: (.displayTitle // null),
    actor: null,
    started_at: (.startedAt // .createdAt // null),
    completed_at: (.updatedAt // null),
    duration_seconds: ($dur | tonumber? // null),
    conclusion: (.conclusion // null)
  }' "$OUT/run.json")

jq -n \
  --arg sv "0" \
  --arg rid "$report_id" \
  --arg gen "$generated_at" \
  --argjson run "$run_obj" \
  --argjson failed_jobs "$failed_jobs_json" \
  --argjson evidence "$evidence_array" \
  '{
    schema_version: $sv,
    report_id: $rid,
    generated_at: $gen,
    run: $run,
    failed_jobs: $failed_jobs,
    evidence: $evidence
  }' > "$OUT/failure-report-partial.json"

# --- 6. Collector self-meta ---
finished_at_epoch=$(date +%s)
jq -n \
  --arg approach "a1" \
  --arg status "$collector_status" \
  --argjson errors "$(printf '%s\n' "${collector_errors[@]:-}" | jq -R -s 'split("\n") | map(select(length>0))')" \
  --arg upstream_run_id "$UPSTREAM_RUN_ID" \
  --arg upstream_run_attempt "$UPSTREAM_RUN_ATTEMPT" \
  --arg upstream_conclusion "$UPSTREAM_CONCLUSION" \
  --arg started_at "$started_at_epoch" \
  --arg finished_at "$finished_at_epoch" \
  '{
    approach: $approach,
    status: $status,
    errors: $errors,
    upstream_run_id: ($upstream_run_id|tonumber),
    upstream_run_attempt: ($upstream_run_attempt|tonumber),
    upstream_conclusion: $upstream_conclusion,
    started_at_epoch: ($started_at|tonumber),
    finished_at_epoch: ($finished_at|tonumber),
    duration_seconds: (($finished_at|tonumber) - ($started_at|tonumber))
  }' > "$OUT/collector-meta.json"

ls -laR "$OUT" || true
echo "observe_a1 done status=$collector_status"
