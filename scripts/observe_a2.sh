#!/usr/bin/env bash
# observer-a2: collect evidence using the GitHub REST API directly (gh api + curl for binary blobs).
# Same input/output contract as observe_a1.sh so the two are directly comparable.
set -eo pipefail

LOG_EXCERPT_LINES=200
LOG_EXCERPT_BYTES=4096

OUT="evidence-out/${UPSTREAM_RUN_ID}-${UPSTREAM_RUN_ATTEMPT}"
mkdir -p "$OUT/logs" "$OUT/artifacts" "$OUT/logs/per-job"

started_at_epoch=$(date +%s)
collector_status=ok
collector_errors=()
trap 'echo "::warning::observe_a2 exiting with status=$collector_status"' EXIT

api_get_json() {  # $1=path  $2=output_file
  local path="$1" out="$2"
  if ! gh api -H "Accept: application/vnd.github+json" "$path" > "$out" 2> "$out.err"; then
    return 1
  fi
}

# --- 1. Run metadata via GET /repos/{repo}/actions/runs/{id} ---
if ! api_get_json "repos/$REPO/actions/runs/$UPSTREAM_RUN_ID" "$OUT/run.json"; then
  collector_status=partial
  collector_errors+=("run-get-failed")
  echo '{}' > "$OUT/run.json"
fi

# --- 2. Jobs list (paginated) ---
if ! gh api --paginate "repos/$REPO/actions/runs/$UPSTREAM_RUN_ID/jobs?per_page=100" \
     > "$OUT/jobs-pages.json" 2> "$OUT/jobs.err"; then
  collector_status=partial
  collector_errors+=("jobs-paginate-failed")
  printf '{"jobs":[]}\n' > "$OUT/jobs-pages.json"
fi
# Merge the per-page outputs into one envelope. gh --paginate concatenates JSON objects line-wise.
jq -s '{ jobs: (map(.jobs) | add // []) }' "$OUT/jobs-pages.json" > "$OUT/jobs.json" 2>/dev/null \
  || cp "$OUT/jobs-pages.json" "$OUT/jobs.json"

# --- 3. Per-job logs (REST: GET /repos/{repo}/actions/jobs/{job_id}/logs returns 302 to a signed URL).
# Use gh api which follows redirects; capture body as binary log text.
mapfile -t failed_job_ids < <(jq -r '.jobs[] | select(.conclusion=="failure" or .conclusion=="cancelled" or .conclusion=="timed_out") | .id' "$OUT/jobs.json")
for job_id in "${failed_job_ids[@]}"; do
  if ! gh api -H "Accept: application/vnd.github+json" "repos/$REPO/actions/jobs/$job_id/logs" \
       > "$OUT/logs/per-job/$job_id.log" 2> "$OUT/logs/per-job/$job_id.err"; then
    collector_status=partial
    collector_errors+=("job-$job_id-log-failed")
  fi
done

# --- 4. Whole-run logs zip (REST: /actions/runs/{id}/logs). gh api does not handle the redirect to S3
# cleanly for binary; use curl with the workflow token.
if ! curl -sSL -f \
      -H "Authorization: Bearer $GH_TOKEN" \
      -H "Accept: application/vnd.github+json" \
      -o "$OUT/logs/run-logs.zip" \
      "https://api.github.com/repos/$REPO/actions/runs/$UPSTREAM_RUN_ID/logs"; then
  collector_status=partial
  collector_errors+=("run-logs-zip-failed")
fi

# --- 5. Artifacts: list then per-artifact archive_download_url ---
if ! api_get_json "repos/$REPO/actions/runs/$UPSTREAM_RUN_ID/artifacts?per_page=100" "$OUT/artifacts.json"; then
  collector_status=partial
  collector_errors+=("artifacts-list-failed")
  echo '{"total_count":0,"artifacts":[]}' > "$OUT/artifacts.json"
fi

# A2 records per-artifact download outcome explicitly so the FEEDBACK comparison can show error clarity.
echo '[]' > "$OUT/artifact-download-meta.json"
mapfile -t artifact_rows < <(jq -r '.artifacts[] | "\(.id)\t\(.name)\t\(.expired)\t\(.size_in_bytes)"' "$OUT/artifacts.json" 2>/dev/null || true)
for row in "${artifact_rows[@]}"; do
  IFS=$'\t' read -r aid aname aexpired asize <<<"$row"
  status_field=ok
  if [ "$aexpired" = "true" ]; then
    status_field=expired
  else
    if ! curl -sSL -f \
          -H "Authorization: Bearer $GH_TOKEN" \
          -H "Accept: application/vnd.github+json" \
          -o "$OUT/artifacts/${aname}.zip" \
          "https://api.github.com/repos/$REPO/actions/artifacts/$aid/zip"; then
      status_field=download-failed
      collector_errors+=("artifact-$aid-download-failed")
      collector_status=partial
    fi
  fi
  jq --arg id "$aid" --arg name "$aname" --arg status "$status_field" --arg size "$asize" \
     '. + [{ id: ($id|tonumber), name: $name, status: $status, size_bytes: ($size|tonumber) }]' \
     "$OUT/artifact-download-meta.json" > "$OUT/.tmp" && mv "$OUT/.tmp" "$OUT/artifact-download-meta.json"
done

# --- 6. Build the partial failure-report.json ---
duration_seconds=$(jq -r '
  (.run_started_at // .created_at // empty) as $s
  | (.updated_at // empty) as $e
  | if $s and $e then ((($e | fromdate) - ($s | fromdate))) else null end
' "$OUT/run.json" 2>/dev/null || echo null)

# Per-job log excerpt (REST gives us actual per-job logs, unlike A1's combined dump).
build_excerpt() {  # $1=job_id; prints excerpt to stdout
  local jid="$1" f="$OUT/logs/per-job/$1.log"
  [ -f "$f" ] || { echo ""; return; }
  tail -c "$LOG_EXCERPT_BYTES" "$f" \
    | tail -n "$LOG_EXCERPT_LINES" \
    | sed -E 's/(ghp_|gho_|ghu_|github_pat_)[A-Za-z0-9_]{20,}/[REDACTED-TOKEN]/g; s/AKIA[0-9A-Z]{16}/[REDACTED-AWS]/g'
}

failed_jobs_array='[]'
for job_id in "${failed_job_ids[@]}"; do
  excerpt=$(build_excerpt "$job_id")
  job_obj=$(jq --arg id "$job_id" '.jobs[] | select(.id == ($id|tonumber))' "$OUT/jobs.json")
  one=$(jq --arg excerpt "$excerpt" --argjson j "$job_obj" -n '
    $j | {
      job_id: .id,
      name: .name,
      conclusion: .conclusion,
      started_at: .started_at,
      completed_at: .completed_at,
      html_url: .html_url,
      failed_step: (
        ( .steps // [] )
        | map(select(.conclusion=="failure" or .conclusion=="cancelled" or .conclusion=="timed_out"))
        | first
        | if . == null then null
          else { name: .name, number: .number, log_excerpt: $excerpt }
          end
      )
    }
  ')
  failed_jobs_array=$(jq --argjson row "$one" '. + [$row]' <<<"$failed_jobs_array")
done

# evidence[]: per-job log files + per-artifact downloaded zips + (if present) run-logs.zip
log_evidence='[]'
for job_id in "${failed_job_ids[@]}"; do
  f="$OUT/logs/per-job/$job_id.log"
  [ -f "$f" ] || continue
  size=$(stat -c %s "$f")
  log_evidence=$(jq --arg uri "logs/per-job/$job_id.log" --arg size "$size" --arg jid "$job_id" '
    . + [{
      kind: "log_excerpt",
      label: ("per-job log: " + $jid),
      source: "github_log",
      uri: $uri,
      size_bytes: ($size|tonumber),
      content_type: "text/plain",
      summary: null
    }]' <<<"$log_evidence")
done
if [ -f "$OUT/logs/run-logs.zip" ]; then
  size=$(stat -c %s "$OUT/logs/run-logs.zip")
  log_evidence=$(jq --arg uri "logs/run-logs.zip" --arg size "$size" '
    . + [{
      kind: "other",
      label: "run-logs.zip",
      source: "github_log",
      uri: $uri,
      size_bytes: ($size|tonumber),
      content_type: "application/zip",
      summary: null
    }]' <<<"$log_evidence")
fi
artifact_evidence=$(jq '
  [ .[]
    | select(.status=="ok")
    | {
        kind: "other",
        label: ("artifact: " + .name),
        source: "failure_context_artifact",
        uri: ("artifacts/" + .name + ".zip"),
        size_bytes: .size_bytes,
        content_type: "application/zip",
        summary: null
      }
  ]' "$OUT/artifact-download-meta.json")

evidence_array=$(jq -n --argjson l "$log_evidence" --argjson a "$artifact_evidence" '$l + $a')

report_id="${REPO//\//-}-${UPSTREAM_RUN_ID}-${UPSTREAM_RUN_ATTEMPT}"
generated_at=$(date -u +%Y-%m-%dT%H:%M:%SZ)

run_obj=$(jq --arg repo "$REPO" --arg attempt "$UPSTREAM_RUN_ATTEMPT" --arg dur "$duration_seconds" '
  {
    repo: $repo,
    workflow_name: (.name // null),
    workflow_file: (.path // null),
    run_id: (.id // null),
    run_attempt: ($attempt|tonumber),
    run_url: (.html_url // null),
    event: (.event // null),
    branch: (.head_branch // null),
    commit_sha: (.head_sha // null),
    commit_short: ((.head_sha // "")[0:7]),
    commit_message_first_line: (.display_title // null),
    actor: (.actor.login // null),
    started_at: (.run_started_at // .created_at // null),
    completed_at: (.updated_at // null),
    duration_seconds: ($dur | tonumber? // null),
    conclusion: (.conclusion // null)
  }' "$OUT/run.json")

jq -n \
  --arg sv "0" \
  --arg rid "$report_id" \
  --arg gen "$generated_at" \
  --argjson run "$run_obj" \
  --argjson failed_jobs "$failed_jobs_array" \
  --argjson evidence "$evidence_array" \
  '{
    schema_version: $sv,
    report_id: $rid,
    generated_at: $gen,
    run: $run,
    failed_jobs: $failed_jobs,
    evidence: $evidence
  }' > "$OUT/failure-report-partial.json"

# --- 7. Collector self-meta ---
finished_at_epoch=$(date +%s)
jq -n \
  --arg approach "a2" \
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
echo "observe_a2 done status=$collector_status"
