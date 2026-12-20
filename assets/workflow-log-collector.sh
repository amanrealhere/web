#!/usr/bin/env bash
# Workflow-wide GitHub Actions step-log collector. Version 0.5.2
# Dependencies: bash, curl, jq, grep, sed, awk, coreutils.
set -Eeuo pipefail
IFS=$' \t\n'
API_VERSION="\${GITHUB_API_VERSION:-2026-03-10}"
API="${GITHUB_API_URL:-https://api.github.com}"
RETRIES="${LOG_COLLECTOR_CURL_RETRIES:-3}"
RETRY_DELAY="${LOG_COLLECTOR_CURL_RETRY_DELAY:-2}"
STEP_RETRIES="${LOG_COLLECTOR_STEP_RETRIES:-3}"
STEP_DELAY="${LOG_COLLECTOR_STEP_RETRY_DELAY:-3}"
TAG=""; OUTPUT=""; TAG_SET=0

usage() {
  cat <<USAGE
GitHub Actions Workflow Log Collector v$VERSION
  $0 [OPTIONS] [TAG]
  $0 --tag TAG
  $0 -TAG

RELEASE TAG
  --tag TAG, -t TAG   Publish both reports to the specified existing GitHub
                      Release. If the tag does not exist, publish to a
                      release tagged with GITHUB_RUN_ID and record the
                      requested-tag fallback in the release notes.
  -TAG                Shorthand for --tag TAG. Example: -app-v1.2.0
  No tag               Use the GITHUB_RUN_ID release.

OTHER OPTIONS
  --output FILE, -o FILE
                      Also write the verbose report to FILE. The essential
                      report remains in the collector's temporary directory.
  --help, -h           Display this help and exit.

REQUIRED ENVIRONMENT
  GITHUB_REPOSITORY    Repository in owner/name form.
  GITHUB_RUN_ID        GitHub Actions workflow run ID.
  GH_TOKEN or
  GITHUB_TOKEN         Token with Actions: read and Contents: write access.

OPTIONAL ENVIRONMENT
  GITHUB_RUN_ATTEMPT   Run attempt number (defaults to 1).
  GITHUB_WORKFLOW      Workflow name included in report metadata.
  GITHUB_SHA           Commit SHA included in report metadata and release.
  GITHUB_REF           Git ref included in report metadata.
  GITHUB_EVENT_NAME    Trigger event included in report metadata.
  GITHUB_API_URL       GitHub API base URL (defaults to https://api.github.com).
  GITHUB_API_VERSION   REST API version (defaults to 2026-03-10).
  LOG_COLLECTOR_CURL_RETRIES
                       curl GET retry count (defaults to 3).
  LOG_COLLECTOR_CURL_RETRY_DELAY
                       Delay between curl retries in seconds (defaults to 2).
  LOG_COLLECTOR_STEP_RETRIES
                       Step-log download attempts (defaults to 3).
  LOG_COLLECTOR_STEP_RETRY_DELAY
                       Delay between step-log attempts in seconds (defaults to 3).

REPORTS
  Verbose report       Collector output, complete HTTP diagnostics, response
                       headers/bodies, and downloaded workflow logs.
  Essential report     Run/job/step metadata, downloaded workflow logs, and
                       the collection summary.
  Both reports are uploaded as assets to the selected GitHub Release.
  All timestamps are displayed in India Standard Time (IST).

BEHAVIOR
  Every job returned for this workflow-run attempt is listed and numbered,
  including the active collector job. This script does not attempt to retrieve
  its own log while running; the complete final log is available after the job
  finishes. Other jobs' completed step logs are retrieved in step-number order.
  The collector identifies itself from the active job and runner metadata; it
  does not assume that it is the last job. Downloaded log bodies are copied
  without modification. No script-level redaction, masking, or censorship is
  applied to captured HTTP diagnostics or downloaded log bodies.

EXAMPLES
  $0
  $0 --tag app-a1b2c3d
  $0 -app-a1b2c3d
  $0 --output ./workflow-logs.log --tag app-a1b2c3d

EXIT STATUS
  0  Collection and publication completed without reported log errors.
  1  Collection was partial/failed or publication reported an error.
  2  Invalid arguments, missing required environment, or missing dependency.
USAGE
}
while (($#)); do
  case "$1" in
    --tag|-t)
      [[ $# -ge 2 && -n "$2" ]] || { echo 'ERROR: --tag requires a non-empty value.' >&2; exit 2; }
      (( TAG_SET == 0 )) || { echo 'ERROR: specify the release tag only once.' >&2; exit 2; }
      TAG="$2"; TAG_SET=1; shift 2 ;;
    --output|-o)
      [[ $# -ge 2 && -n "$2" ]] || { echo 'ERROR: --output requires a non-empty path.' >&2; exit 2; }
      OUTPUT="$2"; shift 2 ;;
    --help|-h) usage; exit 0 ;;
    --*) echo "ERROR: unknown option: $1" >&2; usage >&2; exit 2 ;;
    -?*)
      (( TAG_SET == 0 )) || { echo 'ERROR: specify the release tag only once.' >&2; exit 2; }
      TAG="$(printf '%s' "$1" | cut -c2-)"
      [[ -n "$TAG" ]] || { echo 'ERROR: shorthand tag cannot be empty.' >&2; exit 2; }
      TAG_SET=1; shift ;;
    *)
      (( TAG_SET == 0 )) || { echo 'ERROR: specify the release tag only once.' >&2; exit 2; }
      TAG="$1"; TAG_SET=1; shift ;;
  esac
done

REPO_FULL="${GITHUB_REPOSITORY:-}"
RUN_ID="${GITHUB_RUN_ID:-}"
ATTEMPT="${GITHUB_RUN_ATTEMPT:-1}"
TOKEN="${GH_TOKEN:-${GITHUB_TOKEN:-}}"
[[ -n "$REPO_FULL" && -n "$RUN_ID" && -n "$TOKEN" ]] || {
  echo 'ERROR: GITHUB_REPOSITORY, GITHUB_RUN_ID, and GH_TOKEN/GITHUB_TOKEN are required.' >&2; exit 2;
}
command -v curl >/dev/null || { echo 'ERROR: curl is required' >&2; exit 2; }
command -v jq >/dev/null || { echo 'ERROR: jq is required' >&2; exit 2; }
OWNER="${REPO_FULL%%/*}"; REPO="${REPO_FULL#*/}"
[[ -n "$OWNER" && -n "$REPO" && "$OWNER" != "$REPO" ]] || { echo "Invalid GITHUB_REPOSITORY: $REPO_FULL" >&2; exit 2; }

TMP_ROOT="${RUNNER_TEMP:-${TMPDIR:-/tmp}}"
WORK="$(mktemp -d "$TMP_ROOT/log-collector-${RUN_ID}-${ATTEMPT}.XXXXXX")"
VERBOSE_REPORT="${OUTPUT:-$WORK/workflow-logs-${RUN_ID}-attempt-${ATTEMPT}-verbose.log}"
ESSENTIAL_REPORT="$WORK/workflow-logs-${RUN_ID}-attempt-${ATTEMPT}-essential.log"
REPORT="$VERBOSE_REPORT"
mkdir -p "$(dirname "$REPORT")"; : > "$VERBOSE_REPORT"; : > "$ESSENTIAL_REPORT"
JOBS_ARRAY="$WORK/jobs-array.json"; JOBS_JSON="$WORK/jobs.json"; printf '[]\n' > "$JOBS_ARRAY"
ERRORS=0; JOBS=0; ATTEMPTS=0; SUCCEEDED=0; FAILED=0; SKIPPED=0; BYTES=0; FALLBACKS=0; INCOMPLETE_JOBS=0; SELF_ID_ERROR=0; COLLECTOR_JOB_ID=""; COLLECTOR_JOB_INDEX=0
# Verbose captures the complete collector console stream and HTTP diagnostics.
# Essential receives only run/job/step metadata, unmodified downloaded logs,
# and the final collection summary.
log_stream() { tee -a "$VERBOSE_REPORT"; }
emit() { printf '%s\n' "$*" | tee -a "$VERBOSE_REPORT"; }
essential() { printf '%s\n' "$*" >> "$ESSENTIAL_REPORT"; }
body_to_report() {
  local title="$1" file="$2"; emit "----- $title -----"
  if [[ -s "$file" ]]; then cat "$file" | log_stream; printf '\n' | log_stream >/dev/null; else emit '[empty body]'; fi
  emit "----- END $title -----"
}
# Seed the essential report with identifying metadata. Step bodies are appended
# byte-for-byte later; only surrounding labels and metadata are added.
{
  printf 'WORKFLOW LOG COLLECTION\n'
  printf 'Repository: %s\n' "$REPO_FULL"
  printf 'Workflow/run name: %s\n' "${GITHUB_WORKFLOW:-unknown}"
  printf 'Run ID: %s\nAttempt: %s\n' "$RUN_ID" "$ATTEMPT"
  printf 'Commit: %s\nRef: %s\nEvent: %s\n' "${GITHUB_SHA:-unknown}" "${GITHUB_REF:-unknown}" "${GITHUB_EVENT_NAME:-unknown}"
  printf 'Log collection started: %s\n\n' "$(TZ=Asia/Kolkata date '+%Y-%m-%d %H:%M:%S IST')"
} >> "$ESSENTIAL_REPORT"

# HTTP diagnostics are emitted verbatim to verbose only. Downloaded step-log bodies are never transformed.

# curl_call LABEL METHOD URL BODY_FILE AUTH(api|upload|none) [REQUEST_FILE] [CONTENT_TYPE] [FOLLOW(0|1)]
# Globals: STATUS CURL_RC HEADERS BODY VERBOSE REDIRECTS TRANSFER_BYTES ELAPSED.
curl_call() {
  local label="$1" method="$2" url="$3" out="$4" auth="$5" req="${6:-}" ctype="${7:-}" follow="${8:-0}"
  local headers="$WORK/headers.$$.${RANDOM}" verbose="$WORK/verbose.$$.${RANDOM}" trace="$WORK/trace.$$.${RANDOM}" meta rc
  local -a args
  : > "$headers"; : > "$verbose"; : > "$trace"; : > "$out"
  args=(--silent --show-error --trace-time --connect-timeout 30 --max-time 600 --max-redirs 10
        --request "$method" --dump-header "$headers" --output "$out"
        --write-out $'\n__META__%{http_code}\t%{num_redirects}\t%{size_download}\t%{time_total}\n')
  [[ "$method" != GET ]] || args+=(--retry "$RETRIES" --retry-delay "$RETRY_DELAY" --retry-connrefused)
  [[ "$follow" != 1 ]] || args+=(--location)
  if [[ "$auth" == api || "$auth" == upload ]]; then
    args+=(--header "Authorization: Bearer $TOKEN" --header 'Accept: application/vnd.github+json' --header "X-GitHub-Api-Version: $API_VERSION")
  else args+=(--header 'Accept: */*'); fi
  [[ -z "$ctype" ]] || args+=(--header "Content-Type: $ctype")
  [[ -z "$req" ]] || args+=(--data-binary "@$req")
  # Record complete API request/response traces and full curl diagnostics for
  # downloads and mutations. Temporary download URLs are displayed in full.
  if [[ "$method" == GET && "$auth" == api ]]; then args+=(--trace-ascii "$trace" --trace-time --trace-ids)
  else args+=(--verbose); fi

  emit ''; emit "========== HTTP: $label =========="; emit "$method $url"
  emit 'curl: full --trace-ascii for API GETs; --verbose for downloads and mutations; --connect-timeout 30, --max-time 600, --max-redirs 10'
  [[ "$method" != GET ]] || emit "GET retry policy: $RETRIES retries; delay ${RETRY_DELAY}s; retry connection refused"
  if [[ "$auth" == api || "$auth" == upload ]]; then emit "Authorization: Bearer $TOKEN"; emit 'Accept: application/vnd.github+json'; emit "X-GitHub-Api-Version: $API_VERSION"; else emit 'Authorization: not sent to download host'; fi
  [[ -z "$ctype" ]] || emit "Content-Type: $ctype"
  if [[ -n "$req" ]]; then
    req_bytes="$(wc -c < "$req" | tr -d ' ')"
    emit "Request body: $req (${req_bytes} bytes)"
    [[ "$ctype" != application/json ]] || body_to_report 'JSON REQUEST BODY' "$req"
  fi

  set +e; meta="$(curl "${args[@]}" "$url" 2>"$verbose")"; rc=$?; set -e
  STATUS="$(printf '%s' "$meta" | sed -n 's/.*__META__\([0-9][0-9][0-9]\).*/\1/p' | tail -n1)"; STATUS="${STATUS:-000}"
  REDIRECTS="$(printf '%s' "$meta" | awk -F '\t' '/__META__/ {print $2}' | tail -n1)"; REDIRECTS="${REDIRECTS:-0}"
  TRANSFER_BYTES="$(printf '%s' "$meta" | awk -F '\t' '/__META__/ {print $3}' | tail -n1)"; TRANSFER_BYTES="${TRANSFER_BYTES:-0}"
  ELAPSED="$(printf '%s' "$meta" | awk -F '\t' '/__META__/ {print $4}' | tail -n1)"; ELAPSED="${ELAPSED:-unknown}"
  CURL_RC="$rc"; HEADERS="$headers"
  emit "curl exit=$CURL_RC HTTP=$STATUS redirects=$REDIRECTS bytes=$TRANSFER_BYTES seconds=$ELAPSED"
  if [[ -s "$trace" ]]; then
    emit '--- full curl protocol trace (complete, unmodified) ---'
    cat "$trace" | log_stream
    emit '--- end full curl protocol trace ---'
  else
    emit '--- curl verbose diagnostics (complete, unmodified) ---'
    cat "$verbose" | log_stream
  fi
  emit '--- response headers (complete, unmodified) ---'
  [[ ! -s "$headers" ]] || cat "$headers" | log_stream
  (( rc == 0 )) || { emit "WARNING: curl transport exit code $rc"; ERRORS=$((ERRORS+1)); }
}

location_from_headers() {
  awk 'tolower($1)=="location:" {$1=""; sub(/^[[:space:]]+/,""); sub(/\r$/,""); v=$0} END {if(v!="") print v}' "$1"
}

# GitHub's step/job log endpoints return 302. Fetch the Location separately so
# the API bearer token is never forwarded to the temporary blob-download host.
download_redirected_log() {
  local label="$1" endpoint="$2" dest="$3" api_body="$WORK/api-redirect-$RANDOM.body" loc
  curl_call "$label: request redirect" GET "$endpoint" "$api_body" api
  if [[ "$STATUS" == 200 ]]; then cp "$api_body" "$dest"; return 0; fi
  if [[ "$STATUS" != 302 ]]; then body_to_report "$label API ERROR BODY" "$api_body"; return 1; fi
  loc="$(location_from_headers "$HEADERS")"
  if [[ -z "$loc" ]]; then emit "ERROR: $label returned 302 without Location"; return 1; fi
  curl_call "$label: fetch temporary log URL" GET "$loc" "$dest" none '' '' 1
  [[ "$STATUS" == 200 && "$CURL_RC" == 0 ]] || { body_to_report "$label DOWNLOAD ERROR BODY" "$dest"; return 1; }
  return 0
}

download_step() {
  local jid="$1" number="$2" name="$3" dest url attempt bytes
  dest="$WORK/step-${jid}-${number}.log"
  url="$API/repos/$OWNER/$REPO/actions/jobs/$jid/steps/$number/logs"
  ATTEMPTS=$((ATTEMPTS+1))
  emit ''; emit "---------------- STEP $number: $name ----------------"
  for ((attempt=1; attempt<=STEP_RETRIES; attempt++)); do
    emit "Step-log attempt $attempt/$STEP_RETRIES"
    if download_redirected_log "Step log job=$jid step=$number" "$url" "$dest"; then break; fi
    if (( attempt < STEP_RETRIES )); then emit "Retrying in ${STEP_DELAY}s"; sleep "$STEP_DELAY"; fi
  done
  if [[ ! -s "$dest" ]] || grep -Eiq '<Error>|BlobNotFound|<Code>[^<]*(NotFound|Forbidden)' "$dest" 2>/dev/null; then
    emit "STEP LOG FAILED: job=$jid step=$number"; body_to_report 'FAILED STEP RESPONSE BODY' "$dest"; FAILED=$((FAILED+1)); return 1
  fi
  bytes="$(wc -c < "$dest" | tr -d ' ')"; BYTES=$((BYTES+bytes)); SUCCEEDED=$((SUCCEEDED+1))
  emit "Step log retrieved: $bytes bytes"; emit '========== BEGIN ACTUAL STEP LOG BODY (UNMODIFIED) =========='
  essential "----- BEGIN STEP LOG: job=$jid step=$number name=$name -----"
  cat "$dest" | tee -a "$VERBOSE_REPORT"
  cat "$dest" >> "$ESSENTIAL_REPORT"; printf '\n' >> "$ESSENTIAL_REPORT"
  printf '\n' | log_stream >/dev/null
  emit '========== END ACTUAL STEP LOG BODY (UNMODIFIED) =========='
  essential "----- END STEP LOG: job=$jid step=$number -----"
}

fetch_jobs() {
  local page=1 file count next
  emit ''; emit '========== DISCOVER WORKFLOW JOBS =========='
  emit "Repository=$REPO_FULL run=$RUN_ID attempt=$ATTEMPT"
  while :; do
    file="$WORK/jobs-page-$page.json"
    curl_call "List jobs for run attempt page $page" GET "$API/repos/$OWNER/$REPO/actions/runs/$RUN_ID/attempts/$ATTEMPT/jobs?per_page=100&page=$page" "$file" api
    if [[ "$STATUS" != 200 || "$CURL_RC" != 0 ]] || ! jq -e '.jobs|type=="array"' "$file" >/dev/null 2>&1; then
      emit "ERROR: jobs API failed on page $page"; body_to_report 'JOBS API ERROR BODY' "$file"; ERRORS=$((ERRORS+1)); return 1
    fi
    body_to_report "RAW JOBS API PAGE $page" "$file"
    next="$WORK/jobs-array-next.json"; jq -s '.[0] + .[1].jobs' "$JOBS_ARRAY" "$file" > "$next"; mv "$next" "$JOBS_ARRAY"
    count="$(jq '.jobs|length' "$file")"; emit "Jobs on page $page: $count"
    (( count < 100 )) && break
    page=$((page+1))
  done
  # Retain every job in the report. The collector's own live log cannot
  # be retrieved while this script is still executing.
  jq -n --slurpfile jobs "$JOBS_ARRAY" '{jobs:$jobs[0]}' > "$JOBS_JSON"
  JOBS="$(jq '.jobs|length' "$JOBS_JSON")"
  local active_count runner_count
  active_count="$(jq '[.jobs[] | select(.status=="in_progress")] | length' "$JOBS_JSON")"
  runner_count=0
  if [[ -n "${RUNNER_NAME:-}" ]]; then
    runner_count="$(jq --arg runner "$RUNNER_NAME" '[.jobs[] | select(.runner_name==$runner)] | length' "$JOBS_JSON")"
  fi

  # Prefer the unique runner assigned to this executing job. If runner
  # metadata is not uniquely available, fall back to a single in-progress
  # job. Never infer identity from job order or assume the collector is last.
  if [[ "$runner_count" == 1 ]]; then
    COLLECTOR_JOB_ID="$(jq -r --arg runner "$RUNNER_NAME" '.jobs[] | select(.runner_name==$runner) | .id' "$JOBS_JSON")"
    emit "Identified collector by unique runner name: $RUNNER_NAME (job $COLLECTOR_JOB_ID)"
  elif [[ "$active_count" == 1 ]]; then
    COLLECTOR_JOB_ID="$(jq -r '.jobs[] | select(.status=="in_progress") | .id' "$JOBS_JSON")"
    emit "Identified the only in-progress job as the collector: $COLLECTOR_JOB_ID"
  else
    emit "ERROR: cannot uniquely identify collector: active jobs=$active_count; jobs matching this runner=$runner_count."
    emit "The collector will not guess based on job order; refusing to omit or misidentify a job."
    SELF_ID_ERROR=1; ERRORS=$((ERRORS+1)); return 1
  fi
  emit "All workflow jobs retained for reporting: $JOBS (collector included)."
}

process_jobs() {
  local objfile job jid name status conclusion started completed n detail url step job_index=0 index=0 marker
  local ordered="$WORK/jobs-ordered.json"
  jq '.jobs |= sort_by([if .started_at then 0 else 1 end, (.started_at // ""), (.id|tostring)])' "$JOBS_JSON" > "$ordered"
  emit ''
  emit '================ JOB INDEX — ALL WORKFLOW JOBS ================'
  emit "Total jobs: $JOBS (collector included)"
  essential ''
  essential 'JOB INDEX — ALL WORKFLOW JOBS'
  essential "Total jobs: $JOBS (collector included)"
  while IFS= read -r job; do
    index=$((index+1))
    jid="$(jq -r '.id' <<< "$job")"
    name="$(jq -r '.name // "(unnamed job)"' <<< "$job")"
    status="$(jq -r '.status // "unknown"' <<< "$job")"
    conclusion="$(jq -r '.conclusion // "null"' <<< "$job")"
    marker=""
    if [[ "$jid" == "$COLLECTOR_JOB_ID" ]]; then marker=" [COLLECTOR — OWN LOG DEFERRED]"; COLLECTOR_JOB_INDEX="$index"; fi
    emit "$(printf '%02d' "$index")/$JOBS  $name | id=$jid | status=$status | conclusion=$conclusion$marker"
    essential "$(printf '%02d' "$index")/$JOBS  $name | id=$jid | status=$status | conclusion=$conclusion$marker"
  done < <(jq -c '.jobs[]' "$ordered")
  emit '================ END JOB INDEX ================'
  essential 'END JOB INDEX'
  while IFS= read -r objfile; do
    job_index=$((job_index+1))
    job="$(cat "$objfile")"; jid="$(jq -r '.id // empty' <<< "$job")"; name="$(jq -r '.name // "(unnamed job)"' <<< "$job")"
    status="$(jq -r '.status // "unknown"' <<< "$job")"; conclusion="$(jq -r '.conclusion // "null"' <<< "$job")"
    started="$(jq -r '.started_at // "unknown"' <<< "$job")"; completed="$(jq -r '.completed_at // "not completed"' <<< "$job")"
    n="$(jq '(.steps // [])|length' <<< "$job")"
    emit ''; emit '################################################################'
    emit "JOB $job_index OF $JOBS — $name"; emit "Job number: $job_index of $JOBS"; emit "Job ID: $jid"; emit "Status: $status"; emit "Conclusion: $conclusion"
    emit "Runner: $(jq -r '.runner_name // "unknown"' <<< "$job") (ID $(jq -r '.runner_id // "unknown"' <<< "$job"))"
    emit "Job started: $(TZ=Asia/Kolkata date -d "$started" "+%Y-%m-%d %H:%M:%S IST" 2>/dev/null || printf "%s" "$started")"; emit "Job completed: $(TZ=Asia/Kolkata date -d "$completed" "+%Y-%m-%d %H:%M:%S IST" 2>/dev/null || printf "%s" "$completed")"; emit "Step summaries: $n"
    essential "JOB $job_index OF $JOBS — $name | id=$jid | status=$status | conclusion=$conclusion"
    essential "Runner: $(jq -r '.runner_name // "unknown"' <<< "$job")"
    essential "Job started: $(TZ=Asia/Kolkata date -d "$started" "+%Y-%m-%d %H:%M:%S IST" 2>/dev/null || printf "%s" "$started")"
    essential "Job completed: $(TZ=Asia/Kolkata date -d "$completed" "+%Y-%m-%d %H:%M:%S IST" 2>/dev/null || printf "%s" "$completed")"
    [[ -n "$jid" ]] || { emit 'ERROR: job ID missing'; ERRORS=$((ERRORS+1)); continue; }
    if [[ "$jid" == "$COLLECTOR_JOB_ID" ]]; then
      emit ''
      emit 'THIS IS THE LOG-COLLECTOR JOB.'
      emit 'It is included in the workflow job count and numbering.'
      emit 'This script does not retrieve its own log while it is running; the complete final log is available only after the collector job finishes.'
      emit 'Other jobs are still processed normally, regardless of this job position.'
      essential '  THIS IS THE LOG-COLLECTOR JOB.'
      essential '  Included in total job count and numbering. This script does not retrieve its own log while running; the complete final log is available after the collector job finishes.'
      continue
    fi
    if [[ "$status" != completed ]]; then
      INCOMPLETE_JOBS=$((INCOMPLETE_JOBS+1))
      if (( n == 0 )); then
        emit "Job is not completed (status=$status); it remains listed and numbered, but no log is available to collect yet."
        essential "  Job not completed (status=$status); listed and numbered, no log retrieved yet."
        continue
      fi
    fi
    if (( n == 0 )); then
      detail="$WORK/job-$jid.json"; url="$API/repos/$OWNER/$REPO/actions/jobs/$jid"
      local detail_try
      for ((detail_try=1; detail_try<=3; detail_try++)); do
        emit "Step metadata fallback lookup for job $jid: attempt $detail_try/3"
        curl_call "Get individual job details $jid" GET "$url" "$detail" api
        if [[ "$STATUS" == 200 && "$CURL_RC" == 0 ]] && jq -e '.steps|type=="array"' "$detail" >/dev/null 2>&1; then
          job="$(cat "$detail")"; n="$(jq '(.steps // [])|length' <<< "$job")"
          if (( n > 0 )); then body_to_report "INDIVIDUAL JOB DETAILS $jid" "$detail"; break; fi
        fi
        (( detail_try == 3 )) || sleep 2
      done
    fi
    if (( n == 0 )); then
      if [[ "$status" == completed && "$conclusion" != skipped ]]; then
        FALLBACKS=$((FALLBACKS+1)); emit 'No step summaries: trying complete job-log fallback.'
        local fallback="$WORK/job-$jid-fallback.log"
        if download_redirected_log "Complete job log fallback job=$jid" "$API/repos/$OWNER/$REPO/actions/jobs/$jid/logs" "$fallback"; then
          emit '--------------- BEGIN ACTUAL COMPLETE JOB LOG (UNMODIFIED) ---------------'
          essential "----- BEGIN COMPLETE JOB LOG: job=$jid name=$name -----"
          cat "$fallback" | tee -a "$VERBOSE_REPORT"
          cat "$fallback" >> "$ESSENTIAL_REPORT"; printf '\n' >> "$ESSENTIAL_REPORT"
          emit '--------------- END ACTUAL COMPLETE JOB LOG (UNMODIFIED) ---------------'
          essential "----- END COMPLETE JOB LOG: job=$jid -----"
        else emit 'Complete job-log fallback failed.'; ERRORS=$((ERRORS+1)); fi
      elif [[ "$conclusion" == skipped ]]; then emit 'Job skipped; no job log expected.'
      else emit "No step summaries for non-completed job ($status); job log may not yet be available."; ERRORS=$((ERRORS+1)); fi
      continue
    fi
    local unfinished
    unfinished="$(jq '[.steps[]?|select(.status!="completed")]|length' <<< "$job")"
    if (( unfinished > 0 )); then emit "Not-yet-completed steps excluded: $unfinished (collector step/future/in-progress)."; SKIPPED=$((SKIPPED+unfinished)); fi
    while IFS= read -r step; do
      local sn sname sstatus sconclusion sstarted scompleted
      sn="$(jq -r '.number // empty' <<< "$step")"; sname="$(jq -r '.name // "(unnamed step)"' <<< "$step")"
      sstatus="$(jq -r '.status // "unknown"' <<< "$step")"; sconclusion="$(jq -r '.conclusion // "null"' <<< "$step")"
      sstarted="$(jq -r '.started_at // "unknown"' <<< "$step")"; scompleted="$(jq -r '.completed_at // "unknown"' <<< "$step")"
      emit ''; emit "STEP $sn: $sname"; emit "Number=$sn Status=$sstatus Conclusion=$sconclusion Step started=$(TZ=Asia/Kolkata date -d "$sstarted" "+%Y-%m-%d %H:%M:%S IST" 2>/dev/null || printf "%s" "$sstarted") Step completed=$(TZ=Asia/Kolkata date -d "$scompleted" "+%Y-%m-%d %H:%M:%S IST" 2>/dev/null || printf "%s" "$scompleted")"
      essential "  STEP $sn: $sname | status=$sstatus | conclusion=$sconclusion"
      essential "  Step started: $(TZ=Asia/Kolkata date -d "$sstarted" "+%Y-%m-%d %H:%M:%S IST" 2>/dev/null || printf "%s" "$sstarted")"
      essential "  Step completed: $(TZ=Asia/Kolkata date -d "$scompleted" "+%Y-%m-%d %H:%M:%S IST" 2>/dev/null || printf "%s" "$scompleted")"
      if [[ "$sconclusion" == skipped ]]; then emit 'Skipped step; no log expected.'; essential '  Step log skipped.'; SKIPPED=$((SKIPPED+1)); continue; fi
      [[ "$sn" =~ ^[0-9]+$ ]] || { emit 'ERROR: invalid step number'; FAILED=$((FAILED+1)); continue; }
      download_step "$jid" "$sn" "$sname" || true
    done < <(jq -c '(.steps//[])|map(select(.status=="completed"))|sort_by(.number)[]' <<< "$job")
  done < <(jq -c '.jobs[]' "$ordered" | while IFS= read -r j; do f="$WORK/job-object-$RANDOM.json"; printf '%s\n' "$j" > "$f"; printf '%s\n' "$f"; done)
}

release_lookup() {
  local tag="$1" encoded="$WORK/tag-$RANDOM.txt" response="$WORK/release-$RANDOM.json"
  jq -rn --arg t "$tag" '$t|@uri' > "$encoded"
  local escaped; escaped="$(cat "$encoded")"
  curl_call "Look up release tag $tag" GET "$API/repos/$OWNER/$REPO/releases/tags/$escaped" "$response" api
  LOOKUP_STATUS="$STATUS"; LOOKUP_RC="$CURL_RC"; LOOKUP_BODY="$response"
}

select_release() {
  local selected="$RUN_ID" fallback=1 id body="$WORK/release-request.json" response="$WORK/release-response.json"
  FALLBACK_USED=0
  FALLBACK_NOTICE="The requested release tag $TAG was unavailable; this report is being published to run-ID release tag $RUN_ID."
  if [[ -n "$TAG" ]]; then
    release_lookup "$TAG"
    if [[ "$LOOKUP_STATUS" == 200 ]] && jq -e '.id and .upload_url' "$LOOKUP_BODY" >/dev/null; then
      selected="$TAG"; fallback=0; cp "$LOOKUP_BODY" "$WORK/selected-release.json"; body_to_report 'REQUESTED RELEASE RESPONSE' "$LOOKUP_BODY"
    elif [[ "$LOOKUP_STATUS" == 404 && "$LOOKUP_RC" == 0 ]]; then
      body_to_report 'REQUESTED RELEASE NOT FOUND' "$LOOKUP_BODY"; emit "Requested tag $TAG is unavailable; using run-ID release tag $RUN_ID."; FALLBACK_USED=1
    else body_to_report 'REQUESTED RELEASE LOOKUP ERROR' "$LOOKUP_BODY"; ERRORS=$((ERRORS+1)); return 1; fi
  fi
  if (( fallback )); then
    release_lookup "$RUN_ID"
    if [[ "$LOOKUP_STATUS" == 200 ]] && jq -e '.id and .upload_url' "$LOOKUP_BODY" >/dev/null; then
      cp "$LOOKUP_BODY" "$WORK/selected-release.json"; id="$(jq -r '.id' "$LOOKUP_BODY")"; body_to_report 'RUN-ID RELEASE RESPONSE' "$LOOKUP_BODY"
      if (( FALLBACK_USED )); then
        release_notes="$(jq -r '.body // ""' "$LOOKUP_BODY")"
        if [[ "$release_notes" != *"$FALLBACK_NOTICE"* ]]; then
          release_notes="$release_notes

### Release tag fallback

$FALLBACK_NOTICE

Requested tag: $TAG
Fallback release tag: $RUN_ID"
        fi
        jq -n --arg body "$release_notes" '{body:$body,make_latest:"true"}' > "$body"
      else
        jq -n '{make_latest:"true"}' > "$body"
      fi
      curl_call 'Update run-ID release metadata' PATCH "$API/repos/$OWNER/$REPO/releases/$id" "$response" api "$body" application/json
      if [[ "$STATUS" == 200 ]]; then cp "$response" "$WORK/selected-release.json"; body_to_report 'SET LATEST RELEASE RESPONSE' "$response"; else body_to_report 'SET LATEST RELEASE ERROR' "$response"; ERRORS=$((ERRORS+1)); fi
    elif [[ "$LOOKUP_STATUS" == 404 && "$LOOKUP_RC" == 0 ]]; then
      body_to_report 'RUN-ID RELEASE NOT FOUND' "$LOOKUP_BODY"
      release_notes="Workflow-wide diagnostic logs. Repository: $REPO_FULL; run: $RUN_ID; attempt: $ATTEMPT; workflow: ${GITHUB_WORKFLOW:-unknown}; commit: ${GITHUB_SHA:-unknown}"
      if (( FALLBACK_USED )); then release_notes="$release_notes

### Release tag fallback

$FALLBACK_NOTICE

Requested tag: $TAG
Fallback release tag: $RUN_ID"; fi
      jq -n --arg tag "$RUN_ID" --arg name "Workflow logs — run $RUN_ID (attempt $ATTEMPT)" --arg body "$release_notes" --arg target "${GITHUB_SHA:-main}" '{tag_name:$tag,target_commitish:$target,name:$name,body:$body,draft:false,prerelease:false,make_latest:"true"}' > "$body"
      curl_call "Create fallback release $RUN_ID at workflow commit" POST "$API/repos/$OWNER/$REPO/releases" "$response" api "$body" application/json
      if [[ "$STATUS" == 201 ]] && jq -e '.id and .upload_url' "$response" >/dev/null; then
        cp "$response" "$WORK/selected-release.json"; body_to_report 'CREATE RELEASE RESPONSE' "$response"
      elif [[ "$STATUS" == 403 || "$STATUS" == 404 ]]; then
        body_to_report 'CREATE RELEASE AT WORKFLOW COMMIT FAILED; RETRYING DEFAULT BRANCH' "$response"
        emit 'Retrying release creation without target_commitish so GitHub uses the repository default branch.'
        release_notes="Workflow-wide diagnostic logs. Repository: $REPO_FULL; run: $RUN_ID; attempt: $ATTEMPT; workflow: ${GITHUB_WORKFLOW:-unknown}; commit: ${GITHUB_SHA:-unknown}. Release tag target defaults to the repository default branch."
        if (( FALLBACK_USED )); then release_notes="$release_notes

### Release tag fallback

$FALLBACK_NOTICE

Requested tag: $TAG
Fallback release tag: $RUN_ID"; fi
        jq -n --arg tag "$RUN_ID" --arg name "Workflow logs — run $RUN_ID (attempt $ATTEMPT)" --arg body "$release_notes" '{tag_name:$tag,name:$name,body:$body,draft:false,prerelease:false,make_latest:"true"}' > "$body"
        curl_call "Create fallback release $RUN_ID on default branch" POST "$API/repos/$OWNER/$REPO/releases" "$response" api "$body" application/json
        if [[ "$STATUS" == 201 ]] && jq -e '.id and .upload_url' "$response" >/dev/null; then
          cp "$response" "$WORK/selected-release.json"; body_to_report 'CREATE RELEASE DEFAULT-BRANCH FALLBACK RESPONSE' "$response"
        else body_to_report 'CREATE RELEASE FALLBACK ERROR' "$response"; ERRORS=$((ERRORS+1)); return 1; fi
      else body_to_report 'CREATE RELEASE ERROR' "$response"; ERRORS=$((ERRORS+1)); return 1; fi
    else body_to_report 'RUN-ID RELEASE LOOKUP ERROR' "$LOOKUP_BODY"; ERRORS=$((ERRORS+1)); return 1; fi
  fi
  SELECTED_TAG="$selected"; RELEASE_ID="$(jq -r '.id' "$WORK/selected-release.json")"
  UPLOAD_URL="$(jq -r '.upload_url' "$WORK/selected-release.json" | sed 's/{?name,label}$//')"
  RELEASE_HTML="$(jq -r '.html_url // ""' "$WORK/selected-release.json")"
  emit "Selected release: tag=$SELECTED_TAG id=$RELEASE_ID url=$RELEASE_HTML"
}

publish_report() {
  local stamp short_sha base file suffix asset existing page assets="$WORK/assets.json"
  local upload_body="$WORK/upload.json" verify="$WORK/verify.json" size actual_size
  stamp="$(TZ=Asia/Kolkata date '+%Y%m%d-%H%M%S')"
  short_sha="${GITHUB_SHA:-unknown}"; short_sha="${short_sha:0:7}"
  base="${OWNER}_${REPO}_${RUN_ID}_${stamp}_${short_sha}"
  page=1; existing='[]'
  while :; do
    curl_call "List release assets page $page" GET "$API/repos/$OWNER/$REPO/releases/$RELEASE_ID/assets?per_page=100&page=$page" "$assets" api
    [[ "$STATUS" == 200 && "$CURL_RC" == 0 ]] || { body_to_report 'LIST ASSETS ERROR' "$assets"; ERRORS=$((ERRORS+1)); return 1; }
    existing="$(jq -s '.[0] + .[1]' <(printf '%s' "$existing") "$assets")"
    (( $(jq 'length' "$assets") < 100 )) && break
    page=$((page+1))
  done
  body_to_report 'CURRENT RELEASE ASSETS' "$assets"
  for file in "$VERBOSE_REPORT" "$ESSENTIAL_REPORT"; do
    local kind encoded endpoint snapshot
    if [[ "$file" == "$VERBOSE_REPORT" ]]; then kind=verbose; else kind=essential; fi
    # Freeze each report before measuring/uploading it. Console diagnostics must
    # never mutate the bytes being verified.
    snapshot="$WORK/upload-${kind}.log"
    cp "$file" "$snapshot"
    suffix=0; asset="${base}-${kind}.log"
    while jq -e --arg n "$asset" 'any(.[]; .name==$n)' <<< "$existing" >/dev/null; do suffix=$((suffix+1)); asset="${base}-${kind}-${suffix}.log"; done
    size="$(wc -c < "$snapshot" | tr -d ' ')"
    emit "Uploading $kind report: $asset ($size bytes)"
    encoded="$(jq -rn --arg n "$asset" '$n|@uri')"; endpoint="$UPLOAD_URL?name=$encoded"
    curl_call "Upload $kind report $asset" POST "$endpoint" "$upload_body" upload "$snapshot" 'text/plain; charset=utf-8'
    body_to_report "$kind REPORT UPLOAD RESPONSE" "$upload_body"
    [[ "$STATUS" == 201 && "$CURL_RC" == 0 ]] || { ERRORS=$((ERRORS+1)); return 1; }
    curl_call "Verify uploaded $kind report" GET "$API/repos/$OWNER/$REPO/releases/$RELEASE_ID" "$verify" api
    [[ "$STATUS" == 200 ]] || { body_to_report "$kind REPORT VERIFICATION ERROR" "$verify"; ERRORS=$((ERRORS+1)); return 1; }
    actual_size="$(jq -r --arg n "$asset" '.assets[]?|select(.name==$n)|.size' "$verify" | head -n1)"
    if [[ "$actual_size" != "$size" ]]; then emit "ERROR: $kind report size mismatch; expected=$size actual=${actual_size:-missing}"; ERRORS=$((ERRORS+1)); return 1; fi
    emit "VERIFIED: $asset ($actual_size bytes)"
    existing="$(jq -s '.[0] + [.[1].assets[]?]' <(printf '%s' "$existing") "$verify")"
  done
}

record_release_destination() {
  local result="$1" selected="${SELECTED_TAG:-}" release_id="${RELEASE_ID:-}" release_url="${RELEASE_HTML:-}" reason
  if [[ "$result" == selected ]]; then
    if (( FALLBACK_USED )); then
      reason="Requested tag $TAG was unavailable; selected the run-ID fallback."
    elif [[ -n "$TAG" ]]; then
      reason="Requested release tag was found and selected."
    else
      reason="No release tag was supplied; selected the workflow run-ID release."
    fi
    {
      printf 'RELEASE DESTINATION\n'
      printf 'Selected release tag: %s\n' "$selected"
      printf 'Release ID: %s\n' "$release_id"
      printf 'Release URL: %s\n' "${release_url:-unavailable}"
      printf 'Selection: %s\n\n' "$reason"
    } > "$WORK/release-destination.txt"
  else
    {
      printf 'RELEASE DESTINATION\n'
      printf 'Selected release: NONE\n'
      printf 'Reason: release selection failed; no report upload destination was selected.\n\n'
    } > "$WORK/release-destination.txt"
  fi
  # Prepend after collection and release selection, so both reports state the
  # actual destination before their job details and before being uploaded.
  for report_file in "$VERBOSE_REPORT" "$ESSENTIAL_REPORT"; do
    local combined="$WORK/prepend-$(basename "$report_file")"
    cat "$WORK/release-destination.txt" "$report_file" > "$combined"
    cat "$combined" > "$report_file"
  done
}

emit '================================================================'
emit 'GITHUB ACTIONS WORKFLOW-WIDE LOG COLLECTOR'
emit 'REPORT GUIDE'
emit '  1. Run metadata and automatic collector identity detection'
emit '  2. Workflow-job discovery (complete paginated API response)'
emit '  3. Numbered index of every job, including this collector'
emit '  4. Detailed job sections; completed step logs are nested under each job'
emit '  5. Collection summary and release publication'
emit '================================================================'
emit "Version: $VERSION"
emit "Log collection started: $(TZ=Asia/Kolkata date '+%Y-%m-%d %H:%M:%S IST')"
emit "Repository: $REPO_FULL"
emit "Workflow: ${GITHUB_WORKFLOW:-unknown}"
emit "Run ID: $RUN_ID | Attempt: $ATTEMPT"
emit "Commit: ${GITHUB_SHA:-unknown} | Ref: ${GITHUB_REF:-unknown} | Event: ${GITHUB_EVENT_NAME:-unknown}"
emit "Runner: ${RUNNER_NAME:-unknown} | OS: ${RUNNER_OS:-unknown} | Arch: ${RUNNER_ARCH:-unknown}"
emit "Collector job identity: automatic detection from unique runner metadata, with a single-active-job fallback"
emit "Requested release tag: ${TAG:-<none; run ID fallback>}"
emit "API: $API | Version: $API_VERSION"
emit "Verbose report: $VERBOSE_REPORT"; emit "Essential report: $ESSENTIAL_REPORT"
emit 'curl diagnostics: complete API GET traces and full curl verbose output for downloads and mutations; response headers and transfer metadata are captured.'
emit 'Verbose report includes complete collector diagnostics, HTTP traces, response headers/bodies, and unmodified downloaded job logs. Essential report contains run/job/step metadata, unmodified downloaded logs, and collection summary.'; emit 'No script-level redaction, masking, censorship, or content filtering is applied to captured diagnostics or downloaded log bodies.'

if fetch_jobs; then
  if ! process_jobs; then emit 'ERROR: Unexpected job-processing failure; continuing to publish partial report.'; ERRORS=$((ERRORS+1)); fi
else emit 'WARNING: Job discovery failed; continuing to publish diagnostics collected so far.'; fi

emit ''; emit '================ COLLECTION SUMMARY ================'
emit "Jobs discovered: $JOBS (collector included)"; emit "Job numbering: 1 through $JOBS (start-time order; no job removed from the total)"; emit "Collector job: $COLLECTOR_JOB_ID (job $COLLECTOR_JOB_INDEX of $JOBS)"; emit "Collector job log: deferred; this script does not retrieve its own log while running"; emit "Step log attempts: $ATTEMPTS"; emit "Step logs retrieved: $SUCCEEDED"; emit "Step log failures: $FAILED"; emit "Other jobs not completed yet: $INCOMPLETE_JOBS"; emit "Steps excluded (not completed/skipped): $SKIPPED"; emit "Whole-job fallbacks: $FALLBACKS"; emit "Step-log bytes: $BYTES"; emit "Other errors: $ERRORS"
emit "Log collection finished: $(TZ=Asia/Kolkata date '+%Y-%m-%d %H:%M:%S IST')"
{
  printf '\nCOLLECTION SUMMARY\n'
  printf 'Jobs discovered: %s (collector included)\nJob numbering: 1 through %s (start-time order; no job removed from the total)\nCollector job: %s (job %s of %s)\nCollector job log: deferred; this script does not retrieve its own log while running\nStep-log attempts: %s\nStep logs retrieved: %s\nStep log failures: %s\nOther jobs not completed yet: %s\nSteps skipped/excluded: %s\nWhole-job fallbacks: %s\nStep-log bytes: %s\nOther errors: %s\n' "$JOBS" "$JOBS" "$COLLECTOR_JOB_ID" "$COLLECTOR_JOB_INDEX" "$JOBS" "$ATTEMPTS" "$SUCCEEDED" "$FAILED" "$INCOMPLETE_JOBS" "$SKIPPED" "$FALLBACKS" "$BYTES" "$ERRORS"
  printf 'Log collection finished: %s\n' "$(TZ=Asia/Kolkata date '+%Y-%m-%d %H:%M:%S IST')"
} >> "$ESSENTIAL_REPORT"

if (( SELF_ID_ERROR )); then
  record_release_destination failed
  emit 'FATAL: refusing to publish reports because the collector job could not be identified safely.'
elif select_release; then
  record_release_destination selected
  publish_report || true
else
  record_release_destination failed
  emit 'ERROR: release selection failed; report remains available locally.'
fi

emit ''; emit '================ FINAL RESULT ================'
emit "Verbose report: $VERBOSE_REPORT"; emit "Essential report: $ESSENTIAL_REPORT"; emit "Jobs: $JOBS | Retrieved step logs: $SUCCEEDED/$ATTEMPTS | Failed step logs: $FAILED | Other errors: $ERRORS"
[[ -z "${RELEASE_HTML:-}" ]] || emit "Release: $RELEASE_HTML"
if (( ERRORS > 0 || FAILED > 0 )); then emit 'COLLECTOR RESULT: PARTIAL/FAILED'; exit 1; fi
emit 'COLLECTOR RESULT: SUCCESS'; exit 0
\n\t'

# Catch unexpected failures that are not handled by the script's normal
# API/collection error paths. Always print to the Actions console; also append
# to the verbose report when it has already been initialized.
collector_unexpected_error() {
  local status="$1" line="$2" command="$3"
  trap - ERR
  printf 'FATAL: unexpected command failure (exit %s) at script line %s: %s\n' \
    "$status" "$line" "$command" >&2
  if [[ -n "${VERBOSE_REPORT:-}" ]]; then
    printf 'FATAL: unexpected command failure (exit %s) at script line %s: %s\n' \
      "$status" "$line" "$command" >> "$VERBOSE_REPORT" 2>/dev/null || true
  fi
  exit "$status"
}
trap 'collector_unexpected_error "$?" "$LINENO" "$BASH_COMMAND"' ERR

VERSION=0.5.2
API_VERSION="${GITHUB_API_VERSION:-2026-03-10}"
API="${GITHUB_API_URL:-https://api.github.com}"
RETRIES="${LOG_COLLECTOR_CURL_RETRIES:-3}"
RETRY_DELAY="${LOG_COLLECTOR_CURL_RETRY_DELAY:-2}"
STEP_RETRIES="${LOG_COLLECTOR_STEP_RETRIES:-3}"
STEP_DELAY="${LOG_COLLECTOR_STEP_RETRY_DELAY:-3}"
TAG=""; OUTPUT=""; TAG_SET=0

usage() {
  cat <<USAGE
GitHub Actions Workflow Log Collector v$VERSION
  $0 [OPTIONS] [TAG]
  $0 --tag TAG
  $0 -TAG

RELEASE TAG
  --tag TAG, -t TAG   Publish both reports to the specified existing GitHub
                      Release. If the tag does not exist, publish to a
                      release tagged with GITHUB_RUN_ID and record the
                      requested-tag fallback in the release notes.
  -TAG                Shorthand for --tag TAG. Example: -app-v1.2.0
  No tag               Use the GITHUB_RUN_ID release.

OTHER OPTIONS
  --output FILE, -o FILE
                      Also write the verbose report to FILE. The essential
                      report remains in the collector's temporary directory.
  --help, -h           Display this help and exit.

REQUIRED ENVIRONMENT
  GITHUB_REPOSITORY    Repository in owner/name form.
  GITHUB_RUN_ID        GitHub Actions workflow run ID.
  GH_TOKEN or
  GITHUB_TOKEN         Token with Actions: read and Contents: write access.

OPTIONAL ENVIRONMENT
  GITHUB_RUN_ATTEMPT   Run attempt number (defaults to 1).
  GITHUB_WORKFLOW      Workflow name included in report metadata.
  GITHUB_SHA           Commit SHA included in report metadata and release.
  GITHUB_REF           Git ref included in report metadata.
  GITHUB_EVENT_NAME    Trigger event included in report metadata.
  GITHUB_API_URL       GitHub API base URL (defaults to https://api.github.com).
  GITHUB_API_VERSION   REST API version (defaults to 2026-03-10).
  LOG_COLLECTOR_CURL_RETRIES
                       curl GET retry count (defaults to 3).
  LOG_COLLECTOR_CURL_RETRY_DELAY
                       Delay between curl retries in seconds (defaults to 2).
  LOG_COLLECTOR_STEP_RETRIES
                       Step-log download attempts (defaults to 3).
  LOG_COLLECTOR_STEP_RETRY_DELAY
                       Delay between step-log attempts in seconds (defaults to 3).

REPORTS
  Verbose report       Collector output, complete HTTP diagnostics, response
                       headers/bodies, and downloaded workflow logs.
  Essential report     Run/job/step metadata, downloaded workflow logs, and
                       the collection summary.
  Both reports are uploaded as assets to the selected GitHub Release.
  All timestamps are displayed in India Standard Time (IST).

BEHAVIOR
  Every job returned for this workflow-run attempt is listed and numbered,
  including the active collector job. This script does not attempt to retrieve
  its own log while running; the complete final log is available after the job
  finishes. Other jobs' completed step logs are retrieved in step-number order.
  The collector identifies itself from the active job and runner metadata; it
  does not assume that it is the last job. Downloaded log bodies are copied
  without modification. No script-level redaction, masking, or censorship is
  applied to captured HTTP diagnostics or downloaded log bodies.

EXAMPLES
  $0
  $0 --tag app-a1b2c3d
  $0 -app-a1b2c3d
  $0 --output ./workflow-logs.log --tag app-a1b2c3d

EXIT STATUS
  0  Collection and publication completed without reported log errors.
  1  Collection was partial/failed or publication reported an error.
  2  Invalid arguments, missing required environment, or missing dependency.
USAGE
}
while (($#)); do
  case "$1" in
    --tag|-t)
      [[ $# -ge 2 && -n "$2" ]] || { echo 'ERROR: --tag requires a non-empty value.' >&2; exit 2; }
      (( TAG_SET == 0 )) || { echo 'ERROR: specify the release tag only once.' >&2; exit 2; }
      TAG="$2"; TAG_SET=1; shift 2 ;;
    --output|-o)
      [[ $# -ge 2 && -n "$2" ]] || { echo 'ERROR: --output requires a non-empty path.' >&2; exit 2; }
      OUTPUT="$2"; shift 2 ;;
    --help|-h) usage; exit 0 ;;
    --*) echo "ERROR: unknown option: $1" >&2; usage >&2; exit 2 ;;
    -?*)
      (( TAG_SET == 0 )) || { echo 'ERROR: specify the release tag only once.' >&2; exit 2; }
      TAG="$(printf '%s' "$1" | cut -c2-)"
      [[ -n "$TAG" ]] || { echo 'ERROR: shorthand tag cannot be empty.' >&2; exit 2; }
      TAG_SET=1; shift ;;
    *)
      (( TAG_SET == 0 )) || { echo 'ERROR: specify the release tag only once.' >&2; exit 2; }
      TAG="$1"; TAG_SET=1; shift ;;
  esac
done

REPO_FULL="${GITHUB_REPOSITORY:-}"
RUN_ID="${GITHUB_RUN_ID:-}"
ATTEMPT="${GITHUB_RUN_ATTEMPT:-1}"
TOKEN="${GH_TOKEN:-${GITHUB_TOKEN:-}}"
[[ -n "$REPO_FULL" && -n "$RUN_ID" && -n "$TOKEN" ]] || {
  echo 'ERROR: GITHUB_REPOSITORY, GITHUB_RUN_ID, and GH_TOKEN/GITHUB_TOKEN are required.' >&2; exit 2;
}
command -v curl >/dev/null || { echo 'ERROR: curl is required' >&2; exit 2; }
command -v jq >/dev/null || { echo 'ERROR: jq is required' >&2; exit 2; }
OWNER="${REPO_FULL%%/*}"; REPO="${REPO_FULL#*/}"
[[ -n "$OWNER" && -n "$REPO" && "$OWNER" != "$REPO" ]] || { echo "Invalid GITHUB_REPOSITORY: $REPO_FULL" >&2; exit 2; }

TMP_ROOT="${RUNNER_TEMP:-${TMPDIR:-/tmp}}"
WORK="$(mktemp -d "$TMP_ROOT/log-collector-${RUN_ID}-${ATTEMPT}.XXXXXX")"
VERBOSE_REPORT="${OUTPUT:-$WORK/workflow-logs-${RUN_ID}-attempt-${ATTEMPT}-verbose.log}"
ESSENTIAL_REPORT="$WORK/workflow-logs-${RUN_ID}-attempt-${ATTEMPT}-essential.log"
REPORT="$VERBOSE_REPORT"
mkdir -p "$(dirname "$REPORT")"; : > "$VERBOSE_REPORT"; : > "$ESSENTIAL_REPORT"
JOBS_ARRAY="$WORK/jobs-array.json"; JOBS_JSON="$WORK/jobs.json"; printf '[]\n' > "$JOBS_ARRAY"
ERRORS=0; JOBS=0; ATTEMPTS=0; SUCCEEDED=0; FAILED=0; SKIPPED=0; BYTES=0; FALLBACKS=0; INCOMPLETE_JOBS=0; SELF_ID_ERROR=0; COLLECTOR_JOB_ID=""; COLLECTOR_JOB_INDEX=0
# Verbose captures the complete collector console stream and HTTP diagnostics.
# Essential receives only run/job/step metadata, unmodified downloaded logs,
# and the final collection summary.
log_stream() { tee -a "$VERBOSE_REPORT"; }
emit() { printf '%s\n' "$*" | tee -a "$VERBOSE_REPORT"; }
essential() { printf '%s\n' "$*" >> "$ESSENTIAL_REPORT"; }
body_to_report() {
  local title="$1" file="$2"; emit "----- $title -----"
  if [[ -s "$file" ]]; then cat "$file" | log_stream; printf '\n' | log_stream >/dev/null; else emit '[empty body]'; fi
  emit "----- END $title -----"
}
# Seed the essential report with identifying metadata. Step bodies are appended
# byte-for-byte later; only surrounding labels and metadata are added.
{
  printf 'WORKFLOW LOG COLLECTION\n'
  printf 'Repository: %s\n' "$REPO_FULL"
  printf 'Workflow/run name: %s\n' "${GITHUB_WORKFLOW:-unknown}"
  printf 'Run ID: %s\nAttempt: %s\n' "$RUN_ID" "$ATTEMPT"
  printf 'Commit: %s\nRef: %s\nEvent: %s\n' "${GITHUB_SHA:-unknown}" "${GITHUB_REF:-unknown}" "${GITHUB_EVENT_NAME:-unknown}"
  printf 'Log collection started: %s\n\n' "$(TZ=Asia/Kolkata date '+%Y-%m-%d %H:%M:%S IST')"
} >> "$ESSENTIAL_REPORT"

# HTTP diagnostics are emitted verbatim to verbose only. Downloaded step-log bodies are never transformed.

# curl_call LABEL METHOD URL BODY_FILE AUTH(api|upload|none) [REQUEST_FILE] [CONTENT_TYPE] [FOLLOW(0|1)]
# Globals: STATUS CURL_RC HEADERS BODY VERBOSE REDIRECTS TRANSFER_BYTES ELAPSED.
curl_call() {
  local label="$1" method="$2" url="$3" out="$4" auth="$5" req="${6:-}" ctype="${7:-}" follow="${8:-0}"
  local headers="$WORK/headers.$$.${RANDOM}" verbose="$WORK/verbose.$$.${RANDOM}" trace="$WORK/trace.$$.${RANDOM}" meta rc
  local -a args
  : > "$headers"; : > "$verbose"; : > "$trace"; : > "$out"
  args=(--silent --show-error --trace-time --connect-timeout 30 --max-time 600 --max-redirs 10
        --request "$method" --dump-header "$headers" --output "$out"
        --write-out $'\n__META__%{http_code}\t%{num_redirects}\t%{size_download}\t%{time_total}\n')
  [[ "$method" != GET ]] || args+=(--retry "$RETRIES" --retry-delay "$RETRY_DELAY" --retry-connrefused)
  [[ "$follow" != 1 ]] || args+=(--location)
  if [[ "$auth" == api || "$auth" == upload ]]; then
    args+=(--header "Authorization: Bearer $TOKEN" --header 'Accept: application/vnd.github+json' --header "X-GitHub-Api-Version: $API_VERSION")
  else args+=(--header 'Accept: */*'); fi
  [[ -z "$ctype" ]] || args+=(--header "Content-Type: $ctype")
  [[ -z "$req" ]] || args+=(--data-binary "@$req")
  # Record complete API request/response traces and full curl diagnostics for
  # downloads and mutations. Temporary download URLs are displayed in full.
  if [[ "$method" == GET && "$auth" == api ]]; then args+=(--trace-ascii "$trace" --trace-time --trace-ids)
  else args+=(--verbose); fi

  emit ''; emit "========== HTTP: $label =========="; emit "$method $url"
  emit 'curl: full --trace-ascii for API GETs; --verbose for downloads and mutations; --connect-timeout 30, --max-time 600, --max-redirs 10'
  [[ "$method" != GET ]] || emit "GET retry policy: $RETRIES retries; delay ${RETRY_DELAY}s; retry connection refused"
  if [[ "$auth" == api || "$auth" == upload ]]; then emit "Authorization: Bearer $TOKEN"; emit 'Accept: application/vnd.github+json'; emit "X-GitHub-Api-Version: $API_VERSION"; else emit 'Authorization: not sent to download host'; fi
  [[ -z "$ctype" ]] || emit "Content-Type: $ctype"
  if [[ -n "$req" ]]; then
    req_bytes="$(wc -c < "$req" | tr -d ' ')"
    emit "Request body: $req (${req_bytes} bytes)"
    [[ "$ctype" != application/json ]] || body_to_report 'JSON REQUEST BODY' "$req"
  fi

  set +e; meta="$(curl "${args[@]}" "$url" 2>"$verbose")"; rc=$?; set -e
  STATUS="$(printf '%s' "$meta" | sed -n 's/.*__META__\([0-9][0-9][0-9]\).*/\1/p' | tail -n1)"; STATUS="${STATUS:-000}"
  REDIRECTS="$(printf '%s' "$meta" | awk -F '\t' '/__META__/ {print $2}' | tail -n1)"; REDIRECTS="${REDIRECTS:-0}"
  TRANSFER_BYTES="$(printf '%s' "$meta" | awk -F '\t' '/__META__/ {print $3}' | tail -n1)"; TRANSFER_BYTES="${TRANSFER_BYTES:-0}"
  ELAPSED="$(printf '%s' "$meta" | awk -F '\t' '/__META__/ {print $4}' | tail -n1)"; ELAPSED="${ELAPSED:-unknown}"
  CURL_RC="$rc"; HEADERS="$headers"
  emit "curl exit=$CURL_RC HTTP=$STATUS redirects=$REDIRECTS bytes=$TRANSFER_BYTES seconds=$ELAPSED"
  if [[ -s "$trace" ]]; then
    emit '--- full curl protocol trace (complete, unmodified) ---'
    cat "$trace" | log_stream
    emit '--- end full curl protocol trace ---'
  else
    emit '--- curl verbose diagnostics (complete, unmodified) ---'
    cat "$verbose" | log_stream
  fi
  emit '--- response headers (complete, unmodified) ---'
  [[ ! -s "$headers" ]] || cat "$headers" | log_stream
  (( rc == 0 )) || { emit "WARNING: curl transport exit code $rc"; ERRORS=$((ERRORS+1)); }
}

location_from_headers() {
  awk 'tolower($1)=="location:" {$1=""; sub(/^[[:space:]]+/,""); sub(/\r$/,""); v=$0} END {if(v!="") print v}' "$1"
}

# GitHub's step/job log endpoints return 302. Fetch the Location separately so
# the API bearer token is never forwarded to the temporary blob-download host.
download_redirected_log() {
  local label="$1" endpoint="$2" dest="$3" api_body="$WORK/api-redirect-$RANDOM.body" loc
  curl_call "$label: request redirect" GET "$endpoint" "$api_body" api
  if [[ "$STATUS" == 200 ]]; then cp "$api_body" "$dest"; return 0; fi
  if [[ "$STATUS" != 302 ]]; then body_to_report "$label API ERROR BODY" "$api_body"; return 1; fi
  loc="$(location_from_headers "$HEADERS")"
  if [[ -z "$loc" ]]; then emit "ERROR: $label returned 302 without Location"; return 1; fi
  curl_call "$label: fetch temporary log URL" GET "$loc" "$dest" none '' '' 1
  [[ "$STATUS" == 200 && "$CURL_RC" == 0 ]] || { body_to_report "$label DOWNLOAD ERROR BODY" "$dest"; return 1; }
  return 0
}

download_step() {
  local jid="$1" number="$2" name="$3" dest url attempt bytes
  dest="$WORK/step-${jid}-${number}.log"
  url="$API/repos/$OWNER/$REPO/actions/jobs/$jid/steps/$number/logs"
  ATTEMPTS=$((ATTEMPTS+1))
  emit ''; emit "---------------- STEP $number: $name ----------------"
  for ((attempt=1; attempt<=STEP_RETRIES; attempt++)); do
    emit "Step-log attempt $attempt/$STEP_RETRIES"
    if download_redirected_log "Step log job=$jid step=$number" "$url" "$dest"; then break; fi
    if (( attempt < STEP_RETRIES )); then emit "Retrying in ${STEP_DELAY}s"; sleep "$STEP_DELAY"; fi
  done
  if [[ ! -s "$dest" ]] || grep -Eiq '<Error>|BlobNotFound|<Code>[^<]*(NotFound|Forbidden)' "$dest" 2>/dev/null; then
    emit "STEP LOG FAILED: job=$jid step=$number"; body_to_report 'FAILED STEP RESPONSE BODY' "$dest"; FAILED=$((FAILED+1)); return 1
  fi
  bytes="$(wc -c < "$dest" | tr -d ' ')"; BYTES=$((BYTES+bytes)); SUCCEEDED=$((SUCCEEDED+1))
  emit "Step log retrieved: $bytes bytes"; emit '========== BEGIN ACTUAL STEP LOG BODY (UNMODIFIED) =========='
  essential "----- BEGIN STEP LOG: job=$jid step=$number name=$name -----"
  cat "$dest" | tee -a "$VERBOSE_REPORT"
  cat "$dest" >> "$ESSENTIAL_REPORT"; printf '\n' >> "$ESSENTIAL_REPORT"
  printf '\n' | log_stream >/dev/null
  emit '========== END ACTUAL STEP LOG BODY (UNMODIFIED) =========='
  essential "----- END STEP LOG: job=$jid step=$number -----"
}

fetch_jobs() {
  local page=1 file count next
  emit ''; emit '========== DISCOVER WORKFLOW JOBS =========='
  emit "Repository=$REPO_FULL run=$RUN_ID attempt=$ATTEMPT"
  while :; do
    file="$WORK/jobs-page-$page.json"
    curl_call "List jobs for run attempt page $page" GET "$API/repos/$OWNER/$REPO/actions/runs/$RUN_ID/attempts/$ATTEMPT/jobs?per_page=100&page=$page" "$file" api
    if [[ "$STATUS" != 200 || "$CURL_RC" != 0 ]] || ! jq -e '.jobs|type=="array"' "$file" >/dev/null 2>&1; then
      emit "ERROR: jobs API failed on page $page"; body_to_report 'JOBS API ERROR BODY' "$file"; ERRORS=$((ERRORS+1)); return 1
    fi
    body_to_report "RAW JOBS API PAGE $page" "$file"
    next="$WORK/jobs-array-next.json"; jq -s '.[0] + .[1].jobs' "$JOBS_ARRAY" "$file" > "$next"; mv "$next" "$JOBS_ARRAY"
    count="$(jq '.jobs|length' "$file")"; emit "Jobs on page $page: $count"
    (( count < 100 )) && break
    page=$((page+1))
  done
  # Retain every job in the report. The collector's own live log cannot
  # be retrieved while this script is still executing.
  jq -n --slurpfile jobs "$JOBS_ARRAY" '{jobs:$jobs[0]}' > "$JOBS_JSON"
  JOBS="$(jq '.jobs|length' "$JOBS_JSON")"
  local active_count runner_count
  active_count="$(jq '[.jobs[] | select(.status=="in_progress")] | length' "$JOBS_JSON")"
  runner_count=0
  if [[ -n "${RUNNER_NAME:-}" ]]; then
    runner_count="$(jq --arg runner "$RUNNER_NAME" '[.jobs[] | select(.runner_name==$runner)] | length' "$JOBS_JSON")"
  fi

  # Prefer the unique runner assigned to this executing job. If runner
  # metadata is not uniquely available, fall back to a single in-progress
  # job. Never infer identity from job order or assume the collector is last.
  if [[ "$runner_count" == 1 ]]; then
    COLLECTOR_JOB_ID="$(jq -r --arg runner "$RUNNER_NAME" '.jobs[] | select(.runner_name==$runner) | .id' "$JOBS_JSON")"
    emit "Identified collector by unique runner name: $RUNNER_NAME (job $COLLECTOR_JOB_ID)"
  elif [[ "$active_count" == 1 ]]; then
    COLLECTOR_JOB_ID="$(jq -r '.jobs[] | select(.status=="in_progress") | .id' "$JOBS_JSON")"
    emit "Identified the only in-progress job as the collector: $COLLECTOR_JOB_ID"
  else
    emit "ERROR: cannot uniquely identify collector: active jobs=$active_count; jobs matching this runner=$runner_count."
    emit "The collector will not guess based on job order; refusing to omit or misidentify a job."
    SELF_ID_ERROR=1; ERRORS=$((ERRORS+1)); return 1
  fi
  emit "All workflow jobs retained for reporting: $JOBS (collector included)."
}

process_jobs() {
  local objfile job jid name status conclusion started completed n detail url step job_index=0 index=0 marker
  local ordered="$WORK/jobs-ordered.json"
  jq '.jobs |= sort_by([if .started_at then 0 else 1 end, (.started_at // ""), (.id|tostring)])' "$JOBS_JSON" > "$ordered"
  emit ''
  emit '================ JOB INDEX — ALL WORKFLOW JOBS ================'
  emit "Total jobs: $JOBS (collector included)"
  essential ''
  essential 'JOB INDEX — ALL WORKFLOW JOBS'
  essential "Total jobs: $JOBS (collector included)"
  while IFS= read -r job; do
    index=$((index+1))
    jid="$(jq -r '.id' <<< "$job")"
    name="$(jq -r '.name // "(unnamed job)"' <<< "$job")"
    status="$(jq -r '.status // "unknown"' <<< "$job")"
    conclusion="$(jq -r '.conclusion // "null"' <<< "$job")"
    marker=""
    if [[ "$jid" == "$COLLECTOR_JOB_ID" ]]; then marker=" [COLLECTOR — OWN LOG DEFERRED]"; COLLECTOR_JOB_INDEX="$index"; fi
    emit "$(printf '%02d' "$index")/$JOBS  $name | id=$jid | status=$status | conclusion=$conclusion$marker"
    essential "$(printf '%02d' "$index")/$JOBS  $name | id=$jid | status=$status | conclusion=$conclusion$marker"
  done < <(jq -c '.jobs[]' "$ordered")
  emit '================ END JOB INDEX ================'
  essential 'END JOB INDEX'
  while IFS= read -r objfile; do
    job_index=$((job_index+1))
    job="$(cat "$objfile")"; jid="$(jq -r '.id // empty' <<< "$job")"; name="$(jq -r '.name // "(unnamed job)"' <<< "$job")"
    status="$(jq -r '.status // "unknown"' <<< "$job")"; conclusion="$(jq -r '.conclusion // "null"' <<< "$job")"
    started="$(jq -r '.started_at // "unknown"' <<< "$job")"; completed="$(jq -r '.completed_at // "not completed"' <<< "$job")"
    n="$(jq '(.steps // [])|length' <<< "$job")"
    emit ''; emit '################################################################'
    emit "JOB $job_index OF $JOBS — $name"; emit "Job number: $job_index of $JOBS"; emit "Job ID: $jid"; emit "Status: $status"; emit "Conclusion: $conclusion"
    emit "Runner: $(jq -r '.runner_name // "unknown"' <<< "$job") (ID $(jq -r '.runner_id // "unknown"' <<< "$job"))"
    emit "Job started: $(TZ=Asia/Kolkata date -d "$started" "+%Y-%m-%d %H:%M:%S IST" 2>/dev/null || printf "%s" "$started")"; emit "Job completed: $(TZ=Asia/Kolkata date -d "$completed" "+%Y-%m-%d %H:%M:%S IST" 2>/dev/null || printf "%s" "$completed")"; emit "Step summaries: $n"
    essential "JOB $job_index OF $JOBS — $name | id=$jid | status=$status | conclusion=$conclusion"
    essential "Runner: $(jq -r '.runner_name // "unknown"' <<< "$job")"
    essential "Job started: $(TZ=Asia/Kolkata date -d "$started" "+%Y-%m-%d %H:%M:%S IST" 2>/dev/null || printf "%s" "$started")"
    essential "Job completed: $(TZ=Asia/Kolkata date -d "$completed" "+%Y-%m-%d %H:%M:%S IST" 2>/dev/null || printf "%s" "$completed")"
    [[ -n "$jid" ]] || { emit 'ERROR: job ID missing'; ERRORS=$((ERRORS+1)); continue; }
    if [[ "$jid" == "$COLLECTOR_JOB_ID" ]]; then
      emit ''
      emit 'THIS IS THE LOG-COLLECTOR JOB.'
      emit 'It is included in the workflow job count and numbering.'
      emit 'This script does not retrieve its own log while it is running; the complete final log is available only after the collector job finishes.'
      emit 'Other jobs are still processed normally, regardless of this job position.'
      essential '  THIS IS THE LOG-COLLECTOR JOB.'
      essential '  Included in total job count and numbering. This script does not retrieve its own log while running; the complete final log is available after the collector job finishes.'
      continue
    fi
    if [[ "$status" != completed ]]; then
      INCOMPLETE_JOBS=$((INCOMPLETE_JOBS+1))
      if (( n == 0 )); then
        emit "Job is not completed (status=$status); it remains listed and numbered, but no log is available to collect yet."
        essential "  Job not completed (status=$status); listed and numbered, no log retrieved yet."
        continue
      fi
    fi
    if (( n == 0 )); then
      detail="$WORK/job-$jid.json"; url="$API/repos/$OWNER/$REPO/actions/jobs/$jid"
      local detail_try
      for ((detail_try=1; detail_try<=3; detail_try++)); do
        emit "Step metadata fallback lookup for job $jid: attempt $detail_try/3"
        curl_call "Get individual job details $jid" GET "$url" "$detail" api
        if [[ "$STATUS" == 200 && "$CURL_RC" == 0 ]] && jq -e '.steps|type=="array"' "$detail" >/dev/null 2>&1; then
          job="$(cat "$detail")"; n="$(jq '(.steps // [])|length' <<< "$job")"
          if (( n > 0 )); then body_to_report "INDIVIDUAL JOB DETAILS $jid" "$detail"; break; fi
        fi
        (( detail_try == 3 )) || sleep 2
      done
    fi
    if (( n == 0 )); then
      if [[ "$status" == completed && "$conclusion" != skipped ]]; then
        FALLBACKS=$((FALLBACKS+1)); emit 'No step summaries: trying complete job-log fallback.'
        local fallback="$WORK/job-$jid-fallback.log"
        if download_redirected_log "Complete job log fallback job=$jid" "$API/repos/$OWNER/$REPO/actions/jobs/$jid/logs" "$fallback"; then
          emit '--------------- BEGIN ACTUAL COMPLETE JOB LOG (UNMODIFIED) ---------------'
          essential "----- BEGIN COMPLETE JOB LOG: job=$jid name=$name -----"
          cat "$fallback" | tee -a "$VERBOSE_REPORT"
          cat "$fallback" >> "$ESSENTIAL_REPORT"; printf '\n' >> "$ESSENTIAL_REPORT"
          emit '--------------- END ACTUAL COMPLETE JOB LOG (UNMODIFIED) ---------------'
          essential "----- END COMPLETE JOB LOG: job=$jid -----"
        else emit 'Complete job-log fallback failed.'; ERRORS=$((ERRORS+1)); fi
      elif [[ "$conclusion" == skipped ]]; then emit 'Job skipped; no job log expected.'
      else emit "No step summaries for non-completed job ($status); job log may not yet be available."; ERRORS=$((ERRORS+1)); fi
      continue
    fi
    local unfinished
    unfinished="$(jq '[.steps[]?|select(.status!="completed")]|length' <<< "$job")"
    if (( unfinished > 0 )); then emit "Not-yet-completed steps excluded: $unfinished (collector step/future/in-progress)."; SKIPPED=$((SKIPPED+unfinished)); fi
    while IFS= read -r step; do
      local sn sname sstatus sconclusion sstarted scompleted
      sn="$(jq -r '.number // empty' <<< "$step")"; sname="$(jq -r '.name // "(unnamed step)"' <<< "$step")"
      sstatus="$(jq -r '.status // "unknown"' <<< "$step")"; sconclusion="$(jq -r '.conclusion // "null"' <<< "$step")"
      sstarted="$(jq -r '.started_at // "unknown"' <<< "$step")"; scompleted="$(jq -r '.completed_at // "unknown"' <<< "$step")"
      emit ''; emit "STEP $sn: $sname"; emit "Number=$sn Status=$sstatus Conclusion=$sconclusion Step started=$(TZ=Asia/Kolkata date -d "$sstarted" "+%Y-%m-%d %H:%M:%S IST" 2>/dev/null || printf "%s" "$sstarted") Step completed=$(TZ=Asia/Kolkata date -d "$scompleted" "+%Y-%m-%d %H:%M:%S IST" 2>/dev/null || printf "%s" "$scompleted")"
      essential "  STEP $sn: $sname | status=$sstatus | conclusion=$sconclusion"
      essential "  Step started: $(TZ=Asia/Kolkata date -d "$sstarted" "+%Y-%m-%d %H:%M:%S IST" 2>/dev/null || printf "%s" "$sstarted")"
      essential "  Step completed: $(TZ=Asia/Kolkata date -d "$scompleted" "+%Y-%m-%d %H:%M:%S IST" 2>/dev/null || printf "%s" "$scompleted")"
      if [[ "$sconclusion" == skipped ]]; then emit 'Skipped step; no log expected.'; essential '  Step log skipped.'; SKIPPED=$((SKIPPED+1)); continue; fi
      [[ "$sn" =~ ^[0-9]+$ ]] || { emit 'ERROR: invalid step number'; FAILED=$((FAILED+1)); continue; }
      download_step "$jid" "$sn" "$sname" || true
    done < <(jq -c '(.steps//[])|map(select(.status=="completed"))|sort_by(.number)[]' <<< "$job")
  done < <(jq -c '.jobs[]' "$ordered" | while IFS= read -r j; do f="$WORK/job-object-$RANDOM.json"; printf '%s\n' "$j" > "$f"; printf '%s\n' "$f"; done)
}

release_lookup() {
  local tag="$1" encoded="$WORK/tag-$RANDOM.txt" response="$WORK/release-$RANDOM.json"
  jq -rn --arg t "$tag" '$t|@uri' > "$encoded"
  local escaped; escaped="$(cat "$encoded")"
  curl_call "Look up release tag $tag" GET "$API/repos/$OWNER/$REPO/releases/tags/$escaped" "$response" api
  LOOKUP_STATUS="$STATUS"; LOOKUP_RC="$CURL_RC"; LOOKUP_BODY="$response"
}

select_release() {
  local selected="$RUN_ID" fallback=1 id body="$WORK/release-request.json" response="$WORK/release-response.json"
  FALLBACK_USED=0
  FALLBACK_NOTICE="The requested release tag $TAG was unavailable; this report is being published to run-ID release tag $RUN_ID."
  if [[ -n "$TAG" ]]; then
    release_lookup "$TAG"
    if [[ "$LOOKUP_STATUS" == 200 ]] && jq -e '.id and .upload_url' "$LOOKUP_BODY" >/dev/null; then
      selected="$TAG"; fallback=0; cp "$LOOKUP_BODY" "$WORK/selected-release.json"; body_to_report 'REQUESTED RELEASE RESPONSE' "$LOOKUP_BODY"
    elif [[ "$LOOKUP_STATUS" == 404 && "$LOOKUP_RC" == 0 ]]; then
      body_to_report 'REQUESTED RELEASE NOT FOUND' "$LOOKUP_BODY"; emit "Requested tag $TAG is unavailable; using run-ID release tag $RUN_ID."; FALLBACK_USED=1
    else body_to_report 'REQUESTED RELEASE LOOKUP ERROR' "$LOOKUP_BODY"; ERRORS=$((ERRORS+1)); return 1; fi
  fi
  if (( fallback )); then
    release_lookup "$RUN_ID"
    if [[ "$LOOKUP_STATUS" == 200 ]] && jq -e '.id and .upload_url' "$LOOKUP_BODY" >/dev/null; then
      cp "$LOOKUP_BODY" "$WORK/selected-release.json"; id="$(jq -r '.id' "$LOOKUP_BODY")"; body_to_report 'RUN-ID RELEASE RESPONSE' "$LOOKUP_BODY"
      if (( FALLBACK_USED )); then
        release_notes="$(jq -r '.body // ""' "$LOOKUP_BODY")"
        if [[ "$release_notes" != *"$FALLBACK_NOTICE"* ]]; then
          release_notes="$release_notes

### Release tag fallback

$FALLBACK_NOTICE

Requested tag: $TAG
Fallback release tag: $RUN_ID"
        fi
        jq -n --arg body "$release_notes" '{body:$body,make_latest:"true"}' > "$body"
      else
        jq -n '{make_latest:"true"}' > "$body"
      fi
      curl_call 'Update run-ID release metadata' PATCH "$API/repos/$OWNER/$REPO/releases/$id" "$response" api "$body" application/json
      if [[ "$STATUS" == 200 ]]; then cp "$response" "$WORK/selected-release.json"; body_to_report 'SET LATEST RELEASE RESPONSE' "$response"; else body_to_report 'SET LATEST RELEASE ERROR' "$response"; ERRORS=$((ERRORS+1)); fi
    elif [[ "$LOOKUP_STATUS" == 404 && "$LOOKUP_RC" == 0 ]]; then
      body_to_report 'RUN-ID RELEASE NOT FOUND' "$LOOKUP_BODY"
      release_notes="Workflow-wide diagnostic logs. Repository: $REPO_FULL; run: $RUN_ID; attempt: $ATTEMPT; workflow: ${GITHUB_WORKFLOW:-unknown}; commit: ${GITHUB_SHA:-unknown}"
      if (( FALLBACK_USED )); then release_notes="$release_notes

### Release tag fallback

$FALLBACK_NOTICE

Requested tag: $TAG
Fallback release tag: $RUN_ID"; fi
      jq -n --arg tag "$RUN_ID" --arg name "Workflow logs — run $RUN_ID (attempt $ATTEMPT)" --arg body "$release_notes" --arg target "${GITHUB_SHA:-main}" '{tag_name:$tag,target_commitish:$target,name:$name,body:$body,draft:false,prerelease:false,make_latest:"true"}' > "$body"
      curl_call "Create fallback release $RUN_ID at workflow commit" POST "$API/repos/$OWNER/$REPO/releases" "$response" api "$body" application/json
      if [[ "$STATUS" == 201 ]] && jq -e '.id and .upload_url' "$response" >/dev/null; then
        cp "$response" "$WORK/selected-release.json"; body_to_report 'CREATE RELEASE RESPONSE' "$response"
      elif [[ "$STATUS" == 403 || "$STATUS" == 404 ]]; then
        body_to_report 'CREATE RELEASE AT WORKFLOW COMMIT FAILED; RETRYING DEFAULT BRANCH' "$response"
        emit 'Retrying release creation without target_commitish so GitHub uses the repository default branch.'
        release_notes="Workflow-wide diagnostic logs. Repository: $REPO_FULL; run: $RUN_ID; attempt: $ATTEMPT; workflow: ${GITHUB_WORKFLOW:-unknown}; commit: ${GITHUB_SHA:-unknown}. Release tag target defaults to the repository default branch."
        if (( FALLBACK_USED )); then release_notes="$release_notes

### Release tag fallback

$FALLBACK_NOTICE

Requested tag: $TAG
Fallback release tag: $RUN_ID"; fi
        jq -n --arg tag "$RUN_ID" --arg name "Workflow logs — run $RUN_ID (attempt $ATTEMPT)" --arg body "$release_notes" '{tag_name:$tag,name:$name,body:$body,draft:false,prerelease:false,make_latest:"true"}' > "$body"
        curl_call "Create fallback release $RUN_ID on default branch" POST "$API/repos/$OWNER/$REPO/releases" "$response" api "$body" application/json
        if [[ "$STATUS" == 201 ]] && jq -e '.id and .upload_url' "$response" >/dev/null; then
          cp "$response" "$WORK/selected-release.json"; body_to_report 'CREATE RELEASE DEFAULT-BRANCH FALLBACK RESPONSE' "$response"
        else body_to_report 'CREATE RELEASE FALLBACK ERROR' "$response"; ERRORS=$((ERRORS+1)); return 1; fi
      else body_to_report 'CREATE RELEASE ERROR' "$response"; ERRORS=$((ERRORS+1)); return 1; fi
    else body_to_report 'RUN-ID RELEASE LOOKUP ERROR' "$LOOKUP_BODY"; ERRORS=$((ERRORS+1)); return 1; fi
  fi
  SELECTED_TAG="$selected"; RELEASE_ID="$(jq -r '.id' "$WORK/selected-release.json")"
  UPLOAD_URL="$(jq -r '.upload_url' "$WORK/selected-release.json" | sed 's/{?name,label}$//')"
  RELEASE_HTML="$(jq -r '.html_url // ""' "$WORK/selected-release.json")"
  emit "Selected release: tag=$SELECTED_TAG id=$RELEASE_ID url=$RELEASE_HTML"
}

publish_report() {
  local stamp short_sha base file suffix asset existing page assets="$WORK/assets.json"
  local upload_body="$WORK/upload.json" verify="$WORK/verify.json" size actual_size
  stamp="$(TZ=Asia/Kolkata date '+%Y%m%d-%H%M%S')"
  short_sha="${GITHUB_SHA:-unknown}"; short_sha="${short_sha:0:7}"
  base="${OWNER}_${REPO}_${RUN_ID}_${stamp}_${short_sha}"
  page=1; existing='[]'
  while :; do
    curl_call "List release assets page $page" GET "$API/repos/$OWNER/$REPO/releases/$RELEASE_ID/assets?per_page=100&page=$page" "$assets" api
    [[ "$STATUS" == 200 && "$CURL_RC" == 0 ]] || { body_to_report 'LIST ASSETS ERROR' "$assets"; ERRORS=$((ERRORS+1)); return 1; }
    existing="$(jq -s '.[0] + .[1]' <(printf '%s' "$existing") "$assets")"
    (( $(jq 'length' "$assets") < 100 )) && break
    page=$((page+1))
  done
  body_to_report 'CURRENT RELEASE ASSETS' "$assets"
  for file in "$VERBOSE_REPORT" "$ESSENTIAL_REPORT"; do
    local kind encoded endpoint snapshot
    if [[ "$file" == "$VERBOSE_REPORT" ]]; then kind=verbose; else kind=essential; fi
    # Freeze each report before measuring/uploading it. Console diagnostics must
    # never mutate the bytes being verified.
    snapshot="$WORK/upload-${kind}.log"
    cp "$file" "$snapshot"
    suffix=0; asset="${base}-${kind}.log"
    while jq -e --arg n "$asset" 'any(.[]; .name==$n)' <<< "$existing" >/dev/null; do suffix=$((suffix+1)); asset="${base}-${kind}-${suffix}.log"; done
    size="$(wc -c < "$snapshot" | tr -d ' ')"
    emit "Uploading $kind report: $asset ($size bytes)"
    encoded="$(jq -rn --arg n "$asset" '$n|@uri')"; endpoint="$UPLOAD_URL?name=$encoded"
    curl_call "Upload $kind report $asset" POST "$endpoint" "$upload_body" upload "$snapshot" 'text/plain; charset=utf-8'
    body_to_report "$kind REPORT UPLOAD RESPONSE" "$upload_body"
    [[ "$STATUS" == 201 && "$CURL_RC" == 0 ]] || { ERRORS=$((ERRORS+1)); return 1; }
    curl_call "Verify uploaded $kind report" GET "$API/repos/$OWNER/$REPO/releases/$RELEASE_ID" "$verify" api
    [[ "$STATUS" == 200 ]] || { body_to_report "$kind REPORT VERIFICATION ERROR" "$verify"; ERRORS=$((ERRORS+1)); return 1; }
    actual_size="$(jq -r --arg n "$asset" '.assets[]?|select(.name==$n)|.size' "$verify" | head -n1)"
    if [[ "$actual_size" != "$size" ]]; then emit "ERROR: $kind report size mismatch; expected=$size actual=${actual_size:-missing}"; ERRORS=$((ERRORS+1)); return 1; fi
    emit "VERIFIED: $asset ($actual_size bytes)"
    existing="$(jq -s '.[0] + [.[1].assets[]?]' <(printf '%s' "$existing") "$verify")"
  done
}

record_release_destination() {
  local result="$1" selected="${SELECTED_TAG:-}" release_id="${RELEASE_ID:-}" release_url="${RELEASE_HTML:-}" reason
  if [[ "$result" == selected ]]; then
    if (( FALLBACK_USED )); then
      reason="Requested tag $TAG was unavailable; selected the run-ID fallback."
    elif [[ -n "$TAG" ]]; then
      reason="Requested release tag was found and selected."
    else
      reason="No release tag was supplied; selected the workflow run-ID release."
    fi
    {
      printf 'RELEASE DESTINATION\n'
      printf 'Selected release tag: %s\n' "$selected"
      printf 'Release ID: %s\n' "$release_id"
      printf 'Release URL: %s\n' "${release_url:-unavailable}"
      printf 'Selection: %s\n\n' "$reason"
    } > "$WORK/release-destination.txt"
  else
    {
      printf 'RELEASE DESTINATION\n'
      printf 'Selected release: NONE\n'
      printf 'Reason: release selection failed; no report upload destination was selected.\n\n'
    } > "$WORK/release-destination.txt"
  fi
  # Prepend after collection and release selection, so both reports state the
  # actual destination before their job details and before being uploaded.
  for report_file in "$VERBOSE_REPORT" "$ESSENTIAL_REPORT"; do
    local combined="$WORK/prepend-$(basename "$report_file")"
    cat "$WORK/release-destination.txt" "$report_file" > "$combined"
    cat "$combined" > "$report_file"
  done
}

emit '================================================================'
emit 'GITHUB ACTIONS WORKFLOW-WIDE LOG COLLECTOR'
emit 'REPORT GUIDE'
emit '  1. Run metadata and automatic collector identity detection'
emit '  2. Workflow-job discovery (complete paginated API response)'
emit '  3. Numbered index of every job, including this collector'
emit '  4. Detailed job sections; completed step logs are nested under each job'
emit '  5. Collection summary and release publication'
emit '================================================================'
emit "Version: $VERSION"
emit "Log collection started: $(TZ=Asia/Kolkata date '+%Y-%m-%d %H:%M:%S IST')"
emit "Repository: $REPO_FULL"
emit "Workflow: ${GITHUB_WORKFLOW:-unknown}"
emit "Run ID: $RUN_ID | Attempt: $ATTEMPT"
emit "Commit: ${GITHUB_SHA:-unknown} | Ref: ${GITHUB_REF:-unknown} | Event: ${GITHUB_EVENT_NAME:-unknown}"
emit "Runner: ${RUNNER_NAME:-unknown} | OS: ${RUNNER_OS:-unknown} | Arch: ${RUNNER_ARCH:-unknown}"
emit "Collector job identity: automatic detection from unique runner metadata, with a single-active-job fallback"
emit "Requested release tag: ${TAG:-<none; run ID fallback>}"
emit "API: $API | Version: $API_VERSION"
emit "Verbose report: $VERBOSE_REPORT"; emit "Essential report: $ESSENTIAL_REPORT"
emit 'curl diagnostics: complete API GET traces and full curl verbose output for downloads and mutations; response headers and transfer metadata are captured.'
emit 'Verbose report includes complete collector diagnostics, HTTP traces, response headers/bodies, and unmodified downloaded job logs. Essential report contains run/job/step metadata, unmodified downloaded logs, and collection summary.'; emit 'No script-level redaction, masking, censorship, or content filtering is applied to captured diagnostics or downloaded log bodies.'

if fetch_jobs; then
  if ! process_jobs; then emit 'ERROR: Unexpected job-processing failure; continuing to publish partial report.'; ERRORS=$((ERRORS+1)); fi
else emit 'WARNING: Job discovery failed; continuing to publish diagnostics collected so far.'; fi

emit ''; emit '================ COLLECTION SUMMARY ================'
emit "Jobs discovered: $JOBS (collector included)"; emit "Job numbering: 1 through $JOBS (start-time order; no job removed from the total)"; emit "Collector job: $COLLECTOR_JOB_ID (job $COLLECTOR_JOB_INDEX of $JOBS)"; emit "Collector job log: deferred; this script does not retrieve its own log while running"; emit "Step log attempts: $ATTEMPTS"; emit "Step logs retrieved: $SUCCEEDED"; emit "Step log failures: $FAILED"; emit "Other jobs not completed yet: $INCOMPLETE_JOBS"; emit "Steps excluded (not completed/skipped): $SKIPPED"; emit "Whole-job fallbacks: $FALLBACKS"; emit "Step-log bytes: $BYTES"; emit "Other errors: $ERRORS"
emit "Log collection finished: $(TZ=Asia/Kolkata date '+%Y-%m-%d %H:%M:%S IST')"
{
  printf '\nCOLLECTION SUMMARY\n'
  printf 'Jobs discovered: %s (collector included)\nJob numbering: 1 through %s (start-time order; no job removed from the total)\nCollector job: %s (job %s of %s)\nCollector job log: deferred; this script does not retrieve its own log while running\nStep-log attempts: %s\nStep logs retrieved: %s\nStep log failures: %s\nOther jobs not completed yet: %s\nSteps skipped/excluded: %s\nWhole-job fallbacks: %s\nStep-log bytes: %s\nOther errors: %s\n' "$JOBS" "$JOBS" "$COLLECTOR_JOB_ID" "$COLLECTOR_JOB_INDEX" "$JOBS" "$ATTEMPTS" "$SUCCEEDED" "$FAILED" "$INCOMPLETE_JOBS" "$SKIPPED" "$FALLBACKS" "$BYTES" "$ERRORS"
  printf 'Log collection finished: %s\n' "$(TZ=Asia/Kolkata date '+%Y-%m-%d %H:%M:%S IST')"
} >> "$ESSENTIAL_REPORT"

if (( SELF_ID_ERROR )); then
  record_release_destination failed
  emit 'FATAL: refusing to publish reports because the collector job could not be identified safely.'
elif select_release; then
  record_release_destination selected
  publish_report || true
else
  record_release_destination failed
  emit 'ERROR: release selection failed; report remains available locally.'
fi

emit ''; emit '================ FINAL RESULT ================'
emit "Verbose report: $VERBOSE_REPORT"; emit "Essential report: $ESSENTIAL_REPORT"; emit "Jobs: $JOBS | Retrieved step logs: $SUCCEEDED/$ATTEMPTS | Failed step logs: $FAILED | Other errors: $ERRORS"
[[ -z "${RELEASE_HTML:-}" ]] || emit "Release: $RELEASE_HTML"
if (( ERRORS > 0 || FAILED > 0 )); then emit 'COLLECTOR RESULT: PARTIAL/FAILED'; exit 1; fi
emit 'COLLECTOR RESULT: SUCCESS'; exit 0
\n\t'
VERSION=0.5.2
API_VERSION="${GITHUB_API_VERSION:-2026-03-10}"
API="${GITHUB_API_URL:-https://api.github.com}"
RETRIES="${LOG_COLLECTOR_CURL_RETRIES:-3}"
RETRY_DELAY="${LOG_COLLECTOR_CURL_RETRY_DELAY:-2}"
STEP_RETRIES="${LOG_COLLECTOR_STEP_RETRIES:-3}"
STEP_DELAY="${LOG_COLLECTOR_STEP_RETRY_DELAY:-3}"
TAG=""; OUTPUT=""; TAG_SET=0

usage() {
  cat <<USAGE
GitHub Actions Workflow Log Collector v$VERSION
  $0 [OPTIONS] [TAG]
  $0 --tag TAG
  $0 -TAG

RELEASE TAG
  --tag TAG, -t TAG   Publish both reports to the specified existing GitHub
                      Release. If the tag does not exist, publish to a
                      release tagged with GITHUB_RUN_ID and record the
                      requested-tag fallback in the release notes.
  -TAG                Shorthand for --tag TAG. Example: -app-v1.2.0
  No tag               Use the GITHUB_RUN_ID release.

OTHER OPTIONS
  --output FILE, -o FILE
                      Also write the verbose report to FILE. The essential
                      report remains in the collector's temporary directory.
  --help, -h           Display this help and exit.

REQUIRED ENVIRONMENT
  GITHUB_REPOSITORY    Repository in owner/name form.
  GITHUB_RUN_ID        GitHub Actions workflow run ID.
  GH_TOKEN or
  GITHUB_TOKEN         Token with Actions: read and Contents: write access.

OPTIONAL ENVIRONMENT
  GITHUB_RUN_ATTEMPT   Run attempt number (defaults to 1).
  GITHUB_WORKFLOW      Workflow name included in report metadata.
  GITHUB_SHA           Commit SHA included in report metadata and release.
  GITHUB_REF           Git ref included in report metadata.
  GITHUB_EVENT_NAME    Trigger event included in report metadata.
  GITHUB_API_URL       GitHub API base URL (defaults to https://api.github.com).
  GITHUB_API_VERSION   REST API version (defaults to 2026-03-10).
  LOG_COLLECTOR_CURL_RETRIES
                       curl GET retry count (defaults to 3).
  LOG_COLLECTOR_CURL_RETRY_DELAY
                       Delay between curl retries in seconds (defaults to 2).
  LOG_COLLECTOR_STEP_RETRIES
                       Step-log download attempts (defaults to 3).
  LOG_COLLECTOR_STEP_RETRY_DELAY
                       Delay between step-log attempts in seconds (defaults to 3).

REPORTS
  Verbose report       Collector output, complete HTTP diagnostics, response
                       headers/bodies, and downloaded workflow logs.
  Essential report     Run/job/step metadata, downloaded workflow logs, and
                       the collection summary.
  Both reports are uploaded as assets to the selected GitHub Release.
  All timestamps are displayed in India Standard Time (IST).

BEHAVIOR
  Every job returned for this workflow-run attempt is listed and numbered,
  including the active collector job. This script does not attempt to retrieve
  its own log while running; the complete final log is available after the job
  finishes. Other jobs' completed step logs are retrieved in step-number order.
  The collector identifies itself from the active job and runner metadata; it
  does not assume that it is the last job. Downloaded log bodies are copied
  without modification. No script-level redaction, masking, or censorship is
  applied to captured HTTP diagnostics or downloaded log bodies.

EXAMPLES
  $0
  $0 --tag app-a1b2c3d
  $0 -app-a1b2c3d
  $0 --output ./workflow-logs.log --tag app-a1b2c3d

EXIT STATUS
  0  Collection and publication completed without reported log errors.
  1  Collection was partial/failed or publication reported an error.
  2  Invalid arguments, missing required environment, or missing dependency.
USAGE
}
while (($#)); do
  case "$1" in
    --tag|-t)
      [[ $# -ge 2 && -n "$2" ]] || { echo 'ERROR: --tag requires a non-empty value.' >&2; exit 2; }
      (( TAG_SET == 0 )) || { echo 'ERROR: specify the release tag only once.' >&2; exit 2; }
      TAG="$2"; TAG_SET=1; shift 2 ;;
    --output|-o)
      [[ $# -ge 2 && -n "$2" ]] || { echo 'ERROR: --output requires a non-empty path.' >&2; exit 2; }
      OUTPUT="$2"; shift 2 ;;
    --help|-h) usage; exit 0 ;;
    --*) echo "ERROR: unknown option: $1" >&2; usage >&2; exit 2 ;;
    -?*)
      (( TAG_SET == 0 )) || { echo 'ERROR: specify the release tag only once.' >&2; exit 2; }
      TAG="$(printf '%s' "$1" | cut -c2-)"
      [[ -n "$TAG" ]] || { echo 'ERROR: shorthand tag cannot be empty.' >&2; exit 2; }
      TAG_SET=1; shift ;;
    *)
      (( TAG_SET == 0 )) || { echo 'ERROR: specify the release tag only once.' >&2; exit 2; }
      TAG="$1"; TAG_SET=1; shift ;;
  esac
done

REPO_FULL="${GITHUB_REPOSITORY:-}"
RUN_ID="${GITHUB_RUN_ID:-}"
ATTEMPT="${GITHUB_RUN_ATTEMPT:-1}"
TOKEN="${GH_TOKEN:-${GITHUB_TOKEN:-}}"
[[ -n "$REPO_FULL" && -n "$RUN_ID" && -n "$TOKEN" ]] || {
  echo 'ERROR: GITHUB_REPOSITORY, GITHUB_RUN_ID, and GH_TOKEN/GITHUB_TOKEN are required.' >&2; exit 2;
}
command -v curl >/dev/null || { echo 'ERROR: curl is required' >&2; exit 2; }
command -v jq >/dev/null || { echo 'ERROR: jq is required' >&2; exit 2; }
OWNER="${REPO_FULL%%/*}"; REPO="${REPO_FULL#*/}"
[[ -n "$OWNER" && -n "$REPO" && "$OWNER" != "$REPO" ]] || { echo "Invalid GITHUB_REPOSITORY: $REPO_FULL" >&2; exit 2; }

TMP_ROOT="${RUNNER_TEMP:-${TMPDIR:-/tmp}}"
WORK="$(mktemp -d "$TMP_ROOT/log-collector-${RUN_ID}-${ATTEMPT}.XXXXXX")"
VERBOSE_REPORT="${OUTPUT:-$WORK/workflow-logs-${RUN_ID}-attempt-${ATTEMPT}-verbose.log}"
ESSENTIAL_REPORT="$WORK/workflow-logs-${RUN_ID}-attempt-${ATTEMPT}-essential.log"
REPORT="$VERBOSE_REPORT"
mkdir -p "$(dirname "$REPORT")"; : > "$VERBOSE_REPORT"; : > "$ESSENTIAL_REPORT"
JOBS_ARRAY="$WORK/jobs-array.json"; JOBS_JSON="$WORK/jobs.json"; printf '[]\n' > "$JOBS_ARRAY"
ERRORS=0; JOBS=0; ATTEMPTS=0; SUCCEEDED=0; FAILED=0; SKIPPED=0; BYTES=0; FALLBACKS=0; INCOMPLETE_JOBS=0; SELF_ID_ERROR=0; COLLECTOR_JOB_ID=""; COLLECTOR_JOB_INDEX=0
# Verbose captures the complete collector console stream and HTTP diagnostics.
# Essential receives only run/job/step metadata, unmodified downloaded logs,
# and the final collection summary.
log_stream() { tee -a "$VERBOSE_REPORT"; }
emit() { printf '%s\n' "$*" | tee -a "$VERBOSE_REPORT"; }
essential() { printf '%s\n' "$*" >> "$ESSENTIAL_REPORT"; }
body_to_report() {
  local title="$1" file="$2"; emit "----- $title -----"
  if [[ -s "$file" ]]; then cat "$file" | log_stream; printf '\n' | log_stream >/dev/null; else emit '[empty body]'; fi
  emit "----- END $title -----"
}
# Seed the essential report with identifying metadata. Step bodies are appended
# byte-for-byte later; only surrounding labels and metadata are added.
{
  printf 'WORKFLOW LOG COLLECTION\n'
  printf 'Repository: %s\n' "$REPO_FULL"
  printf 'Workflow/run name: %s\n' "${GITHUB_WORKFLOW:-unknown}"
  printf 'Run ID: %s\nAttempt: %s\n' "$RUN_ID" "$ATTEMPT"
  printf 'Commit: %s\nRef: %s\nEvent: %s\n' "${GITHUB_SHA:-unknown}" "${GITHUB_REF:-unknown}" "${GITHUB_EVENT_NAME:-unknown}"
  printf 'Log collection started: %s\n\n' "$(TZ=Asia/Kolkata date '+%Y-%m-%d %H:%M:%S IST')"
} >> "$ESSENTIAL_REPORT"

# HTTP diagnostics are emitted verbatim to verbose only. Downloaded step-log bodies are never transformed.

# curl_call LABEL METHOD URL BODY_FILE AUTH(api|upload|none) [REQUEST_FILE] [CONTENT_TYPE] [FOLLOW(0|1)]
# Globals: STATUS CURL_RC HEADERS BODY VERBOSE REDIRECTS TRANSFER_BYTES ELAPSED.
curl_call() {
  local label="$1" method="$2" url="$3" out="$4" auth="$5" req="${6:-}" ctype="${7:-}" follow="${8:-0}"
  local headers="$WORK/headers.$$.${RANDOM}" verbose="$WORK/verbose.$$.${RANDOM}" trace="$WORK/trace.$$.${RANDOM}" meta rc
  local -a args
  : > "$headers"; : > "$verbose"; : > "$trace"; : > "$out"
  args=(--silent --show-error --trace-time --connect-timeout 30 --max-time 600 --max-redirs 10
        --request "$method" --dump-header "$headers" --output "$out"
        --write-out $'\n__META__%{http_code}\t%{num_redirects}\t%{size_download}\t%{time_total}\n')
  [[ "$method" != GET ]] || args+=(--retry "$RETRIES" --retry-delay "$RETRY_DELAY" --retry-connrefused)
  [[ "$follow" != 1 ]] || args+=(--location)
  if [[ "$auth" == api || "$auth" == upload ]]; then
    args+=(--header "Authorization: Bearer $TOKEN" --header 'Accept: application/vnd.github+json' --header "X-GitHub-Api-Version: $API_VERSION")
  else args+=(--header 'Accept: */*'); fi
  [[ -z "$ctype" ]] || args+=(--header "Content-Type: $ctype")
  [[ -z "$req" ]] || args+=(--data-binary "@$req")
  # Record complete API request/response traces and full curl diagnostics for
  # downloads and mutations. Temporary download URLs are displayed in full.
  if [[ "$method" == GET && "$auth" == api ]]; then args+=(--trace-ascii "$trace" --trace-time --trace-ids)
  else args+=(--verbose); fi

  emit ''; emit "========== HTTP: $label =========="; emit "$method $url"
  emit 'curl: full --trace-ascii for API GETs; --verbose for downloads and mutations; --connect-timeout 30, --max-time 600, --max-redirs 10'
  [[ "$method" != GET ]] || emit "GET retry policy: $RETRIES retries; delay ${RETRY_DELAY}s; retry connection refused"
  if [[ "$auth" == api || "$auth" == upload ]]; then emit "Authorization: Bearer $TOKEN"; emit 'Accept: application/vnd.github+json'; emit "X-GitHub-Api-Version: $API_VERSION"; else emit 'Authorization: not sent to download host'; fi
  [[ -z "$ctype" ]] || emit "Content-Type: $ctype"
  if [[ -n "$req" ]]; then
    req_bytes="$(wc -c < "$req" | tr -d ' ')"
    emit "Request body: $req (${req_bytes} bytes)"
    [[ "$ctype" != application/json ]] || body_to_report 'JSON REQUEST BODY' "$req"
  fi

  set +e; meta="$(curl "${args[@]}" "$url" 2>"$verbose")"; rc=$?; set -e
  STATUS="$(printf '%s' "$meta" | sed -n 's/.*__META__\([0-9][0-9][0-9]\).*/\1/p' | tail -n1)"; STATUS="${STATUS:-000}"
  REDIRECTS="$(printf '%s' "$meta" | awk -F '\t' '/__META__/ {print $2}' | tail -n1)"; REDIRECTS="${REDIRECTS:-0}"
  TRANSFER_BYTES="$(printf '%s' "$meta" | awk -F '\t' '/__META__/ {print $3}' | tail -n1)"; TRANSFER_BYTES="${TRANSFER_BYTES:-0}"
  ELAPSED="$(printf '%s' "$meta" | awk -F '\t' '/__META__/ {print $4}' | tail -n1)"; ELAPSED="${ELAPSED:-unknown}"
  CURL_RC="$rc"; HEADERS="$headers"
  emit "curl exit=$CURL_RC HTTP=$STATUS redirects=$REDIRECTS bytes=$TRANSFER_BYTES seconds=$ELAPSED"
  if [[ -s "$trace" ]]; then
    emit '--- full curl protocol trace (complete, unmodified) ---'
    cat "$trace" | log_stream
    emit '--- end full curl protocol trace ---'
  else
    emit '--- curl verbose diagnostics (complete, unmodified) ---'
    cat "$verbose" | log_stream
  fi
  emit '--- response headers (complete, unmodified) ---'
  [[ ! -s "$headers" ]] || cat "$headers" | log_stream
  (( rc == 0 )) || { emit "WARNING: curl transport exit code $rc"; ERRORS=$((ERRORS+1)); }
}

location_from_headers() {
  awk 'tolower($1)=="location:" {$1=""; sub(/^[[:space:]]+/,""); sub(/\r$/,""); v=$0} END {if(v!="") print v}' "$1"
}

# GitHub's step/job log endpoints return 302. Fetch the Location separately so
# the API bearer token is never forwarded to the temporary blob-download host.
download_redirected_log() {
  local label="$1" endpoint="$2" dest="$3" api_body="$WORK/api-redirect-$RANDOM.body" loc
  curl_call "$label: request redirect" GET "$endpoint" "$api_body" api
  if [[ "$STATUS" == 200 ]]; then cp "$api_body" "$dest"; return 0; fi
  if [[ "$STATUS" != 302 ]]; then body_to_report "$label API ERROR BODY" "$api_body"; return 1; fi
  loc="$(location_from_headers "$HEADERS")"
  if [[ -z "$loc" ]]; then emit "ERROR: $label returned 302 without Location"; return 1; fi
  curl_call "$label: fetch temporary log URL" GET "$loc" "$dest" none '' '' 1
  [[ "$STATUS" == 200 && "$CURL_RC" == 0 ]] || { body_to_report "$label DOWNLOAD ERROR BODY" "$dest"; return 1; }
  return 0
}

download_step() {
  local jid="$1" number="$2" name="$3" dest url attempt bytes
  dest="$WORK/step-${jid}-${number}.log"
  url="$API/repos/$OWNER/$REPO/actions/jobs/$jid/steps/$number/logs"
  ATTEMPTS=$((ATTEMPTS+1))
  emit ''; emit "---------------- STEP $number: $name ----------------"
  for ((attempt=1; attempt<=STEP_RETRIES; attempt++)); do
    emit "Step-log attempt $attempt/$STEP_RETRIES"
    if download_redirected_log "Step log job=$jid step=$number" "$url" "$dest"; then break; fi
    if (( attempt < STEP_RETRIES )); then emit "Retrying in ${STEP_DELAY}s"; sleep "$STEP_DELAY"; fi
  done
  if [[ ! -s "$dest" ]] || grep -Eiq '<Error>|BlobNotFound|<Code>[^<]*(NotFound|Forbidden)' "$dest" 2>/dev/null; then
    emit "STEP LOG FAILED: job=$jid step=$number"; body_to_report 'FAILED STEP RESPONSE BODY' "$dest"; FAILED=$((FAILED+1)); return 1
  fi
  bytes="$(wc -c < "$dest" | tr -d ' ')"; BYTES=$((BYTES+bytes)); SUCCEEDED=$((SUCCEEDED+1))
  emit "Step log retrieved: $bytes bytes"; emit '========== BEGIN ACTUAL STEP LOG BODY (UNMODIFIED) =========='
  essential "----- BEGIN STEP LOG: job=$jid step=$number name=$name -----"
  cat "$dest" | tee -a "$VERBOSE_REPORT"
  cat "$dest" >> "$ESSENTIAL_REPORT"; printf '\n' >> "$ESSENTIAL_REPORT"
  printf '\n' | log_stream >/dev/null
  emit '========== END ACTUAL STEP LOG BODY (UNMODIFIED) =========='
  essential "----- END STEP LOG: job=$jid step=$number -----"
}

fetch_jobs() {
  local page=1 file count next
  emit ''; emit '========== DISCOVER WORKFLOW JOBS =========='
  emit "Repository=$REPO_FULL run=$RUN_ID attempt=$ATTEMPT"
  while :; do
    file="$WORK/jobs-page-$page.json"
    curl_call "List jobs for run attempt page $page" GET "$API/repos/$OWNER/$REPO/actions/runs/$RUN_ID/attempts/$ATTEMPT/jobs?per_page=100&page=$page" "$file" api
    if [[ "$STATUS" != 200 || "$CURL_RC" != 0 ]] || ! jq -e '.jobs|type=="array"' "$file" >/dev/null 2>&1; then
      emit "ERROR: jobs API failed on page $page"; body_to_report 'JOBS API ERROR BODY' "$file"; ERRORS=$((ERRORS+1)); return 1
    fi
    body_to_report "RAW JOBS API PAGE $page" "$file"
    next="$WORK/jobs-array-next.json"; jq -s '.[0] + .[1].jobs' "$JOBS_ARRAY" "$file" > "$next"; mv "$next" "$JOBS_ARRAY"
    count="$(jq '.jobs|length' "$file")"; emit "Jobs on page $page: $count"
    (( count < 100 )) && break
    page=$((page+1))
  done
  # Retain every job in the report. The collector's own live log cannot
  # be retrieved while this script is still executing.
  jq -n --slurpfile jobs "$JOBS_ARRAY" '{jobs:$jobs[0]}' > "$JOBS_JSON"
  JOBS="$(jq '.jobs|length' "$JOBS_JSON")"
  local active_count runner_count
  active_count="$(jq '[.jobs[] | select(.status=="in_progress")] | length' "$JOBS_JSON")"
  runner_count=0
  if [[ -n "${RUNNER_NAME:-}" ]]; then
    runner_count="$(jq --arg runner "$RUNNER_NAME" '[.jobs[] | select(.runner_name==$runner)] | length' "$JOBS_JSON")"
  fi

  # Prefer the unique runner assigned to this executing job. If runner
  # metadata is not uniquely available, fall back to a single in-progress
  # job. Never infer identity from job order or assume the collector is last.
  if [[ "$runner_count" == 1 ]]; then
    COLLECTOR_JOB_ID="$(jq -r --arg runner "$RUNNER_NAME" '.jobs[] | select(.runner_name==$runner) | .id' "$JOBS_JSON")"
    emit "Identified collector by unique runner name: $RUNNER_NAME (job $COLLECTOR_JOB_ID)"
  elif [[ "$active_count" == 1 ]]; then
    COLLECTOR_JOB_ID="$(jq -r '.jobs[] | select(.status=="in_progress") | .id' "$JOBS_JSON")"
    emit "Identified the only in-progress job as the collector: $COLLECTOR_JOB_ID"
  else
    emit "ERROR: cannot uniquely identify collector: active jobs=$active_count; jobs matching this runner=$runner_count."
    emit "The collector will not guess based on job order; refusing to omit or misidentify a job."
    SELF_ID_ERROR=1; ERRORS=$((ERRORS+1)); return 1
  fi
  emit "All workflow jobs retained for reporting: $JOBS (collector included)."
}

process_jobs() {
  local objfile job jid name status conclusion started completed n detail url step job_index=0 index=0 marker
  local ordered="$WORK/jobs-ordered.json"
  jq '.jobs |= sort_by([if .started_at then 0 else 1 end, (.started_at // ""), (.id|tostring)])' "$JOBS_JSON" > "$ordered"
  emit ''
  emit '================ JOB INDEX — ALL WORKFLOW JOBS ================'
  emit "Total jobs: $JOBS (collector included)"
  essential ''
  essential 'JOB INDEX — ALL WORKFLOW JOBS'
  essential "Total jobs: $JOBS (collector included)"
  while IFS= read -r job; do
    index=$((index+1))
    jid="$(jq -r '.id' <<< "$job")"
    name="$(jq -r '.name // "(unnamed job)"' <<< "$job")"
    status="$(jq -r '.status // "unknown"' <<< "$job")"
    conclusion="$(jq -r '.conclusion // "null"' <<< "$job")"
    marker=""
    if [[ "$jid" == "$COLLECTOR_JOB_ID" ]]; then marker=" [COLLECTOR — OWN LOG DEFERRED]"; COLLECTOR_JOB_INDEX="$index"; fi
    emit "$(printf '%02d' "$index")/$JOBS  $name | id=$jid | status=$status | conclusion=$conclusion$marker"
    essential "$(printf '%02d' "$index")/$JOBS  $name | id=$jid | status=$status | conclusion=$conclusion$marker"
  done < <(jq -c '.jobs[]' "$ordered")
  emit '================ END JOB INDEX ================'
  essential 'END JOB INDEX'
  while IFS= read -r objfile; do
    job_index=$((job_index+1))
    job="$(cat "$objfile")"; jid="$(jq -r '.id // empty' <<< "$job")"; name="$(jq -r '.name // "(unnamed job)"' <<< "$job")"
    status="$(jq -r '.status // "unknown"' <<< "$job")"; conclusion="$(jq -r '.conclusion // "null"' <<< "$job")"
    started="$(jq -r '.started_at // "unknown"' <<< "$job")"; completed="$(jq -r '.completed_at // "not completed"' <<< "$job")"
    n="$(jq '(.steps // [])|length' <<< "$job")"
    emit ''; emit '################################################################'
    emit "JOB $job_index OF $JOBS — $name"; emit "Job number: $job_index of $JOBS"; emit "Job ID: $jid"; emit "Status: $status"; emit "Conclusion: $conclusion"
    emit "Runner: $(jq -r '.runner_name // "unknown"' <<< "$job") (ID $(jq -r '.runner_id // "unknown"' <<< "$job"))"
    emit "Job started: $(TZ=Asia/Kolkata date -d "$started" "+%Y-%m-%d %H:%M:%S IST" 2>/dev/null || printf "%s" "$started")"; emit "Job completed: $(TZ=Asia/Kolkata date -d "$completed" "+%Y-%m-%d %H:%M:%S IST" 2>/dev/null || printf "%s" "$completed")"; emit "Step summaries: $n"
    essential "JOB $job_index OF $JOBS — $name | id=$jid | status=$status | conclusion=$conclusion"
    essential "Runner: $(jq -r '.runner_name // "unknown"' <<< "$job")"
    essential "Job started: $(TZ=Asia/Kolkata date -d "$started" "+%Y-%m-%d %H:%M:%S IST" 2>/dev/null || printf "%s" "$started")"
    essential "Job completed: $(TZ=Asia/Kolkata date -d "$completed" "+%Y-%m-%d %H:%M:%S IST" 2>/dev/null || printf "%s" "$completed")"
    [[ -n "$jid" ]] || { emit 'ERROR: job ID missing'; ERRORS=$((ERRORS+1)); continue; }
    if [[ "$jid" == "$COLLECTOR_JOB_ID" ]]; then
      emit ''
      emit 'THIS IS THE LOG-COLLECTOR JOB.'
      emit 'It is included in the workflow job count and numbering.'
      emit 'This script does not retrieve its own log while it is running; the complete final log is available only after the collector job finishes.'
      emit 'Other jobs are still processed normally, regardless of this job position.'
      essential '  THIS IS THE LOG-COLLECTOR JOB.'
      essential '  Included in total job count and numbering. This script does not retrieve its own log while running; the complete final log is available after the collector job finishes.'
      continue
    fi
    if [[ "$status" != completed ]]; then
      INCOMPLETE_JOBS=$((INCOMPLETE_JOBS+1))
      if (( n == 0 )); then
        emit "Job is not completed (status=$status); it remains listed and numbered, but no log is available to collect yet."
        essential "  Job not completed (status=$status); listed and numbered, no log retrieved yet."
        continue
      fi
    fi
    if (( n == 0 )); then
      detail="$WORK/job-$jid.json"; url="$API/repos/$OWNER/$REPO/actions/jobs/$jid"
      local detail_try
      for ((detail_try=1; detail_try<=3; detail_try++)); do
        emit "Step metadata fallback lookup for job $jid: attempt $detail_try/3"
        curl_call "Get individual job details $jid" GET "$url" "$detail" api
        if [[ "$STATUS" == 200 && "$CURL_RC" == 0 ]] && jq -e '.steps|type=="array"' "$detail" >/dev/null 2>&1; then
          job="$(cat "$detail")"; n="$(jq '(.steps // [])|length' <<< "$job")"
          if (( n > 0 )); then body_to_report "INDIVIDUAL JOB DETAILS $jid" "$detail"; break; fi
        fi
        (( detail_try == 3 )) || sleep 2
      done
    fi
    if (( n == 0 )); then
      if [[ "$status" == completed && "$conclusion" != skipped ]]; then
        FALLBACKS=$((FALLBACKS+1)); emit 'No step summaries: trying complete job-log fallback.'
        local fallback="$WORK/job-$jid-fallback.log"
        if download_redirected_log "Complete job log fallback job=$jid" "$API/repos/$OWNER/$REPO/actions/jobs/$jid/logs" "$fallback"; then
          emit '--------------- BEGIN ACTUAL COMPLETE JOB LOG (UNMODIFIED) ---------------'
          essential "----- BEGIN COMPLETE JOB LOG: job=$jid name=$name -----"
          cat "$fallback" | tee -a "$VERBOSE_REPORT"
          cat "$fallback" >> "$ESSENTIAL_REPORT"; printf '\n' >> "$ESSENTIAL_REPORT"
          emit '--------------- END ACTUAL COMPLETE JOB LOG (UNMODIFIED) ---------------'
          essential "----- END COMPLETE JOB LOG: job=$jid -----"
        else emit 'Complete job-log fallback failed.'; ERRORS=$((ERRORS+1)); fi
      elif [[ "$conclusion" == skipped ]]; then emit 'Job skipped; no job log expected.'
      else emit "No step summaries for non-completed job ($status); job log may not yet be available."; ERRORS=$((ERRORS+1)); fi
      continue
    fi
    local unfinished
    unfinished="$(jq '[.steps[]?|select(.status!="completed")]|length' <<< "$job")"
    if (( unfinished > 0 )); then emit "Not-yet-completed steps excluded: $unfinished (collector step/future/in-progress)."; SKIPPED=$((SKIPPED+unfinished)); fi
    while IFS= read -r step; do
      local sn sname sstatus sconclusion sstarted scompleted
      sn="$(jq -r '.number // empty' <<< "$step")"; sname="$(jq -r '.name // "(unnamed step)"' <<< "$step")"
      sstatus="$(jq -r '.status // "unknown"' <<< "$step")"; sconclusion="$(jq -r '.conclusion // "null"' <<< "$step")"
      sstarted="$(jq -r '.started_at // "unknown"' <<< "$step")"; scompleted="$(jq -r '.completed_at // "unknown"' <<< "$step")"
      emit ''; emit "STEP $sn: $sname"; emit "Number=$sn Status=$sstatus Conclusion=$sconclusion Step started=$(TZ=Asia/Kolkata date -d "$sstarted" "+%Y-%m-%d %H:%M:%S IST" 2>/dev/null || printf "%s" "$sstarted") Step completed=$(TZ=Asia/Kolkata date -d "$scompleted" "+%Y-%m-%d %H:%M:%S IST" 2>/dev/null || printf "%s" "$scompleted")"
      essential "  STEP $sn: $sname | status=$sstatus | conclusion=$sconclusion"
      essential "  Step started: $(TZ=Asia/Kolkata date -d "$sstarted" "+%Y-%m-%d %H:%M:%S IST" 2>/dev/null || printf "%s" "$sstarted")"
      essential "  Step completed: $(TZ=Asia/Kolkata date -d "$scompleted" "+%Y-%m-%d %H:%M:%S IST" 2>/dev/null || printf "%s" "$scompleted")"
      if [[ "$sconclusion" == skipped ]]; then emit 'Skipped step; no log expected.'; essential '  Step log skipped.'; SKIPPED=$((SKIPPED+1)); continue; fi
      [[ "$sn" =~ ^[0-9]+$ ]] || { emit 'ERROR: invalid step number'; FAILED=$((FAILED+1)); continue; }
      download_step "$jid" "$sn" "$sname" || true
    done < <(jq -c '(.steps//[])|map(select(.status=="completed"))|sort_by(.number)[]' <<< "$job")
  done < <(jq -c '.jobs[]' "$ordered" | while IFS= read -r j; do f="$WORK/job-object-$RANDOM.json"; printf '%s\n' "$j" > "$f"; printf '%s\n' "$f"; done)
}

release_lookup() {
  local tag="$1" encoded="$WORK/tag-$RANDOM.txt" response="$WORK/release-$RANDOM.json"
  jq -rn --arg t "$tag" '$t|@uri' > "$encoded"
  local escaped; escaped="$(cat "$encoded")"
  curl_call "Look up release tag $tag" GET "$API/repos/$OWNER/$REPO/releases/tags/$escaped" "$response" api
  LOOKUP_STATUS="$STATUS"; LOOKUP_RC="$CURL_RC"; LOOKUP_BODY="$response"
}

select_release() {
  local selected="$RUN_ID" fallback=1 id body="$WORK/release-request.json" response="$WORK/release-response.json"
  FALLBACK_USED=0
  FALLBACK_NOTICE="The requested release tag $TAG was unavailable; this report is being published to run-ID release tag $RUN_ID."
  if [[ -n "$TAG" ]]; then
    release_lookup "$TAG"
    if [[ "$LOOKUP_STATUS" == 200 ]] && jq -e '.id and .upload_url' "$LOOKUP_BODY" >/dev/null; then
      selected="$TAG"; fallback=0; cp "$LOOKUP_BODY" "$WORK/selected-release.json"; body_to_report 'REQUESTED RELEASE RESPONSE' "$LOOKUP_BODY"
    elif [[ "$LOOKUP_STATUS" == 404 && "$LOOKUP_RC" == 0 ]]; then
      body_to_report 'REQUESTED RELEASE NOT FOUND' "$LOOKUP_BODY"; emit "Requested tag $TAG is unavailable; using run-ID release tag $RUN_ID."; FALLBACK_USED=1
    else body_to_report 'REQUESTED RELEASE LOOKUP ERROR' "$LOOKUP_BODY"; ERRORS=$((ERRORS+1)); return 1; fi
  fi
  if (( fallback )); then
    release_lookup "$RUN_ID"
    if [[ "$LOOKUP_STATUS" == 200 ]] && jq -e '.id and .upload_url' "$LOOKUP_BODY" >/dev/null; then
      cp "$LOOKUP_BODY" "$WORK/selected-release.json"; id="$(jq -r '.id' "$LOOKUP_BODY")"; body_to_report 'RUN-ID RELEASE RESPONSE' "$LOOKUP_BODY"
      if (( FALLBACK_USED )); then
        release_notes="$(jq -r '.body // ""' "$LOOKUP_BODY")"
        if [[ "$release_notes" != *"$FALLBACK_NOTICE"* ]]; then
          release_notes="$release_notes

### Release tag fallback

$FALLBACK_NOTICE

Requested tag: $TAG
Fallback release tag: $RUN_ID"
        fi
        jq -n --arg body "$release_notes" '{body:$body,make_latest:"true"}' > "$body"
      else
        jq -n '{make_latest:"true"}' > "$body"
      fi
      curl_call 'Update run-ID release metadata' PATCH "$API/repos/$OWNER/$REPO/releases/$id" "$response" api "$body" application/json
      if [[ "$STATUS" == 200 ]]; then cp "$response" "$WORK/selected-release.json"; body_to_report 'SET LATEST RELEASE RESPONSE' "$response"; else body_to_report 'SET LATEST RELEASE ERROR' "$response"; ERRORS=$((ERRORS+1)); fi
    elif [[ "$LOOKUP_STATUS" == 404 && "$LOOKUP_RC" == 0 ]]; then
      body_to_report 'RUN-ID RELEASE NOT FOUND' "$LOOKUP_BODY"
      release_notes="Workflow-wide diagnostic logs. Repository: $REPO_FULL; run: $RUN_ID; attempt: $ATTEMPT; workflow: ${GITHUB_WORKFLOW:-unknown}; commit: ${GITHUB_SHA:-unknown}"
      if (( FALLBACK_USED )); then release_notes="$release_notes

### Release tag fallback

$FALLBACK_NOTICE

Requested tag: $TAG
Fallback release tag: $RUN_ID"; fi
      jq -n --arg tag "$RUN_ID" --arg name "Workflow logs — run $RUN_ID (attempt $ATTEMPT)" --arg body "$release_notes" --arg target "${GITHUB_SHA:-main}" '{tag_name:$tag,target_commitish:$target,name:$name,body:$body,draft:false,prerelease:false,make_latest:"true"}' > "$body"
      curl_call "Create fallback release $RUN_ID at workflow commit" POST "$API/repos/$OWNER/$REPO/releases" "$response" api "$body" application/json
      if [[ "$STATUS" == 201 ]] && jq -e '.id and .upload_url' "$response" >/dev/null; then
        cp "$response" "$WORK/selected-release.json"; body_to_report 'CREATE RELEASE RESPONSE' "$response"
      elif [[ "$STATUS" == 403 || "$STATUS" == 404 ]]; then
        body_to_report 'CREATE RELEASE AT WORKFLOW COMMIT FAILED; RETRYING DEFAULT BRANCH' "$response"
        emit 'Retrying release creation without target_commitish so GitHub uses the repository default branch.'
        release_notes="Workflow-wide diagnostic logs. Repository: $REPO_FULL; run: $RUN_ID; attempt: $ATTEMPT; workflow: ${GITHUB_WORKFLOW:-unknown}; commit: ${GITHUB_SHA:-unknown}. Release tag target defaults to the repository default branch."
        if (( FALLBACK_USED )); then release_notes="$release_notes

### Release tag fallback

$FALLBACK_NOTICE

Requested tag: $TAG
Fallback release tag: $RUN_ID"; fi
        jq -n --arg tag "$RUN_ID" --arg name "Workflow logs — run $RUN_ID (attempt $ATTEMPT)" --arg body "$release_notes" '{tag_name:$tag,name:$name,body:$body,draft:false,prerelease:false,make_latest:"true"}' > "$body"
        curl_call "Create fallback release $RUN_ID on default branch" POST "$API/repos/$OWNER/$REPO/releases" "$response" api "$body" application/json
        if [[ "$STATUS" == 201 ]] && jq -e '.id and .upload_url' "$response" >/dev/null; then
          cp "$response" "$WORK/selected-release.json"; body_to_report 'CREATE RELEASE DEFAULT-BRANCH FALLBACK RESPONSE' "$response"
        else body_to_report 'CREATE RELEASE FALLBACK ERROR' "$response"; ERRORS=$((ERRORS+1)); return 1; fi
      else body_to_report 'CREATE RELEASE ERROR' "$response"; ERRORS=$((ERRORS+1)); return 1; fi
    else body_to_report 'RUN-ID RELEASE LOOKUP ERROR' "$LOOKUP_BODY"; ERRORS=$((ERRORS+1)); return 1; fi
  fi
  SELECTED_TAG="$selected"; RELEASE_ID="$(jq -r '.id' "$WORK/selected-release.json")"
  UPLOAD_URL="$(jq -r '.upload_url' "$WORK/selected-release.json" | sed 's/{?name,label}$//')"
  RELEASE_HTML="$(jq -r '.html_url // ""' "$WORK/selected-release.json")"
  emit "Selected release: tag=$SELECTED_TAG id=$RELEASE_ID url=$RELEASE_HTML"
}

publish_report() {
  local stamp short_sha base file suffix asset existing page assets="$WORK/assets.json"
  local upload_body="$WORK/upload.json" verify="$WORK/verify.json" size actual_size
  stamp="$(TZ=Asia/Kolkata date '+%Y%m%d-%H%M%S')"
  short_sha="${GITHUB_SHA:-unknown}"; short_sha="${short_sha:0:7}"
  base="${OWNER}_${REPO}_${RUN_ID}_${stamp}_${short_sha}"
  page=1; existing='[]'
  while :; do
    curl_call "List release assets page $page" GET "$API/repos/$OWNER/$REPO/releases/$RELEASE_ID/assets?per_page=100&page=$page" "$assets" api
    [[ "$STATUS" == 200 && "$CURL_RC" == 0 ]] || { body_to_report 'LIST ASSETS ERROR' "$assets"; ERRORS=$((ERRORS+1)); return 1; }
    existing="$(jq -s '.[0] + .[1]' <(printf '%s' "$existing") "$assets")"
    (( $(jq 'length' "$assets") < 100 )) && break
    page=$((page+1))
  done
  body_to_report 'CURRENT RELEASE ASSETS' "$assets"
  for file in "$VERBOSE_REPORT" "$ESSENTIAL_REPORT"; do
    local kind encoded endpoint snapshot
    if [[ "$file" == "$VERBOSE_REPORT" ]]; then kind=verbose; else kind=essential; fi
    # Freeze each report before measuring/uploading it. Console diagnostics must
    # never mutate the bytes being verified.
    snapshot="$WORK/upload-${kind}.log"
    cp "$file" "$snapshot"
    suffix=0; asset="${base}-${kind}.log"
    while jq -e --arg n "$asset" 'any(.[]; .name==$n)' <<< "$existing" >/dev/null; do suffix=$((suffix+1)); asset="${base}-${kind}-${suffix}.log"; done
    size="$(wc -c < "$snapshot" | tr -d ' ')"
    emit "Uploading $kind report: $asset ($size bytes)"
    encoded="$(jq -rn --arg n "$asset" '$n|@uri')"; endpoint="$UPLOAD_URL?name=$encoded"
    curl_call "Upload $kind report $asset" POST "$endpoint" "$upload_body" upload "$snapshot" 'text/plain; charset=utf-8'
    body_to_report "$kind REPORT UPLOAD RESPONSE" "$upload_body"
    [[ "$STATUS" == 201 && "$CURL_RC" == 0 ]] || { ERRORS=$((ERRORS+1)); return 1; }
    curl_call "Verify uploaded $kind report" GET "$API/repos/$OWNER/$REPO/releases/$RELEASE_ID" "$verify" api
    [[ "$STATUS" == 200 ]] || { body_to_report "$kind REPORT VERIFICATION ERROR" "$verify"; ERRORS=$((ERRORS+1)); return 1; }
    actual_size="$(jq -r --arg n "$asset" '.assets[]?|select(.name==$n)|.size' "$verify" | head -n1)"
    if [[ "$actual_size" != "$size" ]]; then emit "ERROR: $kind report size mismatch; expected=$size actual=${actual_size:-missing}"; ERRORS=$((ERRORS+1)); return 1; fi
    emit "VERIFIED: $asset ($actual_size bytes)"
    existing="$(jq -s '.[0] + [.[1].assets[]?]' <(printf '%s' "$existing") "$verify")"
  done
}

record_release_destination() {
  local result="$1" selected="${SELECTED_TAG:-}" release_id="${RELEASE_ID:-}" release_url="${RELEASE_HTML:-}" reason
  if [[ "$result" == selected ]]; then
    if (( FALLBACK_USED )); then
      reason="Requested tag $TAG was unavailable; selected the run-ID fallback."
    elif [[ -n "$TAG" ]]; then
      reason="Requested release tag was found and selected."
    else
      reason="No release tag was supplied; selected the workflow run-ID release."
    fi
    {
      printf 'RELEASE DESTINATION\n'
      printf 'Selected release tag: %s\n' "$selected"
      printf 'Release ID: %s\n' "$release_id"
      printf 'Release URL: %s\n' "${release_url:-unavailable}"
      printf 'Selection: %s\n\n' "$reason"
    } > "$WORK/release-destination.txt"
  else
    {
      printf 'RELEASE DESTINATION\n'
      printf 'Selected release: NONE\n'
      printf 'Reason: release selection failed; no report upload destination was selected.\n\n'
    } > "$WORK/release-destination.txt"
  fi
  # Prepend after collection and release selection, so both reports state the
  # actual destination before their job details and before being uploaded.
  for report_file in "$VERBOSE_REPORT" "$ESSENTIAL_REPORT"; do
    local combined="$WORK/prepend-$(basename "$report_file")"
    cat "$WORK/release-destination.txt" "$report_file" > "$combined"
    cat "$combined" > "$report_file"
  done
}

emit '================================================================'
emit 'GITHUB ACTIONS WORKFLOW-WIDE LOG COLLECTOR'
emit 'REPORT GUIDE'
emit '  1. Run metadata and automatic collector identity detection'
emit '  2. Workflow-job discovery (complete paginated API response)'
emit '  3. Numbered index of every job, including this collector'
emit '  4. Detailed job sections; completed step logs are nested under each job'
emit '  5. Collection summary and release publication'
emit '================================================================'
emit "Version: $VERSION"
emit "Log collection started: $(TZ=Asia/Kolkata date '+%Y-%m-%d %H:%M:%S IST')"
emit "Repository: $REPO_FULL"
emit "Workflow: ${GITHUB_WORKFLOW:-unknown}"
emit "Run ID: $RUN_ID | Attempt: $ATTEMPT"
emit "Commit: ${GITHUB_SHA:-unknown} | Ref: ${GITHUB_REF:-unknown} | Event: ${GITHUB_EVENT_NAME:-unknown}"
emit "Runner: ${RUNNER_NAME:-unknown} | OS: ${RUNNER_OS:-unknown} | Arch: ${RUNNER_ARCH:-unknown}"
emit "Collector job identity: automatic detection from unique runner metadata, with a single-active-job fallback"
emit "Requested release tag: ${TAG:-<none; run ID fallback>}"
emit "API: $API | Version: $API_VERSION"
emit "Verbose report: $VERBOSE_REPORT"; emit "Essential report: $ESSENTIAL_REPORT"
emit 'curl diagnostics: complete API GET traces and full curl verbose output for downloads and mutations; response headers and transfer metadata are captured.'
emit 'Verbose report includes complete collector diagnostics, HTTP traces, response headers/bodies, and unmodified downloaded job logs. Essential report contains run/job/step metadata, unmodified downloaded logs, and collection summary.'; emit 'No script-level redaction, masking, censorship, or content filtering is applied to captured diagnostics or downloaded log bodies.'

if fetch_jobs; then
  if ! process_jobs; then emit 'ERROR: Unexpected job-processing failure; continuing to publish partial report.'; ERRORS=$((ERRORS+1)); fi
else emit 'WARNING: Job discovery failed; continuing to publish diagnostics collected so far.'; fi

emit ''; emit '================ COLLECTION SUMMARY ================'
emit "Jobs discovered: $JOBS (collector included)"; emit "Job numbering: 1 through $JOBS (start-time order; no job removed from the total)"; emit "Collector job: $COLLECTOR_JOB_ID (job $COLLECTOR_JOB_INDEX of $JOBS)"; emit "Collector job log: deferred; this script does not retrieve its own log while running"; emit "Step log attempts: $ATTEMPTS"; emit "Step logs retrieved: $SUCCEEDED"; emit "Step log failures: $FAILED"; emit "Other jobs not completed yet: $INCOMPLETE_JOBS"; emit "Steps excluded (not completed/skipped): $SKIPPED"; emit "Whole-job fallbacks: $FALLBACKS"; emit "Step-log bytes: $BYTES"; emit "Other errors: $ERRORS"
emit "Log collection finished: $(TZ=Asia/Kolkata date '+%Y-%m-%d %H:%M:%S IST')"
{
  printf '\nCOLLECTION SUMMARY\n'
  printf 'Jobs discovered: %s (collector included)\nJob numbering: 1 through %s (start-time order; no job removed from the total)\nCollector job: %s (job %s of %s)\nCollector job log: deferred; this script does not retrieve its own log while running\nStep-log attempts: %s\nStep logs retrieved: %s\nStep log failures: %s\nOther jobs not completed yet: %s\nSteps skipped/excluded: %s\nWhole-job fallbacks: %s\nStep-log bytes: %s\nOther errors: %s\n' "$JOBS" "$JOBS" "$COLLECTOR_JOB_ID" "$COLLECTOR_JOB_INDEX" "$JOBS" "$ATTEMPTS" "$SUCCEEDED" "$FAILED" "$INCOMPLETE_JOBS" "$SKIPPED" "$FALLBACKS" "$BYTES" "$ERRORS"
  printf 'Log collection finished: %s\n' "$(TZ=Asia/Kolkata date '+%Y-%m-%d %H:%M:%S IST')"
} >> "$ESSENTIAL_REPORT"

if (( SELF_ID_ERROR )); then
  record_release_destination failed
  emit 'FATAL: refusing to publish reports because the collector job could not be identified safely.'
elif select_release; then
  record_release_destination selected
  publish_report || true
else
  record_release_destination failed
  emit 'ERROR: release selection failed; report remains available locally.'
fi

emit ''; emit '================ FINAL RESULT ================'
emit "Verbose report: $VERBOSE_REPORT"; emit "Essential report: $ESSENTIAL_REPORT"; emit "Jobs: $JOBS | Retrieved step logs: $SUCCEEDED/$ATTEMPTS | Failed step logs: $FAILED | Other errors: $ERRORS"
[[ -z "${RELEASE_HTML:-}" ]] || emit "Release: $RELEASE_HTML"
if (( ERRORS > 0 || FAILED > 0 )); then emit 'COLLECTOR RESULT: PARTIAL/FAILED'; exit 1; fi
emit 'COLLECTOR RESULT: SUCCESS'; exit 0
\n\t'

# Catch unexpected failures that are not handled by the script's normal
# API/collection error paths. Always print to the Actions console; also append
# to the verbose report when it has already been initialized.
collector_unexpected_error() {
  local status="$1" line="$2" command="$3"
  trap - ERR
  printf 'FATAL: unexpected command failure (exit %s) at script line %s: %s\n' \
    "$status" "$line" "$command" >&2
  if [[ -n "${VERBOSE_REPORT:-}" ]]; then
    printf 'FATAL: unexpected command failure (exit %s) at script line %s: %s\n' \
      "$status" "$line" "$command" >> "$VERBOSE_REPORT" 2>/dev/null || true
  fi
  exit "$status"
}
trap 'collector_unexpected_error "$?" "$LINENO" "$BASH_COMMAND"' ERR

VERSION=0.5.2
API_VERSION="${GITHUB_API_VERSION:-2026-03-10}"
API="${GITHUB_API_URL:-https://api.github.com}"
RETRIES="${LOG_COLLECTOR_CURL_RETRIES:-3}"
RETRY_DELAY="${LOG_COLLECTOR_CURL_RETRY_DELAY:-2}"
STEP_RETRIES="${LOG_COLLECTOR_STEP_RETRIES:-3}"
STEP_DELAY="${LOG_COLLECTOR_STEP_RETRY_DELAY:-3}"
TAG=""; OUTPUT=""; TAG_SET=0

usage() {
  cat <<USAGE
GitHub Actions Workflow Log Collector v$VERSION
  $0 [OPTIONS] [TAG]
  $0 --tag TAG
  $0 -TAG

RELEASE TAG
  --tag TAG, -t TAG   Publish both reports to the specified existing GitHub
                      Release. If the tag does not exist, publish to a
                      release tagged with GITHUB_RUN_ID and record the
                      requested-tag fallback in the release notes.
  -TAG                Shorthand for --tag TAG. Example: -app-v1.2.0
  No tag               Use the GITHUB_RUN_ID release.

OTHER OPTIONS
  --output FILE, -o FILE
                      Also write the verbose report to FILE. The essential
                      report remains in the collector's temporary directory.
  --help, -h           Display this help and exit.

REQUIRED ENVIRONMENT
  GITHUB_REPOSITORY    Repository in owner/name form.
  GITHUB_RUN_ID        GitHub Actions workflow run ID.
  GH_TOKEN or
  GITHUB_TOKEN         Token with Actions: read and Contents: write access.

OPTIONAL ENVIRONMENT
  GITHUB_RUN_ATTEMPT   Run attempt number (defaults to 1).
  GITHUB_WORKFLOW      Workflow name included in report metadata.
  GITHUB_SHA           Commit SHA included in report metadata and release.
  GITHUB_REF           Git ref included in report metadata.
  GITHUB_EVENT_NAME    Trigger event included in report metadata.
  GITHUB_API_URL       GitHub API base URL (defaults to https://api.github.com).
  GITHUB_API_VERSION   REST API version (defaults to 2026-03-10).
  LOG_COLLECTOR_CURL_RETRIES
                       curl GET retry count (defaults to 3).
  LOG_COLLECTOR_CURL_RETRY_DELAY
                       Delay between curl retries in seconds (defaults to 2).
  LOG_COLLECTOR_STEP_RETRIES
                       Step-log download attempts (defaults to 3).
  LOG_COLLECTOR_STEP_RETRY_DELAY
                       Delay between step-log attempts in seconds (defaults to 3).

REPORTS
  Verbose report       Collector output, complete HTTP diagnostics, response
                       headers/bodies, and downloaded workflow logs.
  Essential report     Run/job/step metadata, downloaded workflow logs, and
                       the collection summary.
  Both reports are uploaded as assets to the selected GitHub Release.
  All timestamps are displayed in India Standard Time (IST).

BEHAVIOR
  Every job returned for this workflow-run attempt is listed and numbered,
  including the active collector job. This script does not attempt to retrieve
  its own log while running; the complete final log is available after the job
  finishes. Other jobs' completed step logs are retrieved in step-number order.
  The collector identifies itself from the active job and runner metadata; it
  does not assume that it is the last job. Downloaded log bodies are copied
  without modification. No script-level redaction, masking, or censorship is
  applied to captured HTTP diagnostics or downloaded log bodies.

EXAMPLES
  $0
  $0 --tag app-a1b2c3d
  $0 -app-a1b2c3d
  $0 --output ./workflow-logs.log --tag app-a1b2c3d

EXIT STATUS
  0  Collection and publication completed without reported log errors.
  1  Collection was partial/failed or publication reported an error.
  2  Invalid arguments, missing required environment, or missing dependency.
USAGE
}
while (($#)); do
  case "$1" in
    --tag|-t)
      [[ $# -ge 2 && -n "$2" ]] || { echo 'ERROR: --tag requires a non-empty value.' >&2; exit 2; }
      (( TAG_SET == 0 )) || { echo 'ERROR: specify the release tag only once.' >&2; exit 2; }
      TAG="$2"; TAG_SET=1; shift 2 ;;
    --output|-o)
      [[ $# -ge 2 && -n "$2" ]] || { echo 'ERROR: --output requires a non-empty path.' >&2; exit 2; }
      OUTPUT="$2"; shift 2 ;;
    --help|-h) usage; exit 0 ;;
    --*) echo "ERROR: unknown option: $1" >&2; usage >&2; exit 2 ;;
    -?*)
      (( TAG_SET == 0 )) || { echo 'ERROR: specify the release tag only once.' >&2; exit 2; }
      TAG="$(printf '%s' "$1" | cut -c2-)"
      [[ -n "$TAG" ]] || { echo 'ERROR: shorthand tag cannot be empty.' >&2; exit 2; }
      TAG_SET=1; shift ;;
    *)
      (( TAG_SET == 0 )) || { echo 'ERROR: specify the release tag only once.' >&2; exit 2; }
      TAG="$1"; TAG_SET=1; shift ;;
  esac
done

REPO_FULL="${GITHUB_REPOSITORY:-}"
RUN_ID="${GITHUB_RUN_ID:-}"
ATTEMPT="${GITHUB_RUN_ATTEMPT:-1}"
TOKEN="${GH_TOKEN:-${GITHUB_TOKEN:-}}"
[[ -n "$REPO_FULL" && -n "$RUN_ID" && -n "$TOKEN" ]] || {
  echo 'ERROR: GITHUB_REPOSITORY, GITHUB_RUN_ID, and GH_TOKEN/GITHUB_TOKEN are required.' >&2; exit 2;
}
command -v curl >/dev/null || { echo 'ERROR: curl is required' >&2; exit 2; }
command -v jq >/dev/null || { echo 'ERROR: jq is required' >&2; exit 2; }
OWNER="${REPO_FULL%%/*}"; REPO="${REPO_FULL#*/}"
[[ -n "$OWNER" && -n "$REPO" && "$OWNER" != "$REPO" ]] || { echo "Invalid GITHUB_REPOSITORY: $REPO_FULL" >&2; exit 2; }

TMP_ROOT="${RUNNER_TEMP:-${TMPDIR:-/tmp}}"
WORK="$(mktemp -d "$TMP_ROOT/log-collector-${RUN_ID}-${ATTEMPT}.XXXXXX")"
VERBOSE_REPORT="${OUTPUT:-$WORK/workflow-logs-${RUN_ID}-attempt-${ATTEMPT}-verbose.log}"
ESSENTIAL_REPORT="$WORK/workflow-logs-${RUN_ID}-attempt-${ATTEMPT}-essential.log"
REPORT="$VERBOSE_REPORT"
mkdir -p "$(dirname "$REPORT")"; : > "$VERBOSE_REPORT"; : > "$ESSENTIAL_REPORT"
JOBS_ARRAY="$WORK/jobs-array.json"; JOBS_JSON="$WORK/jobs.json"; printf '[]\n' > "$JOBS_ARRAY"
ERRORS=0; JOBS=0; ATTEMPTS=0; SUCCEEDED=0; FAILED=0; SKIPPED=0; BYTES=0; FALLBACKS=0; INCOMPLETE_JOBS=0; SELF_ID_ERROR=0; COLLECTOR_JOB_ID=""; COLLECTOR_JOB_INDEX=0
# Verbose captures the complete collector console stream and HTTP diagnostics.
# Essential receives only run/job/step metadata, unmodified downloaded logs,
# and the final collection summary.
log_stream() { tee -a "$VERBOSE_REPORT"; }
emit() { printf '%s\n' "$*" | tee -a "$VERBOSE_REPORT"; }
essential() { printf '%s\n' "$*" >> "$ESSENTIAL_REPORT"; }
body_to_report() {
  local title="$1" file="$2"; emit "----- $title -----"
  if [[ -s "$file" ]]; then cat "$file" | log_stream; printf '\n' | log_stream >/dev/null; else emit '[empty body]'; fi
  emit "----- END $title -----"
}
# Seed the essential report with identifying metadata. Step bodies are appended
# byte-for-byte later; only surrounding labels and metadata are added.
{
  printf 'WORKFLOW LOG COLLECTION\n'
  printf 'Repository: %s\n' "$REPO_FULL"
  printf 'Workflow/run name: %s\n' "${GITHUB_WORKFLOW:-unknown}"
  printf 'Run ID: %s\nAttempt: %s\n' "$RUN_ID" "$ATTEMPT"
  printf 'Commit: %s\nRef: %s\nEvent: %s\n' "${GITHUB_SHA:-unknown}" "${GITHUB_REF:-unknown}" "${GITHUB_EVENT_NAME:-unknown}"
  printf 'Log collection started: %s\n\n' "$(TZ=Asia/Kolkata date '+%Y-%m-%d %H:%M:%S IST')"
} >> "$ESSENTIAL_REPORT"

# HTTP diagnostics are emitted verbatim to verbose only. Downloaded step-log bodies are never transformed.

# curl_call LABEL METHOD URL BODY_FILE AUTH(api|upload|none) [REQUEST_FILE] [CONTENT_TYPE] [FOLLOW(0|1)]
# Globals: STATUS CURL_RC HEADERS BODY VERBOSE REDIRECTS TRANSFER_BYTES ELAPSED.
curl_call() {
  local label="$1" method="$2" url="$3" out="$4" auth="$5" req="${6:-}" ctype="${7:-}" follow="${8:-0}"
  local headers="$WORK/headers.$$.${RANDOM}" verbose="$WORK/verbose.$$.${RANDOM}" trace="$WORK/trace.$$.${RANDOM}" meta rc
  local -a args
  : > "$headers"; : > "$verbose"; : > "$trace"; : > "$out"
  args=(--silent --show-error --trace-time --connect-timeout 30 --max-time 600 --max-redirs 10
        --request "$method" --dump-header "$headers" --output "$out"
        --write-out $'\n__META__%{http_code}\t%{num_redirects}\t%{size_download}\t%{time_total}\n')
  [[ "$method" != GET ]] || args+=(--retry "$RETRIES" --retry-delay "$RETRY_DELAY" --retry-connrefused)
  [[ "$follow" != 1 ]] || args+=(--location)
  if [[ "$auth" == api || "$auth" == upload ]]; then
    args+=(--header "Authorization: Bearer $TOKEN" --header 'Accept: application/vnd.github+json' --header "X-GitHub-Api-Version: $API_VERSION")
  else args+=(--header 'Accept: */*'); fi
  [[ -z "$ctype" ]] || args+=(--header "Content-Type: $ctype")
  [[ -z "$req" ]] || args+=(--data-binary "@$req")
  # Record complete API request/response traces and full curl diagnostics for
  # downloads and mutations. Temporary download URLs are displayed in full.
  if [[ "$method" == GET && "$auth" == api ]]; then args+=(--trace-ascii "$trace" --trace-time --trace-ids)
  else args+=(--verbose); fi

  emit ''; emit "========== HTTP: $label =========="; emit "$method $url"
  emit 'curl: full --trace-ascii for API GETs; --verbose for downloads and mutations; --connect-timeout 30, --max-time 600, --max-redirs 10'
  [[ "$method" != GET ]] || emit "GET retry policy: $RETRIES retries; delay ${RETRY_DELAY}s; retry connection refused"
  if [[ "$auth" == api || "$auth" == upload ]]; then emit "Authorization: Bearer $TOKEN"; emit 'Accept: application/vnd.github+json'; emit "X-GitHub-Api-Version: $API_VERSION"; else emit 'Authorization: not sent to download host'; fi
  [[ -z "$ctype" ]] || emit "Content-Type: $ctype"
  if [[ -n "$req" ]]; then
    req_bytes="$(wc -c < "$req" | tr -d ' ')"
    emit "Request body: $req (${req_bytes} bytes)"
    [[ "$ctype" != application/json ]] || body_to_report 'JSON REQUEST BODY' "$req"
  fi

  set +e; meta="$(curl "${args[@]}" "$url" 2>"$verbose")"; rc=$?; set -e
  STATUS="$(printf '%s' "$meta" | sed -n 's/.*__META__\([0-9][0-9][0-9]\).*/\1/p' | tail -n1)"; STATUS="${STATUS:-000}"
  REDIRECTS="$(printf '%s' "$meta" | awk -F '\t' '/__META__/ {print $2}' | tail -n1)"; REDIRECTS="${REDIRECTS:-0}"
  TRANSFER_BYTES="$(printf '%s' "$meta" | awk -F '\t' '/__META__/ {print $3}' | tail -n1)"; TRANSFER_BYTES="${TRANSFER_BYTES:-0}"
  ELAPSED="$(printf '%s' "$meta" | awk -F '\t' '/__META__/ {print $4}' | tail -n1)"; ELAPSED="${ELAPSED:-unknown}"
  CURL_RC="$rc"; HEADERS="$headers"
  emit "curl exit=$CURL_RC HTTP=$STATUS redirects=$REDIRECTS bytes=$TRANSFER_BYTES seconds=$ELAPSED"
  if [[ -s "$trace" ]]; then
    emit '--- full curl protocol trace (complete, unmodified) ---'
    cat "$trace" | log_stream
    emit '--- end full curl protocol trace ---'
  else
    emit '--- curl verbose diagnostics (complete, unmodified) ---'
    cat "$verbose" | log_stream
  fi
  emit '--- response headers (complete, unmodified) ---'
  [[ ! -s "$headers" ]] || cat "$headers" | log_stream
  (( rc == 0 )) || { emit "WARNING: curl transport exit code $rc"; ERRORS=$((ERRORS+1)); }
}

location_from_headers() {
  awk 'tolower($1)=="location:" {$1=""; sub(/^[[:space:]]+/,""); sub(/\r$/,""); v=$0} END {if(v!="") print v}' "$1"
}

# GitHub's step/job log endpoints return 302. Fetch the Location separately so
# the API bearer token is never forwarded to the temporary blob-download host.
download_redirected_log() {
  local label="$1" endpoint="$2" dest="$3" api_body="$WORK/api-redirect-$RANDOM.body" loc
  curl_call "$label: request redirect" GET "$endpoint" "$api_body" api
  if [[ "$STATUS" == 200 ]]; then cp "$api_body" "$dest"; return 0; fi
  if [[ "$STATUS" != 302 ]]; then body_to_report "$label API ERROR BODY" "$api_body"; return 1; fi
  loc="$(location_from_headers "$HEADERS")"
  if [[ -z "$loc" ]]; then emit "ERROR: $label returned 302 without Location"; return 1; fi
  curl_call "$label: fetch temporary log URL" GET "$loc" "$dest" none '' '' 1
  [[ "$STATUS" == 200 && "$CURL_RC" == 0 ]] || { body_to_report "$label DOWNLOAD ERROR BODY" "$dest"; return 1; }
  return 0
}

download_step() {
  local jid="$1" number="$2" name="$3" dest url attempt bytes
  dest="$WORK/step-${jid}-${number}.log"
  url="$API/repos/$OWNER/$REPO/actions/jobs/$jid/steps/$number/logs"
  ATTEMPTS=$((ATTEMPTS+1))
  emit ''; emit "---------------- STEP $number: $name ----------------"
  for ((attempt=1; attempt<=STEP_RETRIES; attempt++)); do
    emit "Step-log attempt $attempt/$STEP_RETRIES"
    if download_redirected_log "Step log job=$jid step=$number" "$url" "$dest"; then break; fi
    if (( attempt < STEP_RETRIES )); then emit "Retrying in ${STEP_DELAY}s"; sleep "$STEP_DELAY"; fi
  done
  if [[ ! -s "$dest" ]] || grep -Eiq '<Error>|BlobNotFound|<Code>[^<]*(NotFound|Forbidden)' "$dest" 2>/dev/null; then
    emit "STEP LOG FAILED: job=$jid step=$number"; body_to_report 'FAILED STEP RESPONSE BODY' "$dest"; FAILED=$((FAILED+1)); return 1
  fi
  bytes="$(wc -c < "$dest" | tr -d ' ')"; BYTES=$((BYTES+bytes)); SUCCEEDED=$((SUCCEEDED+1))
  emit "Step log retrieved: $bytes bytes"; emit '========== BEGIN ACTUAL STEP LOG BODY (UNMODIFIED) =========='
  essential "----- BEGIN STEP LOG: job=$jid step=$number name=$name -----"
  cat "$dest" | tee -a "$VERBOSE_REPORT"
  cat "$dest" >> "$ESSENTIAL_REPORT"; printf '\n' >> "$ESSENTIAL_REPORT"
  printf '\n' | log_stream >/dev/null
  emit '========== END ACTUAL STEP LOG BODY (UNMODIFIED) =========='
  essential "----- END STEP LOG: job=$jid step=$number -----"
}

fetch_jobs() {
  local page=1 file count next
  emit ''; emit '========== DISCOVER WORKFLOW JOBS =========='
  emit "Repository=$REPO_FULL run=$RUN_ID attempt=$ATTEMPT"
  while :; do
    file="$WORK/jobs-page-$page.json"
    curl_call "List jobs for run attempt page $page" GET "$API/repos/$OWNER/$REPO/actions/runs/$RUN_ID/attempts/$ATTEMPT/jobs?per_page=100&page=$page" "$file" api
    if [[ "$STATUS" != 200 || "$CURL_RC" != 0 ]] || ! jq -e '.jobs|type=="array"' "$file" >/dev/null 2>&1; then
      emit "ERROR: jobs API failed on page $page"; body_to_report 'JOBS API ERROR BODY' "$file"; ERRORS=$((ERRORS+1)); return 1
    fi
    body_to_report "RAW JOBS API PAGE $page" "$file"
    next="$WORK/jobs-array-next.json"; jq -s '.[0] + .[1].jobs' "$JOBS_ARRAY" "$file" > "$next"; mv "$next" "$JOBS_ARRAY"
    count="$(jq '.jobs|length' "$file")"; emit "Jobs on page $page: $count"
    (( count < 100 )) && break
    page=$((page+1))
  done
  # Retain every job in the report. The collector's own live log cannot
  # be retrieved while this script is still executing.
  jq -n --slurpfile jobs "$JOBS_ARRAY" '{jobs:$jobs[0]}' > "$JOBS_JSON"
  JOBS="$(jq '.jobs|length' "$JOBS_JSON")"
  local active_count runner_count
  active_count="$(jq '[.jobs[] | select(.status=="in_progress")] | length' "$JOBS_JSON")"
  runner_count=0
  if [[ -n "${RUNNER_NAME:-}" ]]; then
    runner_count="$(jq --arg runner "$RUNNER_NAME" '[.jobs[] | select(.runner_name==$runner)] | length' "$JOBS_JSON")"
  fi

  # Prefer the unique runner assigned to this executing job. If runner
  # metadata is not uniquely available, fall back to a single in-progress
  # job. Never infer identity from job order or assume the collector is last.
  if [[ "$runner_count" == 1 ]]; then
    COLLECTOR_JOB_ID="$(jq -r --arg runner "$RUNNER_NAME" '.jobs[] | select(.runner_name==$runner) | .id' "$JOBS_JSON")"
    emit "Identified collector by unique runner name: $RUNNER_NAME (job $COLLECTOR_JOB_ID)"
  elif [[ "$active_count" == 1 ]]; then
    COLLECTOR_JOB_ID="$(jq -r '.jobs[] | select(.status=="in_progress") | .id' "$JOBS_JSON")"
    emit "Identified the only in-progress job as the collector: $COLLECTOR_JOB_ID"
  else
    emit "ERROR: cannot uniquely identify collector: active jobs=$active_count; jobs matching this runner=$runner_count."
    emit "The collector will not guess based on job order; refusing to omit or misidentify a job."
    SELF_ID_ERROR=1; ERRORS=$((ERRORS+1)); return 1
  fi
  emit "All workflow jobs retained for reporting: $JOBS (collector included)."
}

process_jobs() {
  local objfile job jid name status conclusion started completed n detail url step job_index=0 index=0 marker
  local ordered="$WORK/jobs-ordered.json"
  jq '.jobs |= sort_by([if .started_at then 0 else 1 end, (.started_at // ""), (.id|tostring)])' "$JOBS_JSON" > "$ordered"
  emit ''
  emit '================ JOB INDEX — ALL WORKFLOW JOBS ================'
  emit "Total jobs: $JOBS (collector included)"
  essential ''
  essential 'JOB INDEX — ALL WORKFLOW JOBS'
  essential "Total jobs: $JOBS (collector included)"
  while IFS= read -r job; do
    index=$((index+1))
    jid="$(jq -r '.id' <<< "$job")"
    name="$(jq -r '.name // "(unnamed job)"' <<< "$job")"
    status="$(jq -r '.status // "unknown"' <<< "$job")"
    conclusion="$(jq -r '.conclusion // "null"' <<< "$job")"
    marker=""
    if [[ "$jid" == "$COLLECTOR_JOB_ID" ]]; then marker=" [COLLECTOR — OWN LOG DEFERRED]"; COLLECTOR_JOB_INDEX="$index"; fi
    emit "$(printf '%02d' "$index")/$JOBS  $name | id=$jid | status=$status | conclusion=$conclusion$marker"
    essential "$(printf '%02d' "$index")/$JOBS  $name | id=$jid | status=$status | conclusion=$conclusion$marker"
  done < <(jq -c '.jobs[]' "$ordered")
  emit '================ END JOB INDEX ================'
  essential 'END JOB INDEX'
  while IFS= read -r objfile; do
    job_index=$((job_index+1))
    job="$(cat "$objfile")"; jid="$(jq -r '.id // empty' <<< "$job")"; name="$(jq -r '.name // "(unnamed job)"' <<< "$job")"
    status="$(jq -r '.status // "unknown"' <<< "$job")"; conclusion="$(jq -r '.conclusion // "null"' <<< "$job")"
    started="$(jq -r '.started_at // "unknown"' <<< "$job")"; completed="$(jq -r '.completed_at // "not completed"' <<< "$job")"
    n="$(jq '(.steps // [])|length' <<< "$job")"
    emit ''; emit '################################################################'
    emit "JOB $job_index OF $JOBS — $name"; emit "Job number: $job_index of $JOBS"; emit "Job ID: $jid"; emit "Status: $status"; emit "Conclusion: $conclusion"
    emit "Runner: $(jq -r '.runner_name // "unknown"' <<< "$job") (ID $(jq -r '.runner_id // "unknown"' <<< "$job"))"
    emit "Job started: $(TZ=Asia/Kolkata date -d "$started" "+%Y-%m-%d %H:%M:%S IST" 2>/dev/null || printf "%s" "$started")"; emit "Job completed: $(TZ=Asia/Kolkata date -d "$completed" "+%Y-%m-%d %H:%M:%S IST" 2>/dev/null || printf "%s" "$completed")"; emit "Step summaries: $n"
    essential "JOB $job_index OF $JOBS — $name | id=$jid | status=$status | conclusion=$conclusion"
    essential "Runner: $(jq -r '.runner_name // "unknown"' <<< "$job")"
    essential "Job started: $(TZ=Asia/Kolkata date -d "$started" "+%Y-%m-%d %H:%M:%S IST" 2>/dev/null || printf "%s" "$started")"
    essential "Job completed: $(TZ=Asia/Kolkata date -d "$completed" "+%Y-%m-%d %H:%M:%S IST" 2>/dev/null || printf "%s" "$completed")"
    [[ -n "$jid" ]] || { emit 'ERROR: job ID missing'; ERRORS=$((ERRORS+1)); continue; }
    if [[ "$jid" == "$COLLECTOR_JOB_ID" ]]; then
      emit ''
      emit 'THIS IS THE LOG-COLLECTOR JOB.'
      emit 'It is included in the workflow job count and numbering.'
      emit 'This script does not retrieve its own log while it is running; the complete final log is available only after the collector job finishes.'
      emit 'Other jobs are still processed normally, regardless of this job position.'
      essential '  THIS IS THE LOG-COLLECTOR JOB.'
      essential '  Included in total job count and numbering. This script does not retrieve its own log while running; the complete final log is available after the collector job finishes.'
      continue
    fi
    if [[ "$status" != completed ]]; then
      INCOMPLETE_JOBS=$((INCOMPLETE_JOBS+1))
      if (( n == 0 )); then
        emit "Job is not completed (status=$status); it remains listed and numbered, but no log is available to collect yet."
        essential "  Job not completed (status=$status); listed and numbered, no log retrieved yet."
        continue
      fi
    fi
    if (( n == 0 )); then
      detail="$WORK/job-$jid.json"; url="$API/repos/$OWNER/$REPO/actions/jobs/$jid"
      local detail_try
      for ((detail_try=1; detail_try<=3; detail_try++)); do
        emit "Step metadata fallback lookup for job $jid: attempt $detail_try/3"
        curl_call "Get individual job details $jid" GET "$url" "$detail" api
        if [[ "$STATUS" == 200 && "$CURL_RC" == 0 ]] && jq -e '.steps|type=="array"' "$detail" >/dev/null 2>&1; then
          job="$(cat "$detail")"; n="$(jq '(.steps // [])|length' <<< "$job")"
          if (( n > 0 )); then body_to_report "INDIVIDUAL JOB DETAILS $jid" "$detail"; break; fi
        fi
        (( detail_try == 3 )) || sleep 2
      done
    fi
    if (( n == 0 )); then
      if [[ "$status" == completed && "$conclusion" != skipped ]]; then
        FALLBACKS=$((FALLBACKS+1)); emit 'No step summaries: trying complete job-log fallback.'
        local fallback="$WORK/job-$jid-fallback.log"
        if download_redirected_log "Complete job log fallback job=$jid" "$API/repos/$OWNER/$REPO/actions/jobs/$jid/logs" "$fallback"; then
          emit '--------------- BEGIN ACTUAL COMPLETE JOB LOG (UNMODIFIED) ---------------'
          essential "----- BEGIN COMPLETE JOB LOG: job=$jid name=$name -----"
          cat "$fallback" | tee -a "$VERBOSE_REPORT"
          cat "$fallback" >> "$ESSENTIAL_REPORT"; printf '\n' >> "$ESSENTIAL_REPORT"
          emit '--------------- END ACTUAL COMPLETE JOB LOG (UNMODIFIED) ---------------'
          essential "----- END COMPLETE JOB LOG: job=$jid -----"
        else emit 'Complete job-log fallback failed.'; ERRORS=$((ERRORS+1)); fi
      elif [[ "$conclusion" == skipped ]]; then emit 'Job skipped; no job log expected.'
      else emit "No step summaries for non-completed job ($status); job log may not yet be available."; ERRORS=$((ERRORS+1)); fi
      continue
    fi
    local unfinished
    unfinished="$(jq '[.steps[]?|select(.status!="completed")]|length' <<< "$job")"
    if (( unfinished > 0 )); then emit "Not-yet-completed steps excluded: $unfinished (collector step/future/in-progress)."; SKIPPED=$((SKIPPED+unfinished)); fi
    while IFS= read -r step; do
      local sn sname sstatus sconclusion sstarted scompleted
      sn="$(jq -r '.number // empty' <<< "$step")"; sname="$(jq -r '.name // "(unnamed step)"' <<< "$step")"
      sstatus="$(jq -r '.status // "unknown"' <<< "$step")"; sconclusion="$(jq -r '.conclusion // "null"' <<< "$step")"
      sstarted="$(jq -r '.started_at // "unknown"' <<< "$step")"; scompleted="$(jq -r '.completed_at // "unknown"' <<< "$step")"
      emit ''; emit "STEP $sn: $sname"; emit "Number=$sn Status=$sstatus Conclusion=$sconclusion Step started=$(TZ=Asia/Kolkata date -d "$sstarted" "+%Y-%m-%d %H:%M:%S IST" 2>/dev/null || printf "%s" "$sstarted") Step completed=$(TZ=Asia/Kolkata date -d "$scompleted" "+%Y-%m-%d %H:%M:%S IST" 2>/dev/null || printf "%s" "$scompleted")"
      essential "  STEP $sn: $sname | status=$sstatus | conclusion=$sconclusion"
      essential "  Step started: $(TZ=Asia/Kolkata date -d "$sstarted" "+%Y-%m-%d %H:%M:%S IST" 2>/dev/null || printf "%s" "$sstarted")"
      essential "  Step completed: $(TZ=Asia/Kolkata date -d "$scompleted" "+%Y-%m-%d %H:%M:%S IST" 2>/dev/null || printf "%s" "$scompleted")"
      if [[ "$sconclusion" == skipped ]]; then emit 'Skipped step; no log expected.'; essential '  Step log skipped.'; SKIPPED=$((SKIPPED+1)); continue; fi
      [[ "$sn" =~ ^[0-9]+$ ]] || { emit 'ERROR: invalid step number'; FAILED=$((FAILED+1)); continue; }
      download_step "$jid" "$sn" "$sname" || true
    done < <(jq -c '(.steps//[])|map(select(.status=="completed"))|sort_by(.number)[]' <<< "$job")
  done < <(jq -c '.jobs[]' "$ordered" | while IFS= read -r j; do f="$WORK/job-object-$RANDOM.json"; printf '%s\n' "$j" > "$f"; printf '%s\n' "$f"; done)
}

release_lookup() {
  local tag="$1" encoded="$WORK/tag-$RANDOM.txt" response="$WORK/release-$RANDOM.json"
  jq -rn --arg t "$tag" '$t|@uri' > "$encoded"
  local escaped; escaped="$(cat "$encoded")"
  curl_call "Look up release tag $tag" GET "$API/repos/$OWNER/$REPO/releases/tags/$escaped" "$response" api
  LOOKUP_STATUS="$STATUS"; LOOKUP_RC="$CURL_RC"; LOOKUP_BODY="$response"
}

select_release() {
  local selected="$RUN_ID" fallback=1 id body="$WORK/release-request.json" response="$WORK/release-response.json"
  FALLBACK_USED=0
  FALLBACK_NOTICE="The requested release tag $TAG was unavailable; this report is being published to run-ID release tag $RUN_ID."
  if [[ -n "$TAG" ]]; then
    release_lookup "$TAG"
    if [[ "$LOOKUP_STATUS" == 200 ]] && jq -e '.id and .upload_url' "$LOOKUP_BODY" >/dev/null; then
      selected="$TAG"; fallback=0; cp "$LOOKUP_BODY" "$WORK/selected-release.json"; body_to_report 'REQUESTED RELEASE RESPONSE' "$LOOKUP_BODY"
    elif [[ "$LOOKUP_STATUS" == 404 && "$LOOKUP_RC" == 0 ]]; then
      body_to_report 'REQUESTED RELEASE NOT FOUND' "$LOOKUP_BODY"; emit "Requested tag $TAG is unavailable; using run-ID release tag $RUN_ID."; FALLBACK_USED=1
    else body_to_report 'REQUESTED RELEASE LOOKUP ERROR' "$LOOKUP_BODY"; ERRORS=$((ERRORS+1)); return 1; fi
  fi
  if (( fallback )); then
    release_lookup "$RUN_ID"
    if [[ "$LOOKUP_STATUS" == 200 ]] && jq -e '.id and .upload_url' "$LOOKUP_BODY" >/dev/null; then
      cp "$LOOKUP_BODY" "$WORK/selected-release.json"; id="$(jq -r '.id' "$LOOKUP_BODY")"; body_to_report 'RUN-ID RELEASE RESPONSE' "$LOOKUP_BODY"
      if (( FALLBACK_USED )); then
        release_notes="$(jq -r '.body // ""' "$LOOKUP_BODY")"
        if [[ "$release_notes" != *"$FALLBACK_NOTICE"* ]]; then
          release_notes="$release_notes

### Release tag fallback

$FALLBACK_NOTICE

Requested tag: $TAG
Fallback release tag: $RUN_ID"
        fi
        jq -n --arg body "$release_notes" '{body:$body,make_latest:"true"}' > "$body"
      else
        jq -n '{make_latest:"true"}' > "$body"
      fi
      curl_call 'Update run-ID release metadata' PATCH "$API/repos/$OWNER/$REPO/releases/$id" "$response" api "$body" application/json
      if [[ "$STATUS" == 200 ]]; then cp "$response" "$WORK/selected-release.json"; body_to_report 'SET LATEST RELEASE RESPONSE' "$response"; else body_to_report 'SET LATEST RELEASE ERROR' "$response"; ERRORS=$((ERRORS+1)); fi
    elif [[ "$LOOKUP_STATUS" == 404 && "$LOOKUP_RC" == 0 ]]; then
      body_to_report 'RUN-ID RELEASE NOT FOUND' "$LOOKUP_BODY"
      release_notes="Workflow-wide diagnostic logs. Repository: $REPO_FULL; run: $RUN_ID; attempt: $ATTEMPT; workflow: ${GITHUB_WORKFLOW:-unknown}; commit: ${GITHUB_SHA:-unknown}"
      if (( FALLBACK_USED )); then release_notes="$release_notes

### Release tag fallback

$FALLBACK_NOTICE

Requested tag: $TAG
Fallback release tag: $RUN_ID"; fi
      jq -n --arg tag "$RUN_ID" --arg name "Workflow logs — run $RUN_ID (attempt $ATTEMPT)" --arg body "$release_notes" --arg target "${GITHUB_SHA:-main}" '{tag_name:$tag,target_commitish:$target,name:$name,body:$body,draft:false,prerelease:false,make_latest:"true"}' > "$body"
      curl_call "Create fallback release $RUN_ID at workflow commit" POST "$API/repos/$OWNER/$REPO/releases" "$response" api "$body" application/json
      if [[ "$STATUS" == 201 ]] && jq -e '.id and .upload_url' "$response" >/dev/null; then
        cp "$response" "$WORK/selected-release.json"; body_to_report 'CREATE RELEASE RESPONSE' "$response"
      elif [[ "$STATUS" == 403 || "$STATUS" == 404 ]]; then
        body_to_report 'CREATE RELEASE AT WORKFLOW COMMIT FAILED; RETRYING DEFAULT BRANCH' "$response"
        emit 'Retrying release creation without target_commitish so GitHub uses the repository default branch.'
        release_notes="Workflow-wide diagnostic logs. Repository: $REPO_FULL; run: $RUN_ID; attempt: $ATTEMPT; workflow: ${GITHUB_WORKFLOW:-unknown}; commit: ${GITHUB_SHA:-unknown}. Release tag target defaults to the repository default branch."
        if (( FALLBACK_USED )); then release_notes="$release_notes

### Release tag fallback

$FALLBACK_NOTICE

Requested tag: $TAG
Fallback release tag: $RUN_ID"; fi
        jq -n --arg tag "$RUN_ID" --arg name "Workflow logs — run $RUN_ID (attempt $ATTEMPT)" --arg body "$release_notes" '{tag_name:$tag,name:$name,body:$body,draft:false,prerelease:false,make_latest:"true"}' > "$body"
        curl_call "Create fallback release $RUN_ID on default branch" POST "$API/repos/$OWNER/$REPO/releases" "$response" api "$body" application/json
        if [[ "$STATUS" == 201 ]] && jq -e '.id and .upload_url' "$response" >/dev/null; then
          cp "$response" "$WORK/selected-release.json"; body_to_report 'CREATE RELEASE DEFAULT-BRANCH FALLBACK RESPONSE' "$response"
        else body_to_report 'CREATE RELEASE FALLBACK ERROR' "$response"; ERRORS=$((ERRORS+1)); return 1; fi
      else body_to_report 'CREATE RELEASE ERROR' "$response"; ERRORS=$((ERRORS+1)); return 1; fi
    else body_to_report 'RUN-ID RELEASE LOOKUP ERROR' "$LOOKUP_BODY"; ERRORS=$((ERRORS+1)); return 1; fi
  fi
  SELECTED_TAG="$selected"; RELEASE_ID="$(jq -r '.id' "$WORK/selected-release.json")"
  UPLOAD_URL="$(jq -r '.upload_url' "$WORK/selected-release.json" | sed 's/{?name,label}$//')"
  RELEASE_HTML="$(jq -r '.html_url // ""' "$WORK/selected-release.json")"
  emit "Selected release: tag=$SELECTED_TAG id=$RELEASE_ID url=$RELEASE_HTML"
}

publish_report() {
  local stamp short_sha base file suffix asset existing page assets="$WORK/assets.json"
  local upload_body="$WORK/upload.json" verify="$WORK/verify.json" size actual_size
  stamp="$(TZ=Asia/Kolkata date '+%Y%m%d-%H%M%S')"
  short_sha="${GITHUB_SHA:-unknown}"; short_sha="${short_sha:0:7}"
  base="${OWNER}_${REPO}_${RUN_ID}_${stamp}_${short_sha}"
  page=1; existing='[]'
  while :; do
    curl_call "List release assets page $page" GET "$API/repos/$OWNER/$REPO/releases/$RELEASE_ID/assets?per_page=100&page=$page" "$assets" api
    [[ "$STATUS" == 200 && "$CURL_RC" == 0 ]] || { body_to_report 'LIST ASSETS ERROR' "$assets"; ERRORS=$((ERRORS+1)); return 1; }
    existing="$(jq -s '.[0] + .[1]' <(printf '%s' "$existing") "$assets")"
    (( $(jq 'length' "$assets") < 100 )) && break
    page=$((page+1))
  done
  body_to_report 'CURRENT RELEASE ASSETS' "$assets"
  for file in "$VERBOSE_REPORT" "$ESSENTIAL_REPORT"; do
    local kind encoded endpoint snapshot
    if [[ "$file" == "$VERBOSE_REPORT" ]]; then kind=verbose; else kind=essential; fi
    # Freeze each report before measuring/uploading it. Console diagnostics must
    # never mutate the bytes being verified.
    snapshot="$WORK/upload-${kind}.log"
    cp "$file" "$snapshot"
    suffix=0; asset="${base}-${kind}.log"
    while jq -e --arg n "$asset" 'any(.[]; .name==$n)' <<< "$existing" >/dev/null; do suffix=$((suffix+1)); asset="${base}-${kind}-${suffix}.log"; done
    size="$(wc -c < "$snapshot" | tr -d ' ')"
    emit "Uploading $kind report: $asset ($size bytes)"
    encoded="$(jq -rn --arg n "$asset" '$n|@uri')"; endpoint="$UPLOAD_URL?name=$encoded"
    curl_call "Upload $kind report $asset" POST "$endpoint" "$upload_body" upload "$snapshot" 'text/plain; charset=utf-8'
    body_to_report "$kind REPORT UPLOAD RESPONSE" "$upload_body"
    [[ "$STATUS" == 201 && "$CURL_RC" == 0 ]] || { ERRORS=$((ERRORS+1)); return 1; }
    curl_call "Verify uploaded $kind report" GET "$API/repos/$OWNER/$REPO/releases/$RELEASE_ID" "$verify" api
    [[ "$STATUS" == 200 ]] || { body_to_report "$kind REPORT VERIFICATION ERROR" "$verify"; ERRORS=$((ERRORS+1)); return 1; }
    actual_size="$(jq -r --arg n "$asset" '.assets[]?|select(.name==$n)|.size' "$verify" | head -n1)"
    if [[ "$actual_size" != "$size" ]]; then emit "ERROR: $kind report size mismatch; expected=$size actual=${actual_size:-missing}"; ERRORS=$((ERRORS+1)); return 1; fi
    emit "VERIFIED: $asset ($actual_size bytes)"
    existing="$(jq -s '.[0] + [.[1].assets[]?]' <(printf '%s' "$existing") "$verify")"
  done
}

record_release_destination() {
  local result="$1" selected="${SELECTED_TAG:-}" release_id="${RELEASE_ID:-}" release_url="${RELEASE_HTML:-}" reason
  if [[ "$result" == selected ]]; then
    if (( FALLBACK_USED )); then
      reason="Requested tag $TAG was unavailable; selected the run-ID fallback."
    elif [[ -n "$TAG" ]]; then
      reason="Requested release tag was found and selected."
    else
      reason="No release tag was supplied; selected the workflow run-ID release."
    fi
    {
      printf 'RELEASE DESTINATION\n'
      printf 'Selected release tag: %s\n' "$selected"
      printf 'Release ID: %s\n' "$release_id"
      printf 'Release URL: %s\n' "${release_url:-unavailable}"
      printf 'Selection: %s\n\n' "$reason"
    } > "$WORK/release-destination.txt"
  else
    {
      printf 'RELEASE DESTINATION\n'
      printf 'Selected release: NONE\n'
      printf 'Reason: release selection failed; no report upload destination was selected.\n\n'
    } > "$WORK/release-destination.txt"
  fi
  # Prepend after collection and release selection, so both reports state the
  # actual destination before their job details and before being uploaded.
  for report_file in "$VERBOSE_REPORT" "$ESSENTIAL_REPORT"; do
    local combined="$WORK/prepend-$(basename "$report_file")"
    cat "$WORK/release-destination.txt" "$report_file" > "$combined"
    cat "$combined" > "$report_file"
  done
}

emit '================================================================'
emit 'GITHUB ACTIONS WORKFLOW-WIDE LOG COLLECTOR'
emit 'REPORT GUIDE'
emit '  1. Run metadata and automatic collector identity detection'
emit '  2. Workflow-job discovery (complete paginated API response)'
emit '  3. Numbered index of every job, including this collector'
emit '  4. Detailed job sections; completed step logs are nested under each job'
emit '  5. Collection summary and release publication'
emit '================================================================'
emit "Version: $VERSION"
emit "Log collection started: $(TZ=Asia/Kolkata date '+%Y-%m-%d %H:%M:%S IST')"
emit "Repository: $REPO_FULL"
emit "Workflow: ${GITHUB_WORKFLOW:-unknown}"
emit "Run ID: $RUN_ID | Attempt: $ATTEMPT"
emit "Commit: ${GITHUB_SHA:-unknown} | Ref: ${GITHUB_REF:-unknown} | Event: ${GITHUB_EVENT_NAME:-unknown}"
emit "Runner: ${RUNNER_NAME:-unknown} | OS: ${RUNNER_OS:-unknown} | Arch: ${RUNNER_ARCH:-unknown}"
emit "Collector job identity: automatic detection from unique runner metadata, with a single-active-job fallback"
emit "Requested release tag: ${TAG:-<none; run ID fallback>}"
emit "API: $API | Version: $API_VERSION"
emit "Verbose report: $VERBOSE_REPORT"; emit "Essential report: $ESSENTIAL_REPORT"
emit 'curl diagnostics: complete API GET traces and full curl verbose output for downloads and mutations; response headers and transfer metadata are captured.'
emit 'Verbose report includes complete collector diagnostics, HTTP traces, response headers/bodies, and unmodified downloaded job logs. Essential report contains run/job/step metadata, unmodified downloaded logs, and collection summary.'; emit 'No script-level redaction, masking, censorship, or content filtering is applied to captured diagnostics or downloaded log bodies.'

if fetch_jobs; then
  if ! process_jobs; then emit 'ERROR: Unexpected job-processing failure; continuing to publish partial report.'; ERRORS=$((ERRORS+1)); fi
else emit 'WARNING: Job discovery failed; continuing to publish diagnostics collected so far.'; fi

emit ''; emit '================ COLLECTION SUMMARY ================'
emit "Jobs discovered: $JOBS (collector included)"; emit "Job numbering: 1 through $JOBS (start-time order; no job removed from the total)"; emit "Collector job: $COLLECTOR_JOB_ID (job $COLLECTOR_JOB_INDEX of $JOBS)"; emit "Collector job log: deferred; this script does not retrieve its own log while running"; emit "Step log attempts: $ATTEMPTS"; emit "Step logs retrieved: $SUCCEEDED"; emit "Step log failures: $FAILED"; emit "Other jobs not completed yet: $INCOMPLETE_JOBS"; emit "Steps excluded (not completed/skipped): $SKIPPED"; emit "Whole-job fallbacks: $FALLBACKS"; emit "Step-log bytes: $BYTES"; emit "Other errors: $ERRORS"
emit "Log collection finished: $(TZ=Asia/Kolkata date '+%Y-%m-%d %H:%M:%S IST')"
{
  printf '\nCOLLECTION SUMMARY\n'
  printf 'Jobs discovered: %s (collector included)\nJob numbering: 1 through %s (start-time order; no job removed from the total)\nCollector job: %s (job %s of %s)\nCollector job log: deferred; this script does not retrieve its own log while running\nStep-log attempts: %s\nStep logs retrieved: %s\nStep log failures: %s\nOther jobs not completed yet: %s\nSteps skipped/excluded: %s\nWhole-job fallbacks: %s\nStep-log bytes: %s\nOther errors: %s\n' "$JOBS" "$JOBS" "$COLLECTOR_JOB_ID" "$COLLECTOR_JOB_INDEX" "$JOBS" "$ATTEMPTS" "$SUCCEEDED" "$FAILED" "$INCOMPLETE_JOBS" "$SKIPPED" "$FALLBACKS" "$BYTES" "$ERRORS"
  printf 'Log collection finished: %s\n' "$(TZ=Asia/Kolkata date '+%Y-%m-%d %H:%M:%S IST')"
} >> "$ESSENTIAL_REPORT"

if (( SELF_ID_ERROR )); then
  record_release_destination failed
  emit 'FATAL: refusing to publish reports because the collector job could not be identified safely.'
elif select_release; then
  record_release_destination selected
  publish_report || true
else
  record_release_destination failed
  emit 'ERROR: release selection failed; report remains available locally.'
fi

emit ''; emit '================ FINAL RESULT ================'
emit "Verbose report: $VERBOSE_REPORT"; emit "Essential report: $ESSENTIAL_REPORT"; emit "Jobs: $JOBS | Retrieved step logs: $SUCCEEDED/$ATTEMPTS | Failed step logs: $FAILED | Other errors: $ERRORS"
[[ -z "${RELEASE_HTML:-}" ]] || emit "Release: $RELEASE_HTML"
if (( ERRORS > 0 || FAILED > 0 )); then emit 'COLLECTOR RESULT: PARTIAL/FAILED'; exit 1; fi
emit 'COLLECTOR RESULT: SUCCESS'; exit 0
\n\t'
API_VERSION="${GITHUB_API_VERSION:-2026-03-10}"
API="${GITHUB_API_URL:-https://api.github.com}"
RETRIES="${LOG_COLLECTOR_CURL_RETRIES:-3}"
RETRY_DELAY="${LOG_COLLECTOR_CURL_RETRY_DELAY:-2}"
STEP_RETRIES="${LOG_COLLECTOR_STEP_RETRIES:-3}"
STEP_DELAY="${LOG_COLLECTOR_STEP_RETRY_DELAY:-3}"
TAG=""; OUTPUT=""; TAG_SET=0

usage() {
  cat <<USAGE
GitHub Actions Workflow Log Collector v$VERSION
  $0 [OPTIONS] [TAG]
  $0 --tag TAG
  $0 -TAG

RELEASE TAG
  --tag TAG, -t TAG   Publish both reports to the specified existing GitHub
                      Release. If the tag does not exist, publish to a
                      release tagged with GITHUB_RUN_ID and record the
                      requested-tag fallback in the release notes.
  -TAG                Shorthand for --tag TAG. Example: -app-v1.2.0
  No tag               Use the GITHUB_RUN_ID release.

OTHER OPTIONS
  --output FILE, -o FILE
                      Also write the verbose report to FILE. The essential
                      report remains in the collector's temporary directory.
  --help, -h           Display this help and exit.

REQUIRED ENVIRONMENT
  GITHUB_REPOSITORY    Repository in owner/name form.
  GITHUB_RUN_ID        GitHub Actions workflow run ID.
  GH_TOKEN or
  GITHUB_TOKEN         Token with Actions: read and Contents: write access.

OPTIONAL ENVIRONMENT
  GITHUB_RUN_ATTEMPT   Run attempt number (defaults to 1).
  GITHUB_WORKFLOW      Workflow name included in report metadata.
  GITHUB_SHA           Commit SHA included in report metadata and release.
  GITHUB_REF           Git ref included in report metadata.
  GITHUB_EVENT_NAME    Trigger event included in report metadata.
  GITHUB_API_URL       GitHub API base URL (defaults to https://api.github.com).
  GITHUB_API_VERSION   REST API version (defaults to 2026-03-10).
  LOG_COLLECTOR_CURL_RETRIES
                       curl GET retry count (defaults to 3).
  LOG_COLLECTOR_CURL_RETRY_DELAY
                       Delay between curl retries in seconds (defaults to 2).
  LOG_COLLECTOR_STEP_RETRIES
                       Step-log download attempts (defaults to 3).
  LOG_COLLECTOR_STEP_RETRY_DELAY
                       Delay between step-log attempts in seconds (defaults to 3).

REPORTS
  Verbose report       Collector output, complete HTTP diagnostics, response
                       headers/bodies, and downloaded workflow logs.
  Essential report     Run/job/step metadata, downloaded workflow logs, and
                       the collection summary.
  Both reports are uploaded as assets to the selected GitHub Release.
  All timestamps are displayed in India Standard Time (IST).

BEHAVIOR
  Every job returned for this workflow-run attempt is listed and numbered,
  including the active collector job. This script does not attempt to retrieve
  its own log while running; the complete final log is available after the job
  finishes. Other jobs' completed step logs are retrieved in step-number order.
  The collector identifies itself from the active job and runner metadata; it
  does not assume that it is the last job. Downloaded log bodies are copied
  without modification. No script-level redaction, masking, or censorship is
  applied to captured HTTP diagnostics or downloaded log bodies.

EXAMPLES
  $0
  $0 --tag app-a1b2c3d
  $0 -app-a1b2c3d
  $0 --output ./workflow-logs.log --tag app-a1b2c3d

EXIT STATUS
  0  Collection and publication completed without reported log errors.
  1  Collection was partial/failed or publication reported an error.
  2  Invalid arguments, missing required environment, or missing dependency.
USAGE
}
while (($#)); do
  case "$1" in
    --tag|-t)
      [[ $# -ge 2 && -n "$2" ]] || { echo 'ERROR: --tag requires a non-empty value.' >&2; exit 2; }
      (( TAG_SET == 0 )) || { echo 'ERROR: specify the release tag only once.' >&2; exit 2; }
      TAG="$2"; TAG_SET=1; shift 2 ;;
    --output|-o)
      [[ $# -ge 2 && -n "$2" ]] || { echo 'ERROR: --output requires a non-empty path.' >&2; exit 2; }
      OUTPUT="$2"; shift 2 ;;
    --help|-h) usage; exit 0 ;;
    --*) echo "ERROR: unknown option: $1" >&2; usage >&2; exit 2 ;;
    -?*)
      (( TAG_SET == 0 )) || { echo 'ERROR: specify the release tag only once.' >&2; exit 2; }
      TAG="$(printf '%s' "$1" | cut -c2-)"
      [[ -n "$TAG" ]] || { echo 'ERROR: shorthand tag cannot be empty.' >&2; exit 2; }
      TAG_SET=1; shift ;;
    *)
      (( TAG_SET == 0 )) || { echo 'ERROR: specify the release tag only once.' >&2; exit 2; }
      TAG="$1"; TAG_SET=1; shift ;;
  esac
done

REPO_FULL="${GITHUB_REPOSITORY:-}"
RUN_ID="${GITHUB_RUN_ID:-}"
ATTEMPT="${GITHUB_RUN_ATTEMPT:-1}"
TOKEN="${GH_TOKEN:-${GITHUB_TOKEN:-}}"
[[ -n "$REPO_FULL" && -n "$RUN_ID" && -n "$TOKEN" ]] || {
  echo 'ERROR: GITHUB_REPOSITORY, GITHUB_RUN_ID, and GH_TOKEN/GITHUB_TOKEN are required.' >&2; exit 2;
}
command -v curl >/dev/null || { echo 'ERROR: curl is required' >&2; exit 2; }
command -v jq >/dev/null || { echo 'ERROR: jq is required' >&2; exit 2; }
OWNER="${REPO_FULL%%/*}"; REPO="${REPO_FULL#*/}"
[[ -n "$OWNER" && -n "$REPO" && "$OWNER" != "$REPO" ]] || { echo "Invalid GITHUB_REPOSITORY: $REPO_FULL" >&2; exit 2; }

TMP_ROOT="${RUNNER_TEMP:-${TMPDIR:-/tmp}}"
WORK="$(mktemp -d "$TMP_ROOT/log-collector-${RUN_ID}-${ATTEMPT}.XXXXXX")"
VERBOSE_REPORT="${OUTPUT:-$WORK/workflow-logs-${RUN_ID}-attempt-${ATTEMPT}-verbose.log}"
ESSENTIAL_REPORT="$WORK/workflow-logs-${RUN_ID}-attempt-${ATTEMPT}-essential.log"
REPORT="$VERBOSE_REPORT"
mkdir -p "$(dirname "$REPORT")"; : > "$VERBOSE_REPORT"; : > "$ESSENTIAL_REPORT"
JOBS_ARRAY="$WORK/jobs-array.json"; JOBS_JSON="$WORK/jobs.json"; printf '[]\n' > "$JOBS_ARRAY"
ERRORS=0; JOBS=0; ATTEMPTS=0; SUCCEEDED=0; FAILED=0; SKIPPED=0; BYTES=0; FALLBACKS=0; INCOMPLETE_JOBS=0; SELF_ID_ERROR=0; COLLECTOR_JOB_ID=""; COLLECTOR_JOB_INDEX=0
# Verbose captures the complete collector console stream and HTTP diagnostics.
# Essential receives only run/job/step metadata, unmodified downloaded logs,
# and the final collection summary.
log_stream() { tee -a "$VERBOSE_REPORT"; }
emit() { printf '%s\n' "$*" | tee -a "$VERBOSE_REPORT"; }
essential() { printf '%s\n' "$*" >> "$ESSENTIAL_REPORT"; }
body_to_report() {
  local title="$1" file="$2"; emit "----- $title -----"
  if [[ -s "$file" ]]; then cat "$file" | log_stream; printf '\n' | log_stream >/dev/null; else emit '[empty body]'; fi
  emit "----- END $title -----"
}
# Seed the essential report with identifying metadata. Step bodies are appended
# byte-for-byte later; only surrounding labels and metadata are added.
{
  printf 'WORKFLOW LOG COLLECTION\n'
  printf 'Repository: %s\n' "$REPO_FULL"
  printf 'Workflow/run name: %s\n' "${GITHUB_WORKFLOW:-unknown}"
  printf 'Run ID: %s\nAttempt: %s\n' "$RUN_ID" "$ATTEMPT"
  printf 'Commit: %s\nRef: %s\nEvent: %s\n' "${GITHUB_SHA:-unknown}" "${GITHUB_REF:-unknown}" "${GITHUB_EVENT_NAME:-unknown}"
  printf 'Log collection started: %s\n\n' "$(TZ=Asia/Kolkata date '+%Y-%m-%d %H:%M:%S IST')"
} >> "$ESSENTIAL_REPORT"

# HTTP diagnostics are emitted verbatim to verbose only. Downloaded step-log bodies are never transformed.

# curl_call LABEL METHOD URL BODY_FILE AUTH(api|upload|none) [REQUEST_FILE] [CONTENT_TYPE] [FOLLOW(0|1)]
# Globals: STATUS CURL_RC HEADERS BODY VERBOSE REDIRECTS TRANSFER_BYTES ELAPSED.
curl_call() {
  local label="$1" method="$2" url="$3" out="$4" auth="$5" req="${6:-}" ctype="${7:-}" follow="${8:-0}"
  local headers="$WORK/headers.$$.${RANDOM}" verbose="$WORK/verbose.$$.${RANDOM}" trace="$WORK/trace.$$.${RANDOM}" meta rc
  local -a args
  : > "$headers"; : > "$verbose"; : > "$trace"; : > "$out"
  args=(--silent --show-error --trace-time --connect-timeout 30 --max-time 600 --max-redirs 10
        --request "$method" --dump-header "$headers" --output "$out"
        --write-out $'\n__META__%{http_code}\t%{num_redirects}\t%{size_download}\t%{time_total}\n')
  [[ "$method" != GET ]] || args+=(--retry "$RETRIES" --retry-delay "$RETRY_DELAY" --retry-connrefused)
  [[ "$follow" != 1 ]] || args+=(--location)
  if [[ "$auth" == api || "$auth" == upload ]]; then
    args+=(--header "Authorization: Bearer $TOKEN" --header 'Accept: application/vnd.github+json' --header "X-GitHub-Api-Version: $API_VERSION")
  else args+=(--header 'Accept: */*'); fi
  [[ -z "$ctype" ]] || args+=(--header "Content-Type: $ctype")
  [[ -z "$req" ]] || args+=(--data-binary "@$req")
  # Record complete API request/response traces and full curl diagnostics for
  # downloads and mutations. Temporary download URLs are displayed in full.
  if [[ "$method" == GET && "$auth" == api ]]; then args+=(--trace-ascii "$trace" --trace-time --trace-ids)
  else args+=(--verbose); fi

  emit ''; emit "========== HTTP: $label =========="; emit "$method $url"
  emit 'curl: full --trace-ascii for API GETs; --verbose for downloads and mutations; --connect-timeout 30, --max-time 600, --max-redirs 10'
  [[ "$method" != GET ]] || emit "GET retry policy: $RETRIES retries; delay ${RETRY_DELAY}s; retry connection refused"
  if [[ "$auth" == api || "$auth" == upload ]]; then emit "Authorization: Bearer $TOKEN"; emit 'Accept: application/vnd.github+json'; emit "X-GitHub-Api-Version: $API_VERSION"; else emit 'Authorization: not sent to download host'; fi
  [[ -z "$ctype" ]] || emit "Content-Type: $ctype"
  if [[ -n "$req" ]]; then
    req_bytes="$(wc -c < "$req" | tr -d ' ')"
    emit "Request body: $req (${req_bytes} bytes)"
    [[ "$ctype" != application/json ]] || body_to_report 'JSON REQUEST BODY' "$req"
  fi

  set +e; meta="$(curl "${args[@]}" "$url" 2>"$verbose")"; rc=$?; set -e
  STATUS="$(printf '%s' "$meta" | sed -n 's/.*__META__\([0-9][0-9][0-9]\).*/\1/p' | tail -n1)"; STATUS="${STATUS:-000}"
  REDIRECTS="$(printf '%s' "$meta" | awk -F '\t' '/__META__/ {print $2}' | tail -n1)"; REDIRECTS="${REDIRECTS:-0}"
  TRANSFER_BYTES="$(printf '%s' "$meta" | awk -F '\t' '/__META__/ {print $3}' | tail -n1)"; TRANSFER_BYTES="${TRANSFER_BYTES:-0}"
  ELAPSED="$(printf '%s' "$meta" | awk -F '\t' '/__META__/ {print $4}' | tail -n1)"; ELAPSED="${ELAPSED:-unknown}"
  CURL_RC="$rc"; HEADERS="$headers"
  emit "curl exit=$CURL_RC HTTP=$STATUS redirects=$REDIRECTS bytes=$TRANSFER_BYTES seconds=$ELAPSED"
  if [[ -s "$trace" ]]; then
    emit '--- full curl protocol trace (complete, unmodified) ---'
    cat "$trace" | log_stream
    emit '--- end full curl protocol trace ---'
  else
    emit '--- curl verbose diagnostics (complete, unmodified) ---'
    cat "$verbose" | log_stream
  fi
  emit '--- response headers (complete, unmodified) ---'
  [[ ! -s "$headers" ]] || cat "$headers" | log_stream
  (( rc == 0 )) || { emit "WARNING: curl transport exit code $rc"; ERRORS=$((ERRORS+1)); }
}

location_from_headers() {
  awk 'tolower($1)=="location:" {$1=""; sub(/^[[:space:]]+/,""); sub(/\r$/,""); v=$0} END {if(v!="") print v}' "$1"
}

# GitHub's step/job log endpoints return 302. Fetch the Location separately so
# the API bearer token is never forwarded to the temporary blob-download host.
download_redirected_log() {
  local label="$1" endpoint="$2" dest="$3" api_body="$WORK/api-redirect-$RANDOM.body" loc
  curl_call "$label: request redirect" GET "$endpoint" "$api_body" api
  if [[ "$STATUS" == 200 ]]; then cp "$api_body" "$dest"; return 0; fi
  if [[ "$STATUS" != 302 ]]; then body_to_report "$label API ERROR BODY" "$api_body"; return 1; fi
  loc="$(location_from_headers "$HEADERS")"
  if [[ -z "$loc" ]]; then emit "ERROR: $label returned 302 without Location"; return 1; fi
  curl_call "$label: fetch temporary log URL" GET "$loc" "$dest" none '' '' 1
  [[ "$STATUS" == 200 && "$CURL_RC" == 0 ]] || { body_to_report "$label DOWNLOAD ERROR BODY" "$dest"; return 1; }
  return 0
}

download_step() {
  local jid="$1" number="$2" name="$3" dest url attempt bytes
  dest="$WORK/step-${jid}-${number}.log"
  url="$API/repos/$OWNER/$REPO/actions/jobs/$jid/steps/$number/logs"
  ATTEMPTS=$((ATTEMPTS+1))
  emit ''; emit "---------------- STEP $number: $name ----------------"
  for ((attempt=1; attempt<=STEP_RETRIES; attempt++)); do
    emit "Step-log attempt $attempt/$STEP_RETRIES"
    if download_redirected_log "Step log job=$jid step=$number" "$url" "$dest"; then break; fi
    if (( attempt < STEP_RETRIES )); then emit "Retrying in ${STEP_DELAY}s"; sleep "$STEP_DELAY"; fi
  done
  if [[ ! -s "$dest" ]] || grep -Eiq '<Error>|BlobNotFound|<Code>[^<]*(NotFound|Forbidden)' "$dest" 2>/dev/null; then
    emit "STEP LOG FAILED: job=$jid step=$number"; body_to_report 'FAILED STEP RESPONSE BODY' "$dest"; FAILED=$((FAILED+1)); return 1
  fi
  bytes="$(wc -c < "$dest" | tr -d ' ')"; BYTES=$((BYTES+bytes)); SUCCEEDED=$((SUCCEEDED+1))
  emit "Step log retrieved: $bytes bytes"; emit '========== BEGIN ACTUAL STEP LOG BODY (UNMODIFIED) =========='
  essential "----- BEGIN STEP LOG: job=$jid step=$number name=$name -----"
  cat "$dest" | tee -a "$VERBOSE_REPORT"
  cat "$dest" >> "$ESSENTIAL_REPORT"; printf '\n' >> "$ESSENTIAL_REPORT"
  printf '\n' | log_stream >/dev/null
  emit '========== END ACTUAL STEP LOG BODY (UNMODIFIED) =========='
  essential "----- END STEP LOG: job=$jid step=$number -----"
}

fetch_jobs() {
  local page=1 file count next
  emit ''; emit '========== DISCOVER WORKFLOW JOBS =========='
  emit "Repository=$REPO_FULL run=$RUN_ID attempt=$ATTEMPT"
  while :; do
    file="$WORK/jobs-page-$page.json"
    curl_call "List jobs for run attempt page $page" GET "$API/repos/$OWNER/$REPO/actions/runs/$RUN_ID/attempts/$ATTEMPT/jobs?per_page=100&page=$page" "$file" api
    if [[ "$STATUS" != 200 || "$CURL_RC" != 0 ]] || ! jq -e '.jobs|type=="array"' "$file" >/dev/null 2>&1; then
      emit "ERROR: jobs API failed on page $page"; body_to_report 'JOBS API ERROR BODY' "$file"; ERRORS=$((ERRORS+1)); return 1
    fi
    body_to_report "RAW JOBS API PAGE $page" "$file"
    next="$WORK/jobs-array-next.json"; jq -s '.[0] + .[1].jobs' "$JOBS_ARRAY" "$file" > "$next"; mv "$next" "$JOBS_ARRAY"
    count="$(jq '.jobs|length' "$file")"; emit "Jobs on page $page: $count"
    (( count < 100 )) && break
    page=$((page+1))
  done
  # Retain every job in the report. The collector's own live log cannot
  # be retrieved while this script is still executing.
  jq -n --slurpfile jobs "$JOBS_ARRAY" '{jobs:$jobs[0]}' > "$JOBS_JSON"
  JOBS="$(jq '.jobs|length' "$JOBS_JSON")"
  local active_count runner_count
  active_count="$(jq '[.jobs[] | select(.status=="in_progress")] | length' "$JOBS_JSON")"
  runner_count=0
  if [[ -n "${RUNNER_NAME:-}" ]]; then
    runner_count="$(jq --arg runner "$RUNNER_NAME" '[.jobs[] | select(.runner_name==$runner)] | length' "$JOBS_JSON")"
  fi

  # Prefer the unique runner assigned to this executing job. If runner
  # metadata is not uniquely available, fall back to a single in-progress
  # job. Never infer identity from job order or assume the collector is last.
  if [[ "$runner_count" == 1 ]]; then
    COLLECTOR_JOB_ID="$(jq -r --arg runner "$RUNNER_NAME" '.jobs[] | select(.runner_name==$runner) | .id' "$JOBS_JSON")"
    emit "Identified collector by unique runner name: $RUNNER_NAME (job $COLLECTOR_JOB_ID)"
  elif [[ "$active_count" == 1 ]]; then
    COLLECTOR_JOB_ID="$(jq -r '.jobs[] | select(.status=="in_progress") | .id' "$JOBS_JSON")"
    emit "Identified the only in-progress job as the collector: $COLLECTOR_JOB_ID"
  else
    emit "ERROR: cannot uniquely identify collector: active jobs=$active_count; jobs matching this runner=$runner_count."
    emit "The collector will not guess based on job order; refusing to omit or misidentify a job."
    SELF_ID_ERROR=1; ERRORS=$((ERRORS+1)); return 1
  fi
  emit "All workflow jobs retained for reporting: $JOBS (collector included)."
}

process_jobs() {
  local objfile job jid name status conclusion started completed n detail url step job_index=0 index=0 marker
  local ordered="$WORK/jobs-ordered.json"
  jq '.jobs |= sort_by([if .started_at then 0 else 1 end, (.started_at // ""), (.id|tostring)])' "$JOBS_JSON" > "$ordered"
  emit ''
  emit '================ JOB INDEX — ALL WORKFLOW JOBS ================'
  emit "Total jobs: $JOBS (collector included)"
  essential ''
  essential 'JOB INDEX — ALL WORKFLOW JOBS'
  essential "Total jobs: $JOBS (collector included)"
  while IFS= read -r job; do
    index=$((index+1))
    jid="$(jq -r '.id' <<< "$job")"
    name="$(jq -r '.name // "(unnamed job)"' <<< "$job")"
    status="$(jq -r '.status // "unknown"' <<< "$job")"
    conclusion="$(jq -r '.conclusion // "null"' <<< "$job")"
    marker=""
    if [[ "$jid" == "$COLLECTOR_JOB_ID" ]]; then marker=" [COLLECTOR — OWN LOG DEFERRED]"; COLLECTOR_JOB_INDEX="$index"; fi
    emit "$(printf '%02d' "$index")/$JOBS  $name | id=$jid | status=$status | conclusion=$conclusion$marker"
    essential "$(printf '%02d' "$index")/$JOBS  $name | id=$jid | status=$status | conclusion=$conclusion$marker"
  done < <(jq -c '.jobs[]' "$ordered")
  emit '================ END JOB INDEX ================'
  essential 'END JOB INDEX'
  while IFS= read -r objfile; do
    job_index=$((job_index+1))
    job="$(cat "$objfile")"; jid="$(jq -r '.id // empty' <<< "$job")"; name="$(jq -r '.name // "(unnamed job)"' <<< "$job")"
    status="$(jq -r '.status // "unknown"' <<< "$job")"; conclusion="$(jq -r '.conclusion // "null"' <<< "$job")"
    started="$(jq -r '.started_at // "unknown"' <<< "$job")"; completed="$(jq -r '.completed_at // "not completed"' <<< "$job")"
    n="$(jq '(.steps // [])|length' <<< "$job")"
    emit ''; emit '################################################################'
    emit "JOB $job_index OF $JOBS — $name"; emit "Job number: $job_index of $JOBS"; emit "Job ID: $jid"; emit "Status: $status"; emit "Conclusion: $conclusion"
    emit "Runner: $(jq -r '.runner_name // "unknown"' <<< "$job") (ID $(jq -r '.runner_id // "unknown"' <<< "$job"))"
    emit "Job started: $(TZ=Asia/Kolkata date -d "$started" "+%Y-%m-%d %H:%M:%S IST" 2>/dev/null || printf "%s" "$started")"; emit "Job completed: $(TZ=Asia/Kolkata date -d "$completed" "+%Y-%m-%d %H:%M:%S IST" 2>/dev/null || printf "%s" "$completed")"; emit "Step summaries: $n"
    essential "JOB $job_index OF $JOBS — $name | id=$jid | status=$status | conclusion=$conclusion"
    essential "Runner: $(jq -r '.runner_name // "unknown"' <<< "$job")"
    essential "Job started: $(TZ=Asia/Kolkata date -d "$started" "+%Y-%m-%d %H:%M:%S IST" 2>/dev/null || printf "%s" "$started")"
    essential "Job completed: $(TZ=Asia/Kolkata date -d "$completed" "+%Y-%m-%d %H:%M:%S IST" 2>/dev/null || printf "%s" "$completed")"
    [[ -n "$jid" ]] || { emit 'ERROR: job ID missing'; ERRORS=$((ERRORS+1)); continue; }
    if [[ "$jid" == "$COLLECTOR_JOB_ID" ]]; then
      emit ''
      emit 'THIS IS THE LOG-COLLECTOR JOB.'
      emit 'It is included in the workflow job count and numbering.'
      emit 'This script does not retrieve its own log while it is running; the complete final log is available only after the collector job finishes.'
      emit 'Other jobs are still processed normally, regardless of this job position.'
      essential '  THIS IS THE LOG-COLLECTOR JOB.'
      essential '  Included in total job count and numbering. This script does not retrieve its own log while running; the complete final log is available after the collector job finishes.'
      continue
    fi
    if [[ "$status" != completed ]]; then
      INCOMPLETE_JOBS=$((INCOMPLETE_JOBS+1))
      if (( n == 0 )); then
        emit "Job is not completed (status=$status); it remains listed and numbered, but no log is available to collect yet."
        essential "  Job not completed (status=$status); listed and numbered, no log retrieved yet."
        continue
      fi
    fi
    if (( n == 0 )); then
      detail="$WORK/job-$jid.json"; url="$API/repos/$OWNER/$REPO/actions/jobs/$jid"
      local detail_try
      for ((detail_try=1; detail_try<=3; detail_try++)); do
        emit "Step metadata fallback lookup for job $jid: attempt $detail_try/3"
        curl_call "Get individual job details $jid" GET "$url" "$detail" api
        if [[ "$STATUS" == 200 && "$CURL_RC" == 0 ]] && jq -e '.steps|type=="array"' "$detail" >/dev/null 2>&1; then
          job="$(cat "$detail")"; n="$(jq '(.steps // [])|length' <<< "$job")"
          if (( n > 0 )); then body_to_report "INDIVIDUAL JOB DETAILS $jid" "$detail"; break; fi
        fi
        (( detail_try == 3 )) || sleep 2
      done
    fi
    if (( n == 0 )); then
      if [[ "$status" == completed && "$conclusion" != skipped ]]; then
        FALLBACKS=$((FALLBACKS+1)); emit 'No step summaries: trying complete job-log fallback.'
        local fallback="$WORK/job-$jid-fallback.log"
        if download_redirected_log "Complete job log fallback job=$jid" "$API/repos/$OWNER/$REPO/actions/jobs/$jid/logs" "$fallback"; then
          emit '--------------- BEGIN ACTUAL COMPLETE JOB LOG (UNMODIFIED) ---------------'
          essential "----- BEGIN COMPLETE JOB LOG: job=$jid name=$name -----"
          cat "$fallback" | tee -a "$VERBOSE_REPORT"
          cat "$fallback" >> "$ESSENTIAL_REPORT"; printf '\n' >> "$ESSENTIAL_REPORT"
          emit '--------------- END ACTUAL COMPLETE JOB LOG (UNMODIFIED) ---------------'
          essential "----- END COMPLETE JOB LOG: job=$jid -----"
        else emit 'Complete job-log fallback failed.'; ERRORS=$((ERRORS+1)); fi
      elif [[ "$conclusion" == skipped ]]; then emit 'Job skipped; no job log expected.'
      else emit "No step summaries for non-completed job ($status); job log may not yet be available."; ERRORS=$((ERRORS+1)); fi
      continue
    fi
    local unfinished
    unfinished="$(jq '[.steps[]?|select(.status!="completed")]|length' <<< "$job")"
    if (( unfinished > 0 )); then emit "Not-yet-completed steps excluded: $unfinished (collector step/future/in-progress)."; SKIPPED=$((SKIPPED+unfinished)); fi
    while IFS= read -r step; do
      local sn sname sstatus sconclusion sstarted scompleted
      sn="$(jq -r '.number // empty' <<< "$step")"; sname="$(jq -r '.name // "(unnamed step)"' <<< "$step")"
      sstatus="$(jq -r '.status // "unknown"' <<< "$step")"; sconclusion="$(jq -r '.conclusion // "null"' <<< "$step")"
      sstarted="$(jq -r '.started_at // "unknown"' <<< "$step")"; scompleted="$(jq -r '.completed_at // "unknown"' <<< "$step")"
      emit ''; emit "STEP $sn: $sname"; emit "Number=$sn Status=$sstatus Conclusion=$sconclusion Step started=$(TZ=Asia/Kolkata date -d "$sstarted" "+%Y-%m-%d %H:%M:%S IST" 2>/dev/null || printf "%s" "$sstarted") Step completed=$(TZ=Asia/Kolkata date -d "$scompleted" "+%Y-%m-%d %H:%M:%S IST" 2>/dev/null || printf "%s" "$scompleted")"
      essential "  STEP $sn: $sname | status=$sstatus | conclusion=$sconclusion"
      essential "  Step started: $(TZ=Asia/Kolkata date -d "$sstarted" "+%Y-%m-%d %H:%M:%S IST" 2>/dev/null || printf "%s" "$sstarted")"
      essential "  Step completed: $(TZ=Asia/Kolkata date -d "$scompleted" "+%Y-%m-%d %H:%M:%S IST" 2>/dev/null || printf "%s" "$scompleted")"
      if [[ "$sconclusion" == skipped ]]; then emit 'Skipped step; no log expected.'; essential '  Step log skipped.'; SKIPPED=$((SKIPPED+1)); continue; fi
      [[ "$sn" =~ ^[0-9]+$ ]] || { emit 'ERROR: invalid step number'; FAILED=$((FAILED+1)); continue; }
      download_step "$jid" "$sn" "$sname" || true
    done < <(jq -c '(.steps//[])|map(select(.status=="completed"))|sort_by(.number)[]' <<< "$job")
  done < <(jq -c '.jobs[]' "$ordered" | while IFS= read -r j; do f="$WORK/job-object-$RANDOM.json"; printf '%s\n' "$j" > "$f"; printf '%s\n' "$f"; done)
}

release_lookup() {
  local tag="$1" encoded="$WORK/tag-$RANDOM.txt" response="$WORK/release-$RANDOM.json"
  jq -rn --arg t "$tag" '$t|@uri' > "$encoded"
  local escaped; escaped="$(cat "$encoded")"
  curl_call "Look up release tag $tag" GET "$API/repos/$OWNER/$REPO/releases/tags/$escaped" "$response" api
  LOOKUP_STATUS="$STATUS"; LOOKUP_RC="$CURL_RC"; LOOKUP_BODY="$response"
}

select_release() {
  local selected="$RUN_ID" fallback=1 id body="$WORK/release-request.json" response="$WORK/release-response.json"
  FALLBACK_USED=0
  FALLBACK_NOTICE="The requested release tag $TAG was unavailable; this report is being published to run-ID release tag $RUN_ID."
  if [[ -n "$TAG" ]]; then
    release_lookup "$TAG"
    if [[ "$LOOKUP_STATUS" == 200 ]] && jq -e '.id and .upload_url' "$LOOKUP_BODY" >/dev/null; then
      selected="$TAG"; fallback=0; cp "$LOOKUP_BODY" "$WORK/selected-release.json"; body_to_report 'REQUESTED RELEASE RESPONSE' "$LOOKUP_BODY"
    elif [[ "$LOOKUP_STATUS" == 404 && "$LOOKUP_RC" == 0 ]]; then
      body_to_report 'REQUESTED RELEASE NOT FOUND' "$LOOKUP_BODY"; emit "Requested tag $TAG is unavailable; using run-ID release tag $RUN_ID."; FALLBACK_USED=1
    else body_to_report 'REQUESTED RELEASE LOOKUP ERROR' "$LOOKUP_BODY"; ERRORS=$((ERRORS+1)); return 1; fi
  fi
  if (( fallback )); then
    release_lookup "$RUN_ID"
    if [[ "$LOOKUP_STATUS" == 200 ]] && jq -e '.id and .upload_url' "$LOOKUP_BODY" >/dev/null; then
      cp "$LOOKUP_BODY" "$WORK/selected-release.json"; id="$(jq -r '.id' "$LOOKUP_BODY")"; body_to_report 'RUN-ID RELEASE RESPONSE' "$LOOKUP_BODY"
      if (( FALLBACK_USED )); then
        release_notes="$(jq -r '.body // ""' "$LOOKUP_BODY")"
        if [[ "$release_notes" != *"$FALLBACK_NOTICE"* ]]; then
          release_notes="$release_notes

### Release tag fallback

$FALLBACK_NOTICE

Requested tag: $TAG
Fallback release tag: $RUN_ID"
        fi
        jq -n --arg body "$release_notes" '{body:$body,make_latest:"true"}' > "$body"
      else
        jq -n '{make_latest:"true"}' > "$body"
      fi
      curl_call 'Update run-ID release metadata' PATCH "$API/repos/$OWNER/$REPO/releases/$id" "$response" api "$body" application/json
      if [[ "$STATUS" == 200 ]]; then cp "$response" "$WORK/selected-release.json"; body_to_report 'SET LATEST RELEASE RESPONSE' "$response"; else body_to_report 'SET LATEST RELEASE ERROR' "$response"; ERRORS=$((ERRORS+1)); fi
    elif [[ "$LOOKUP_STATUS" == 404 && "$LOOKUP_RC" == 0 ]]; then
      body_to_report 'RUN-ID RELEASE NOT FOUND' "$LOOKUP_BODY"
      release_notes="Workflow-wide diagnostic logs. Repository: $REPO_FULL; run: $RUN_ID; attempt: $ATTEMPT; workflow: ${GITHUB_WORKFLOW:-unknown}; commit: ${GITHUB_SHA:-unknown}"
      if (( FALLBACK_USED )); then release_notes="$release_notes

### Release tag fallback

$FALLBACK_NOTICE

Requested tag: $TAG
Fallback release tag: $RUN_ID"; fi
      jq -n --arg tag "$RUN_ID" --arg name "Workflow logs — run $RUN_ID (attempt $ATTEMPT)" --arg body "$release_notes" --arg target "${GITHUB_SHA:-main}" '{tag_name:$tag,target_commitish:$target,name:$name,body:$body,draft:false,prerelease:false,make_latest:"true"}' > "$body"
      curl_call "Create fallback release $RUN_ID at workflow commit" POST "$API/repos/$OWNER/$REPO/releases" "$response" api "$body" application/json
      if [[ "$STATUS" == 201 ]] && jq -e '.id and .upload_url' "$response" >/dev/null; then
        cp "$response" "$WORK/selected-release.json"; body_to_report 'CREATE RELEASE RESPONSE' "$response"
      elif [[ "$STATUS" == 403 || "$STATUS" == 404 ]]; then
        body_to_report 'CREATE RELEASE AT WORKFLOW COMMIT FAILED; RETRYING DEFAULT BRANCH' "$response"
        emit 'Retrying release creation without target_commitish so GitHub uses the repository default branch.'
        release_notes="Workflow-wide diagnostic logs. Repository: $REPO_FULL; run: $RUN_ID; attempt: $ATTEMPT; workflow: ${GITHUB_WORKFLOW:-unknown}; commit: ${GITHUB_SHA:-unknown}. Release tag target defaults to the repository default branch."
        if (( FALLBACK_USED )); then release_notes="$release_notes

### Release tag fallback

$FALLBACK_NOTICE

Requested tag: $TAG
Fallback release tag: $RUN_ID"; fi
        jq -n --arg tag "$RUN_ID" --arg name "Workflow logs — run $RUN_ID (attempt $ATTEMPT)" --arg body "$release_notes" '{tag_name:$tag,name:$name,body:$body,draft:false,prerelease:false,make_latest:"true"}' > "$body"
        curl_call "Create fallback release $RUN_ID on default branch" POST "$API/repos/$OWNER/$REPO/releases" "$response" api "$body" application/json
        if [[ "$STATUS" == 201 ]] && jq -e '.id and .upload_url' "$response" >/dev/null; then
          cp "$response" "$WORK/selected-release.json"; body_to_report 'CREATE RELEASE DEFAULT-BRANCH FALLBACK RESPONSE' "$response"
        else body_to_report 'CREATE RELEASE FALLBACK ERROR' "$response"; ERRORS=$((ERRORS+1)); return 1; fi
      else body_to_report 'CREATE RELEASE ERROR' "$response"; ERRORS=$((ERRORS+1)); return 1; fi
    else body_to_report 'RUN-ID RELEASE LOOKUP ERROR' "$LOOKUP_BODY"; ERRORS=$((ERRORS+1)); return 1; fi
  fi
  SELECTED_TAG="$selected"; RELEASE_ID="$(jq -r '.id' "$WORK/selected-release.json")"
  UPLOAD_URL="$(jq -r '.upload_url' "$WORK/selected-release.json" | sed 's/{?name,label}$//')"
  RELEASE_HTML="$(jq -r '.html_url // ""' "$WORK/selected-release.json")"
  emit "Selected release: tag=$SELECTED_TAG id=$RELEASE_ID url=$RELEASE_HTML"
}

publish_report() {
  local stamp short_sha base file suffix asset existing page assets="$WORK/assets.json"
  local upload_body="$WORK/upload.json" verify="$WORK/verify.json" size actual_size
  stamp="$(TZ=Asia/Kolkata date '+%Y%m%d-%H%M%S')"
  short_sha="${GITHUB_SHA:-unknown}"; short_sha="${short_sha:0:7}"
  base="${OWNER}_${REPO}_${RUN_ID}_${stamp}_${short_sha}"
  page=1; existing='[]'
  while :; do
    curl_call "List release assets page $page" GET "$API/repos/$OWNER/$REPO/releases/$RELEASE_ID/assets?per_page=100&page=$page" "$assets" api
    [[ "$STATUS" == 200 && "$CURL_RC" == 0 ]] || { body_to_report 'LIST ASSETS ERROR' "$assets"; ERRORS=$((ERRORS+1)); return 1; }
    existing="$(jq -s '.[0] + .[1]' <(printf '%s' "$existing") "$assets")"
    (( $(jq 'length' "$assets") < 100 )) && break
    page=$((page+1))
  done
  body_to_report 'CURRENT RELEASE ASSETS' "$assets"
  for file in "$VERBOSE_REPORT" "$ESSENTIAL_REPORT"; do
    local kind encoded endpoint snapshot
    if [[ "$file" == "$VERBOSE_REPORT" ]]; then kind=verbose; else kind=essential; fi
    # Freeze each report before measuring/uploading it. Console diagnostics must
    # never mutate the bytes being verified.
    snapshot="$WORK/upload-${kind}.log"
    cp "$file" "$snapshot"
    suffix=0; asset="${base}-${kind}.log"
    while jq -e --arg n "$asset" 'any(.[]; .name==$n)' <<< "$existing" >/dev/null; do suffix=$((suffix+1)); asset="${base}-${kind}-${suffix}.log"; done
    size="$(wc -c < "$snapshot" | tr -d ' ')"
    emit "Uploading $kind report: $asset ($size bytes)"
    encoded="$(jq -rn --arg n "$asset" '$n|@uri')"; endpoint="$UPLOAD_URL?name=$encoded"
    curl_call "Upload $kind report $asset" POST "$endpoint" "$upload_body" upload "$snapshot" 'text/plain; charset=utf-8'
    body_to_report "$kind REPORT UPLOAD RESPONSE" "$upload_body"
    [[ "$STATUS" == 201 && "$CURL_RC" == 0 ]] || { ERRORS=$((ERRORS+1)); return 1; }
    curl_call "Verify uploaded $kind report" GET "$API/repos/$OWNER/$REPO/releases/$RELEASE_ID" "$verify" api
    [[ "$STATUS" == 200 ]] || { body_to_report "$kind REPORT VERIFICATION ERROR" "$verify"; ERRORS=$((ERRORS+1)); return 1; }
    actual_size="$(jq -r --arg n "$asset" '.assets[]?|select(.name==$n)|.size' "$verify" | head -n1)"
    if [[ "$actual_size" != "$size" ]]; then emit "ERROR: $kind report size mismatch; expected=$size actual=${actual_size:-missing}"; ERRORS=$((ERRORS+1)); return 1; fi
    emit "VERIFIED: $asset ($actual_size bytes)"
    existing="$(jq -s '.[0] + [.[1].assets[]?]' <(printf '%s' "$existing") "$verify")"
  done
}

record_release_destination() {
  local result="$1" selected="${SELECTED_TAG:-}" release_id="${RELEASE_ID:-}" release_url="${RELEASE_HTML:-}" reason
  if [[ "$result" == selected ]]; then
    if (( FALLBACK_USED )); then
      reason="Requested tag $TAG was unavailable; selected the run-ID fallback."
    elif [[ -n "$TAG" ]]; then
      reason="Requested release tag was found and selected."
    else
      reason="No release tag was supplied; selected the workflow run-ID release."
    fi
    {
      printf 'RELEASE DESTINATION\n'
      printf 'Selected release tag: %s\n' "$selected"
      printf 'Release ID: %s\n' "$release_id"
      printf 'Release URL: %s\n' "${release_url:-unavailable}"
      printf 'Selection: %s\n\n' "$reason"
    } > "$WORK/release-destination.txt"
  else
    {
      printf 'RELEASE DESTINATION\n'
      printf 'Selected release: NONE\n'
      printf 'Reason: release selection failed; no report upload destination was selected.\n\n'
    } > "$WORK/release-destination.txt"
  fi
  # Prepend after collection and release selection, so both reports state the
  # actual destination before their job details and before being uploaded.
  for report_file in "$VERBOSE_REPORT" "$ESSENTIAL_REPORT"; do
    local combined="$WORK/prepend-$(basename "$report_file")"
    cat "$WORK/release-destination.txt" "$report_file" > "$combined"
    cat "$combined" > "$report_file"
  done
}

emit '================================================================'
emit 'GITHUB ACTIONS WORKFLOW-WIDE LOG COLLECTOR'
emit 'REPORT GUIDE'
emit '  1. Run metadata and automatic collector identity detection'
emit '  2. Workflow-job discovery (complete paginated API response)'
emit '  3. Numbered index of every job, including this collector'
emit '  4. Detailed job sections; completed step logs are nested under each job'
emit '  5. Collection summary and release publication'
emit '================================================================'
emit "Version: $VERSION"
emit "Log collection started: $(TZ=Asia/Kolkata date '+%Y-%m-%d %H:%M:%S IST')"
emit "Repository: $REPO_FULL"
emit "Workflow: ${GITHUB_WORKFLOW:-unknown}"
emit "Run ID: $RUN_ID | Attempt: $ATTEMPT"
emit "Commit: ${GITHUB_SHA:-unknown} | Ref: ${GITHUB_REF:-unknown} | Event: ${GITHUB_EVENT_NAME:-unknown}"
emit "Runner: ${RUNNER_NAME:-unknown} | OS: ${RUNNER_OS:-unknown} | Arch: ${RUNNER_ARCH:-unknown}"
emit "Collector job identity: automatic detection from unique runner metadata, with a single-active-job fallback"
emit "Requested release tag: ${TAG:-<none; run ID fallback>}"
emit "API: $API | Version: $API_VERSION"
emit "Verbose report: $VERBOSE_REPORT"; emit "Essential report: $ESSENTIAL_REPORT"
emit 'curl diagnostics: complete API GET traces and full curl verbose output for downloads and mutations; response headers and transfer metadata are captured.'
emit 'Verbose report includes complete collector diagnostics, HTTP traces, response headers/bodies, and unmodified downloaded job logs. Essential report contains run/job/step metadata, unmodified downloaded logs, and collection summary.'; emit 'No script-level redaction, masking, censorship, or content filtering is applied to captured diagnostics or downloaded log bodies.'

if fetch_jobs; then
  if ! process_jobs; then emit 'ERROR: Unexpected job-processing failure; continuing to publish partial report.'; ERRORS=$((ERRORS+1)); fi
else emit 'WARNING: Job discovery failed; continuing to publish diagnostics collected so far.'; fi

emit ''; emit '================ COLLECTION SUMMARY ================'
emit "Jobs discovered: $JOBS (collector included)"; emit "Job numbering: 1 through $JOBS (start-time order; no job removed from the total)"; emit "Collector job: $COLLECTOR_JOB_ID (job $COLLECTOR_JOB_INDEX of $JOBS)"; emit "Collector job log: deferred; this script does not retrieve its own log while running"; emit "Step log attempts: $ATTEMPTS"; emit "Step logs retrieved: $SUCCEEDED"; emit "Step log failures: $FAILED"; emit "Other jobs not completed yet: $INCOMPLETE_JOBS"; emit "Steps excluded (not completed/skipped): $SKIPPED"; emit "Whole-job fallbacks: $FALLBACKS"; emit "Step-log bytes: $BYTES"; emit "Other errors: $ERRORS"
emit "Log collection finished: $(TZ=Asia/Kolkata date '+%Y-%m-%d %H:%M:%S IST')"
{
  printf '\nCOLLECTION SUMMARY\n'
  printf 'Jobs discovered: %s (collector included)\nJob numbering: 1 through %s (start-time order; no job removed from the total)\nCollector job: %s (job %s of %s)\nCollector job log: deferred; this script does not retrieve its own log while running\nStep-log attempts: %s\nStep logs retrieved: %s\nStep log failures: %s\nOther jobs not completed yet: %s\nSteps skipped/excluded: %s\nWhole-job fallbacks: %s\nStep-log bytes: %s\nOther errors: %s\n' "$JOBS" "$JOBS" "$COLLECTOR_JOB_ID" "$COLLECTOR_JOB_INDEX" "$JOBS" "$ATTEMPTS" "$SUCCEEDED" "$FAILED" "$INCOMPLETE_JOBS" "$SKIPPED" "$FALLBACKS" "$BYTES" "$ERRORS"
  printf 'Log collection finished: %s\n' "$(TZ=Asia/Kolkata date '+%Y-%m-%d %H:%M:%S IST')"
} >> "$ESSENTIAL_REPORT"

if (( SELF_ID_ERROR )); then
  record_release_destination failed
  emit 'FATAL: refusing to publish reports because the collector job could not be identified safely.'
elif select_release; then
  record_release_destination selected
  publish_report || true
else
  record_release_destination failed
  emit 'ERROR: release selection failed; report remains available locally.'
fi

emit ''; emit '================ FINAL RESULT ================'
emit "Verbose report: $VERBOSE_REPORT"; emit "Essential report: $ESSENTIAL_REPORT"; emit "Jobs: $JOBS | Retrieved step logs: $SUCCEEDED/$ATTEMPTS | Failed step logs: $FAILED | Other errors: $ERRORS"
[[ -z "${RELEASE_HTML:-}" ]] || emit "Release: $RELEASE_HTML"
if (( ERRORS > 0 || FAILED > 0 )); then emit 'COLLECTOR RESULT: PARTIAL/FAILED'; exit 1; fi
emit 'COLLECTOR RESULT: SUCCESS'; exit 0
\n\t'

# Catch unexpected failures that are not handled by the script's normal
# API/collection error paths. Always print to the Actions console; also append
# to the verbose report when it has already been initialized.
collector_unexpected_error() {
  local status="$1" line="$2" command="$3"
  trap - ERR
  printf 'FATAL: unexpected command failure (exit %s) at script line %s: %s\n' \
    "$status" "$line" "$command" >&2
  if [[ -n "${VERBOSE_REPORT:-}" ]]; then
    printf 'FATAL: unexpected command failure (exit %s) at script line %s: %s\n' \
      "$status" "$line" "$command" >> "$VERBOSE_REPORT" 2>/dev/null || true
  fi
  exit "$status"
}
trap 'collector_unexpected_error "$?" "$LINENO" "$BASH_COMMAND"' ERR

VERSION=0.5.2
API_VERSION="${GITHUB_API_VERSION:-2026-03-10}"
API="${GITHUB_API_URL:-https://api.github.com}"
RETRIES="${LOG_COLLECTOR_CURL_RETRIES:-3}"
RETRY_DELAY="${LOG_COLLECTOR_CURL_RETRY_DELAY:-2}"
STEP_RETRIES="${LOG_COLLECTOR_STEP_RETRIES:-3}"
STEP_DELAY="${LOG_COLLECTOR_STEP_RETRY_DELAY:-3}"
TAG=""; OUTPUT=""; TAG_SET=0

usage() {
  cat <<USAGE
GitHub Actions Workflow Log Collector v$VERSION
  $0 [OPTIONS] [TAG]
  $0 --tag TAG
  $0 -TAG

RELEASE TAG
  --tag TAG, -t TAG   Publish both reports to the specified existing GitHub
                      Release. If the tag does not exist, publish to a
                      release tagged with GITHUB_RUN_ID and record the
                      requested-tag fallback in the release notes.
  -TAG                Shorthand for --tag TAG. Example: -app-v1.2.0
  No tag               Use the GITHUB_RUN_ID release.

OTHER OPTIONS
  --output FILE, -o FILE
                      Also write the verbose report to FILE. The essential
                      report remains in the collector's temporary directory.
  --help, -h           Display this help and exit.

REQUIRED ENVIRONMENT
  GITHUB_REPOSITORY    Repository in owner/name form.
  GITHUB_RUN_ID        GitHub Actions workflow run ID.
  GH_TOKEN or
  GITHUB_TOKEN         Token with Actions: read and Contents: write access.

OPTIONAL ENVIRONMENT
  GITHUB_RUN_ATTEMPT   Run attempt number (defaults to 1).
  GITHUB_WORKFLOW      Workflow name included in report metadata.
  GITHUB_SHA           Commit SHA included in report metadata and release.
  GITHUB_REF           Git ref included in report metadata.
  GITHUB_EVENT_NAME    Trigger event included in report metadata.
  GITHUB_API_URL       GitHub API base URL (defaults to https://api.github.com).
  GITHUB_API_VERSION   REST API version (defaults to 2026-03-10).
  LOG_COLLECTOR_CURL_RETRIES
                       curl GET retry count (defaults to 3).
  LOG_COLLECTOR_CURL_RETRY_DELAY
                       Delay between curl retries in seconds (defaults to 2).
  LOG_COLLECTOR_STEP_RETRIES
                       Step-log download attempts (defaults to 3).
  LOG_COLLECTOR_STEP_RETRY_DELAY
                       Delay between step-log attempts in seconds (defaults to 3).

REPORTS
  Verbose report       Collector output, complete HTTP diagnostics, response
                       headers/bodies, and downloaded workflow logs.
  Essential report     Run/job/step metadata, downloaded workflow logs, and
                       the collection summary.
  Both reports are uploaded as assets to the selected GitHub Release.
  All timestamps are displayed in India Standard Time (IST).

BEHAVIOR
  Every job returned for this workflow-run attempt is listed and numbered,
  including the active collector job. This script does not attempt to retrieve
  its own log while running; the complete final log is available after the job
  finishes. Other jobs' completed step logs are retrieved in step-number order.
  The collector identifies itself from the active job and runner metadata; it
  does not assume that it is the last job. Downloaded log bodies are copied
  without modification. No script-level redaction, masking, or censorship is
  applied to captured HTTP diagnostics or downloaded log bodies.

EXAMPLES
  $0
  $0 --tag app-a1b2c3d
  $0 -app-a1b2c3d
  $0 --output ./workflow-logs.log --tag app-a1b2c3d

EXIT STATUS
  0  Collection and publication completed without reported log errors.
  1  Collection was partial/failed or publication reported an error.
  2  Invalid arguments, missing required environment, or missing dependency.
USAGE
}
while (($#)); do
  case "$1" in
    --tag|-t)
      [[ $# -ge 2 && -n "$2" ]] || { echo 'ERROR: --tag requires a non-empty value.' >&2; exit 2; }
      (( TAG_SET == 0 )) || { echo 'ERROR: specify the release tag only once.' >&2; exit 2; }
      TAG="$2"; TAG_SET=1; shift 2 ;;
    --output|-o)
      [[ $# -ge 2 && -n "$2" ]] || { echo 'ERROR: --output requires a non-empty path.' >&2; exit 2; }
      OUTPUT="$2"; shift 2 ;;
    --help|-h) usage; exit 0 ;;
    --*) echo "ERROR: unknown option: $1" >&2; usage >&2; exit 2 ;;
    -?*)
      (( TAG_SET == 0 )) || { echo 'ERROR: specify the release tag only once.' >&2; exit 2; }
      TAG="$(printf '%s' "$1" | cut -c2-)"
      [[ -n "$TAG" ]] || { echo 'ERROR: shorthand tag cannot be empty.' >&2; exit 2; }
      TAG_SET=1; shift ;;
    *)
      (( TAG_SET == 0 )) || { echo 'ERROR: specify the release tag only once.' >&2; exit 2; }
      TAG="$1"; TAG_SET=1; shift ;;
  esac
done

REPO_FULL="${GITHUB_REPOSITORY:-}"
RUN_ID="${GITHUB_RUN_ID:-}"
ATTEMPT="${GITHUB_RUN_ATTEMPT:-1}"
TOKEN="${GH_TOKEN:-${GITHUB_TOKEN:-}}"
[[ -n "$REPO_FULL" && -n "$RUN_ID" && -n "$TOKEN" ]] || {
  echo 'ERROR: GITHUB_REPOSITORY, GITHUB_RUN_ID, and GH_TOKEN/GITHUB_TOKEN are required.' >&2; exit 2;
}
command -v curl >/dev/null || { echo 'ERROR: curl is required' >&2; exit 2; }
command -v jq >/dev/null || { echo 'ERROR: jq is required' >&2; exit 2; }
OWNER="${REPO_FULL%%/*}"; REPO="${REPO_FULL#*/}"
[[ -n "$OWNER" && -n "$REPO" && "$OWNER" != "$REPO" ]] || { echo "Invalid GITHUB_REPOSITORY: $REPO_FULL" >&2; exit 2; }

TMP_ROOT="${RUNNER_TEMP:-${TMPDIR:-/tmp}}"
WORK="$(mktemp -d "$TMP_ROOT/log-collector-${RUN_ID}-${ATTEMPT}.XXXXXX")"
VERBOSE_REPORT="${OUTPUT:-$WORK/workflow-logs-${RUN_ID}-attempt-${ATTEMPT}-verbose.log}"
ESSENTIAL_REPORT="$WORK/workflow-logs-${RUN_ID}-attempt-${ATTEMPT}-essential.log"
REPORT="$VERBOSE_REPORT"
mkdir -p "$(dirname "$REPORT")"; : > "$VERBOSE_REPORT"; : > "$ESSENTIAL_REPORT"
JOBS_ARRAY="$WORK/jobs-array.json"; JOBS_JSON="$WORK/jobs.json"; printf '[]\n' > "$JOBS_ARRAY"
ERRORS=0; JOBS=0; ATTEMPTS=0; SUCCEEDED=0; FAILED=0; SKIPPED=0; BYTES=0; FALLBACKS=0; INCOMPLETE_JOBS=0; SELF_ID_ERROR=0; COLLECTOR_JOB_ID=""; COLLECTOR_JOB_INDEX=0
# Verbose captures the complete collector console stream and HTTP diagnostics.
# Essential receives only run/job/step metadata, unmodified downloaded logs,
# and the final collection summary.
log_stream() { tee -a "$VERBOSE_REPORT"; }
emit() { printf '%s\n' "$*" | tee -a "$VERBOSE_REPORT"; }
essential() { printf '%s\n' "$*" >> "$ESSENTIAL_REPORT"; }
body_to_report() {
  local title="$1" file="$2"; emit "----- $title -----"
  if [[ -s "$file" ]]; then cat "$file" | log_stream; printf '\n' | log_stream >/dev/null; else emit '[empty body]'; fi
  emit "----- END $title -----"
}
# Seed the essential report with identifying metadata. Step bodies are appended
# byte-for-byte later; only surrounding labels and metadata are added.
{
  printf 'WORKFLOW LOG COLLECTION\n'
  printf 'Repository: %s\n' "$REPO_FULL"
  printf 'Workflow/run name: %s\n' "${GITHUB_WORKFLOW:-unknown}"
  printf 'Run ID: %s\nAttempt: %s\n' "$RUN_ID" "$ATTEMPT"
  printf 'Commit: %s\nRef: %s\nEvent: %s\n' "${GITHUB_SHA:-unknown}" "${GITHUB_REF:-unknown}" "${GITHUB_EVENT_NAME:-unknown}"
  printf 'Log collection started: %s\n\n' "$(TZ=Asia/Kolkata date '+%Y-%m-%d %H:%M:%S IST')"
} >> "$ESSENTIAL_REPORT"

# HTTP diagnostics are emitted verbatim to verbose only. Downloaded step-log bodies are never transformed.

# curl_call LABEL METHOD URL BODY_FILE AUTH(api|upload|none) [REQUEST_FILE] [CONTENT_TYPE] [FOLLOW(0|1)]
# Globals: STATUS CURL_RC HEADERS BODY VERBOSE REDIRECTS TRANSFER_BYTES ELAPSED.
curl_call() {
  local label="$1" method="$2" url="$3" out="$4" auth="$5" req="${6:-}" ctype="${7:-}" follow="${8:-0}"
  local headers="$WORK/headers.$$.${RANDOM}" verbose="$WORK/verbose.$$.${RANDOM}" trace="$WORK/trace.$$.${RANDOM}" meta rc
  local -a args
  : > "$headers"; : > "$verbose"; : > "$trace"; : > "$out"
  args=(--silent --show-error --trace-time --connect-timeout 30 --max-time 600 --max-redirs 10
        --request "$method" --dump-header "$headers" --output "$out"
        --write-out $'\n__META__%{http_code}\t%{num_redirects}\t%{size_download}\t%{time_total}\n')
  [[ "$method" != GET ]] || args+=(--retry "$RETRIES" --retry-delay "$RETRY_DELAY" --retry-connrefused)
  [[ "$follow" != 1 ]] || args+=(--location)
  if [[ "$auth" == api || "$auth" == upload ]]; then
    args+=(--header "Authorization: Bearer $TOKEN" --header 'Accept: application/vnd.github+json' --header "X-GitHub-Api-Version: $API_VERSION")
  else args+=(--header 'Accept: */*'); fi
  [[ -z "$ctype" ]] || args+=(--header "Content-Type: $ctype")
  [[ -z "$req" ]] || args+=(--data-binary "@$req")
  # Record complete API request/response traces and full curl diagnostics for
  # downloads and mutations. Temporary download URLs are displayed in full.
  if [[ "$method" == GET && "$auth" == api ]]; then args+=(--trace-ascii "$trace" --trace-time --trace-ids)
  else args+=(--verbose); fi

  emit ''; emit "========== HTTP: $label =========="; emit "$method $url"
  emit 'curl: full --trace-ascii for API GETs; --verbose for downloads and mutations; --connect-timeout 30, --max-time 600, --max-redirs 10'
  [[ "$method" != GET ]] || emit "GET retry policy: $RETRIES retries; delay ${RETRY_DELAY}s; retry connection refused"
  if [[ "$auth" == api || "$auth" == upload ]]; then emit "Authorization: Bearer $TOKEN"; emit 'Accept: application/vnd.github+json'; emit "X-GitHub-Api-Version: $API_VERSION"; else emit 'Authorization: not sent to download host'; fi
  [[ -z "$ctype" ]] || emit "Content-Type: $ctype"
  if [[ -n "$req" ]]; then
    req_bytes="$(wc -c < "$req" | tr -d ' ')"
    emit "Request body: $req (${req_bytes} bytes)"
    [[ "$ctype" != application/json ]] || body_to_report 'JSON REQUEST BODY' "$req"
  fi

  set +e; meta="$(curl "${args[@]}" "$url" 2>"$verbose")"; rc=$?; set -e
  STATUS="$(printf '%s' "$meta" | sed -n 's/.*__META__\([0-9][0-9][0-9]\).*/\1/p' | tail -n1)"; STATUS="${STATUS:-000}"
  REDIRECTS="$(printf '%s' "$meta" | awk -F '\t' '/__META__/ {print $2}' | tail -n1)"; REDIRECTS="${REDIRECTS:-0}"
  TRANSFER_BYTES="$(printf '%s' "$meta" | awk -F '\t' '/__META__/ {print $3}' | tail -n1)"; TRANSFER_BYTES="${TRANSFER_BYTES:-0}"
  ELAPSED="$(printf '%s' "$meta" | awk -F '\t' '/__META__/ {print $4}' | tail -n1)"; ELAPSED="${ELAPSED:-unknown}"
  CURL_RC="$rc"; HEADERS="$headers"
  emit "curl exit=$CURL_RC HTTP=$STATUS redirects=$REDIRECTS bytes=$TRANSFER_BYTES seconds=$ELAPSED"
  if [[ -s "$trace" ]]; then
    emit '--- full curl protocol trace (complete, unmodified) ---'
    cat "$trace" | log_stream
    emit '--- end full curl protocol trace ---'
  else
    emit '--- curl verbose diagnostics (complete, unmodified) ---'
    cat "$verbose" | log_stream
  fi
  emit '--- response headers (complete, unmodified) ---'
  [[ ! -s "$headers" ]] || cat "$headers" | log_stream
  (( rc == 0 )) || { emit "WARNING: curl transport exit code $rc"; ERRORS=$((ERRORS+1)); }
}

location_from_headers() {
  awk 'tolower($1)=="location:" {$1=""; sub(/^[[:space:]]+/,""); sub(/\r$/,""); v=$0} END {if(v!="") print v}' "$1"
}

# GitHub's step/job log endpoints return 302. Fetch the Location separately so
# the API bearer token is never forwarded to the temporary blob-download host.
download_redirected_log() {
  local label="$1" endpoint="$2" dest="$3" api_body="$WORK/api-redirect-$RANDOM.body" loc
  curl_call "$label: request redirect" GET "$endpoint" "$api_body" api
  if [[ "$STATUS" == 200 ]]; then cp "$api_body" "$dest"; return 0; fi
  if [[ "$STATUS" != 302 ]]; then body_to_report "$label API ERROR BODY" "$api_body"; return 1; fi
  loc="$(location_from_headers "$HEADERS")"
  if [[ -z "$loc" ]]; then emit "ERROR: $label returned 302 without Location"; return 1; fi
  curl_call "$label: fetch temporary log URL" GET "$loc" "$dest" none '' '' 1
  [[ "$STATUS" == 200 && "$CURL_RC" == 0 ]] || { body_to_report "$label DOWNLOAD ERROR BODY" "$dest"; return 1; }
  return 0
}

download_step() {
  local jid="$1" number="$2" name="$3" dest url attempt bytes
  dest="$WORK/step-${jid}-${number}.log"
  url="$API/repos/$OWNER/$REPO/actions/jobs/$jid/steps/$number/logs"
  ATTEMPTS=$((ATTEMPTS+1))
  emit ''; emit "---------------- STEP $number: $name ----------------"
  for ((attempt=1; attempt<=STEP_RETRIES; attempt++)); do
    emit "Step-log attempt $attempt/$STEP_RETRIES"
    if download_redirected_log "Step log job=$jid step=$number" "$url" "$dest"; then break; fi
    if (( attempt < STEP_RETRIES )); then emit "Retrying in ${STEP_DELAY}s"; sleep "$STEP_DELAY"; fi
  done
  if [[ ! -s "$dest" ]] || grep -Eiq '<Error>|BlobNotFound|<Code>[^<]*(NotFound|Forbidden)' "$dest" 2>/dev/null; then
    emit "STEP LOG FAILED: job=$jid step=$number"; body_to_report 'FAILED STEP RESPONSE BODY' "$dest"; FAILED=$((FAILED+1)); return 1
  fi
  bytes="$(wc -c < "$dest" | tr -d ' ')"; BYTES=$((BYTES+bytes)); SUCCEEDED=$((SUCCEEDED+1))
  emit "Step log retrieved: $bytes bytes"; emit '========== BEGIN ACTUAL STEP LOG BODY (UNMODIFIED) =========='
  essential "----- BEGIN STEP LOG: job=$jid step=$number name=$name -----"
  cat "$dest" | tee -a "$VERBOSE_REPORT"
  cat "$dest" >> "$ESSENTIAL_REPORT"; printf '\n' >> "$ESSENTIAL_REPORT"
  printf '\n' | log_stream >/dev/null
  emit '========== END ACTUAL STEP LOG BODY (UNMODIFIED) =========='
  essential "----- END STEP LOG: job=$jid step=$number -----"
}

fetch_jobs() {
  local page=1 file count next
  emit ''; emit '========== DISCOVER WORKFLOW JOBS =========='
  emit "Repository=$REPO_FULL run=$RUN_ID attempt=$ATTEMPT"
  while :; do
    file="$WORK/jobs-page-$page.json"
    curl_call "List jobs for run attempt page $page" GET "$API/repos/$OWNER/$REPO/actions/runs/$RUN_ID/attempts/$ATTEMPT/jobs?per_page=100&page=$page" "$file" api
    if [[ "$STATUS" != 200 || "$CURL_RC" != 0 ]] || ! jq -e '.jobs|type=="array"' "$file" >/dev/null 2>&1; then
      emit "ERROR: jobs API failed on page $page"; body_to_report 'JOBS API ERROR BODY' "$file"; ERRORS=$((ERRORS+1)); return 1
    fi
    body_to_report "RAW JOBS API PAGE $page" "$file"
    next="$WORK/jobs-array-next.json"; jq -s '.[0] + .[1].jobs' "$JOBS_ARRAY" "$file" > "$next"; mv "$next" "$JOBS_ARRAY"
    count="$(jq '.jobs|length' "$file")"; emit "Jobs on page $page: $count"
    (( count < 100 )) && break
    page=$((page+1))
  done
  # Retain every job in the report. The collector's own live log cannot
  # be retrieved while this script is still executing.
  jq -n --slurpfile jobs "$JOBS_ARRAY" '{jobs:$jobs[0]}' > "$JOBS_JSON"
  JOBS="$(jq '.jobs|length' "$JOBS_JSON")"
  local active_count runner_count
  active_count="$(jq '[.jobs[] | select(.status=="in_progress")] | length' "$JOBS_JSON")"
  runner_count=0
  if [[ -n "${RUNNER_NAME:-}" ]]; then
    runner_count="$(jq --arg runner "$RUNNER_NAME" '[.jobs[] | select(.runner_name==$runner)] | length' "$JOBS_JSON")"
  fi

  # Prefer the unique runner assigned to this executing job. If runner
  # metadata is not uniquely available, fall back to a single in-progress
  # job. Never infer identity from job order or assume the collector is last.
  if [[ "$runner_count" == 1 ]]; then
    COLLECTOR_JOB_ID="$(jq -r --arg runner "$RUNNER_NAME" '.jobs[] | select(.runner_name==$runner) | .id' "$JOBS_JSON")"
    emit "Identified collector by unique runner name: $RUNNER_NAME (job $COLLECTOR_JOB_ID)"
  elif [[ "$active_count" == 1 ]]; then
    COLLECTOR_JOB_ID="$(jq -r '.jobs[] | select(.status=="in_progress") | .id' "$JOBS_JSON")"
    emit "Identified the only in-progress job as the collector: $COLLECTOR_JOB_ID"
  else
    emit "ERROR: cannot uniquely identify collector: active jobs=$active_count; jobs matching this runner=$runner_count."
    emit "The collector will not guess based on job order; refusing to omit or misidentify a job."
    SELF_ID_ERROR=1; ERRORS=$((ERRORS+1)); return 1
  fi
  emit "All workflow jobs retained for reporting: $JOBS (collector included)."
}

process_jobs() {
  local objfile job jid name status conclusion started completed n detail url step job_index=0 index=0 marker
  local ordered="$WORK/jobs-ordered.json"
  jq '.jobs |= sort_by([if .started_at then 0 else 1 end, (.started_at // ""), (.id|tostring)])' "$JOBS_JSON" > "$ordered"
  emit ''
  emit '================ JOB INDEX — ALL WORKFLOW JOBS ================'
  emit "Total jobs: $JOBS (collector included)"
  essential ''
  essential 'JOB INDEX — ALL WORKFLOW JOBS'
  essential "Total jobs: $JOBS (collector included)"
  while IFS= read -r job; do
    index=$((index+1))
    jid="$(jq -r '.id' <<< "$job")"
    name="$(jq -r '.name // "(unnamed job)"' <<< "$job")"
    status="$(jq -r '.status // "unknown"' <<< "$job")"
    conclusion="$(jq -r '.conclusion // "null"' <<< "$job")"
    marker=""
    if [[ "$jid" == "$COLLECTOR_JOB_ID" ]]; then marker=" [COLLECTOR — OWN LOG DEFERRED]"; COLLECTOR_JOB_INDEX="$index"; fi
    emit "$(printf '%02d' "$index")/$JOBS  $name | id=$jid | status=$status | conclusion=$conclusion$marker"
    essential "$(printf '%02d' "$index")/$JOBS  $name | id=$jid | status=$status | conclusion=$conclusion$marker"
  done < <(jq -c '.jobs[]' "$ordered")
  emit '================ END JOB INDEX ================'
  essential 'END JOB INDEX'
  while IFS= read -r objfile; do
    job_index=$((job_index+1))
    job="$(cat "$objfile")"; jid="$(jq -r '.id // empty' <<< "$job")"; name="$(jq -r '.name // "(unnamed job)"' <<< "$job")"
    status="$(jq -r '.status // "unknown"' <<< "$job")"; conclusion="$(jq -r '.conclusion // "null"' <<< "$job")"
    started="$(jq -r '.started_at // "unknown"' <<< "$job")"; completed="$(jq -r '.completed_at // "not completed"' <<< "$job")"
    n="$(jq '(.steps // [])|length' <<< "$job")"
    emit ''; emit '################################################################'
    emit "JOB $job_index OF $JOBS — $name"; emit "Job number: $job_index of $JOBS"; emit "Job ID: $jid"; emit "Status: $status"; emit "Conclusion: $conclusion"
    emit "Runner: $(jq -r '.runner_name // "unknown"' <<< "$job") (ID $(jq -r '.runner_id // "unknown"' <<< "$job"))"
    emit "Job started: $(TZ=Asia/Kolkata date -d "$started" "+%Y-%m-%d %H:%M:%S IST" 2>/dev/null || printf "%s" "$started")"; emit "Job completed: $(TZ=Asia/Kolkata date -d "$completed" "+%Y-%m-%d %H:%M:%S IST" 2>/dev/null || printf "%s" "$completed")"; emit "Step summaries: $n"
    essential "JOB $job_index OF $JOBS — $name | id=$jid | status=$status | conclusion=$conclusion"
    essential "Runner: $(jq -r '.runner_name // "unknown"' <<< "$job")"
    essential "Job started: $(TZ=Asia/Kolkata date -d "$started" "+%Y-%m-%d %H:%M:%S IST" 2>/dev/null || printf "%s" "$started")"
    essential "Job completed: $(TZ=Asia/Kolkata date -d "$completed" "+%Y-%m-%d %H:%M:%S IST" 2>/dev/null || printf "%s" "$completed")"
    [[ -n "$jid" ]] || { emit 'ERROR: job ID missing'; ERRORS=$((ERRORS+1)); continue; }
    if [[ "$jid" == "$COLLECTOR_JOB_ID" ]]; then
      emit ''
      emit 'THIS IS THE LOG-COLLECTOR JOB.'
      emit 'It is included in the workflow job count and numbering.'
      emit 'This script does not retrieve its own log while it is running; the complete final log is available only after the collector job finishes.'
      emit 'Other jobs are still processed normally, regardless of this job position.'
      essential '  THIS IS THE LOG-COLLECTOR JOB.'
      essential '  Included in total job count and numbering. This script does not retrieve its own log while running; the complete final log is available after the collector job finishes.'
      continue
    fi
    if [[ "$status" != completed ]]; then
      INCOMPLETE_JOBS=$((INCOMPLETE_JOBS+1))
      if (( n == 0 )); then
        emit "Job is not completed (status=$status); it remains listed and numbered, but no log is available to collect yet."
        essential "  Job not completed (status=$status); listed and numbered, no log retrieved yet."
        continue
      fi
    fi
    if (( n == 0 )); then
      detail="$WORK/job-$jid.json"; url="$API/repos/$OWNER/$REPO/actions/jobs/$jid"
      local detail_try
      for ((detail_try=1; detail_try<=3; detail_try++)); do
        emit "Step metadata fallback lookup for job $jid: attempt $detail_try/3"
        curl_call "Get individual job details $jid" GET "$url" "$detail" api
        if [[ "$STATUS" == 200 && "$CURL_RC" == 0 ]] && jq -e '.steps|type=="array"' "$detail" >/dev/null 2>&1; then
          job="$(cat "$detail")"; n="$(jq '(.steps // [])|length' <<< "$job")"
          if (( n > 0 )); then body_to_report "INDIVIDUAL JOB DETAILS $jid" "$detail"; break; fi
        fi
        (( detail_try == 3 )) || sleep 2
      done
    fi
    if (( n == 0 )); then
      if [[ "$status" == completed && "$conclusion" != skipped ]]; then
        FALLBACKS=$((FALLBACKS+1)); emit 'No step summaries: trying complete job-log fallback.'
        local fallback="$WORK/job-$jid-fallback.log"
        if download_redirected_log "Complete job log fallback job=$jid" "$API/repos/$OWNER/$REPO/actions/jobs/$jid/logs" "$fallback"; then
          emit '--------------- BEGIN ACTUAL COMPLETE JOB LOG (UNMODIFIED) ---------------'
          essential "----- BEGIN COMPLETE JOB LOG: job=$jid name=$name -----"
          cat "$fallback" | tee -a "$VERBOSE_REPORT"
          cat "$fallback" >> "$ESSENTIAL_REPORT"; printf '\n' >> "$ESSENTIAL_REPORT"
          emit '--------------- END ACTUAL COMPLETE JOB LOG (UNMODIFIED) ---------------'
          essential "----- END COMPLETE JOB LOG: job=$jid -----"
        else emit 'Complete job-log fallback failed.'; ERRORS=$((ERRORS+1)); fi
      elif [[ "$conclusion" == skipped ]]; then emit 'Job skipped; no job log expected.'
      else emit "No step summaries for non-completed job ($status); job log may not yet be available."; ERRORS=$((ERRORS+1)); fi
      continue
    fi
    local unfinished
    unfinished="$(jq '[.steps[]?|select(.status!="completed")]|length' <<< "$job")"
    if (( unfinished > 0 )); then emit "Not-yet-completed steps excluded: $unfinished (collector step/future/in-progress)."; SKIPPED=$((SKIPPED+unfinished)); fi
    while IFS= read -r step; do
      local sn sname sstatus sconclusion sstarted scompleted
      sn="$(jq -r '.number // empty' <<< "$step")"; sname="$(jq -r '.name // "(unnamed step)"' <<< "$step")"
      sstatus="$(jq -r '.status // "unknown"' <<< "$step")"; sconclusion="$(jq -r '.conclusion // "null"' <<< "$step")"
      sstarted="$(jq -r '.started_at // "unknown"' <<< "$step")"; scompleted="$(jq -r '.completed_at // "unknown"' <<< "$step")"
      emit ''; emit "STEP $sn: $sname"; emit "Number=$sn Status=$sstatus Conclusion=$sconclusion Step started=$(TZ=Asia/Kolkata date -d "$sstarted" "+%Y-%m-%d %H:%M:%S IST" 2>/dev/null || printf "%s" "$sstarted") Step completed=$(TZ=Asia/Kolkata date -d "$scompleted" "+%Y-%m-%d %H:%M:%S IST" 2>/dev/null || printf "%s" "$scompleted")"
      essential "  STEP $sn: $sname | status=$sstatus | conclusion=$sconclusion"
      essential "  Step started: $(TZ=Asia/Kolkata date -d "$sstarted" "+%Y-%m-%d %H:%M:%S IST" 2>/dev/null || printf "%s" "$sstarted")"
      essential "  Step completed: $(TZ=Asia/Kolkata date -d "$scompleted" "+%Y-%m-%d %H:%M:%S IST" 2>/dev/null || printf "%s" "$scompleted")"
      if [[ "$sconclusion" == skipped ]]; then emit 'Skipped step; no log expected.'; essential '  Step log skipped.'; SKIPPED=$((SKIPPED+1)); continue; fi
      [[ "$sn" =~ ^[0-9]+$ ]] || { emit 'ERROR: invalid step number'; FAILED=$((FAILED+1)); continue; }
      download_step "$jid" "$sn" "$sname" || true
    done < <(jq -c '(.steps//[])|map(select(.status=="completed"))|sort_by(.number)[]' <<< "$job")
  done < <(jq -c '.jobs[]' "$ordered" | while IFS= read -r j; do f="$WORK/job-object-$RANDOM.json"; printf '%s\n' "$j" > "$f"; printf '%s\n' "$f"; done)
}

release_lookup() {
  local tag="$1" encoded="$WORK/tag-$RANDOM.txt" response="$WORK/release-$RANDOM.json"
  jq -rn --arg t "$tag" '$t|@uri' > "$encoded"
  local escaped; escaped="$(cat "$encoded")"
  curl_call "Look up release tag $tag" GET "$API/repos/$OWNER/$REPO/releases/tags/$escaped" "$response" api
  LOOKUP_STATUS="$STATUS"; LOOKUP_RC="$CURL_RC"; LOOKUP_BODY="$response"
}

select_release() {
  local selected="$RUN_ID" fallback=1 id body="$WORK/release-request.json" response="$WORK/release-response.json"
  FALLBACK_USED=0
  FALLBACK_NOTICE="The requested release tag $TAG was unavailable; this report is being published to run-ID release tag $RUN_ID."
  if [[ -n "$TAG" ]]; then
    release_lookup "$TAG"
    if [[ "$LOOKUP_STATUS" == 200 ]] && jq -e '.id and .upload_url' "$LOOKUP_BODY" >/dev/null; then
      selected="$TAG"; fallback=0; cp "$LOOKUP_BODY" "$WORK/selected-release.json"; body_to_report 'REQUESTED RELEASE RESPONSE' "$LOOKUP_BODY"
    elif [[ "$LOOKUP_STATUS" == 404 && "$LOOKUP_RC" == 0 ]]; then
      body_to_report 'REQUESTED RELEASE NOT FOUND' "$LOOKUP_BODY"; emit "Requested tag $TAG is unavailable; using run-ID release tag $RUN_ID."; FALLBACK_USED=1
    else body_to_report 'REQUESTED RELEASE LOOKUP ERROR' "$LOOKUP_BODY"; ERRORS=$((ERRORS+1)); return 1; fi
  fi
  if (( fallback )); then
    release_lookup "$RUN_ID"
    if [[ "$LOOKUP_STATUS" == 200 ]] && jq -e '.id and .upload_url' "$LOOKUP_BODY" >/dev/null; then
      cp "$LOOKUP_BODY" "$WORK/selected-release.json"; id="$(jq -r '.id' "$LOOKUP_BODY")"; body_to_report 'RUN-ID RELEASE RESPONSE' "$LOOKUP_BODY"
      if (( FALLBACK_USED )); then
        release_notes="$(jq -r '.body // ""' "$LOOKUP_BODY")"
        if [[ "$release_notes" != *"$FALLBACK_NOTICE"* ]]; then
          release_notes="$release_notes

### Release tag fallback

$FALLBACK_NOTICE

Requested tag: $TAG
Fallback release tag: $RUN_ID"
        fi
        jq -n --arg body "$release_notes" '{body:$body,make_latest:"true"}' > "$body"
      else
        jq -n '{make_latest:"true"}' > "$body"
      fi
      curl_call 'Update run-ID release metadata' PATCH "$API/repos/$OWNER/$REPO/releases/$id" "$response" api "$body" application/json
      if [[ "$STATUS" == 200 ]]; then cp "$response" "$WORK/selected-release.json"; body_to_report 'SET LATEST RELEASE RESPONSE' "$response"; else body_to_report 'SET LATEST RELEASE ERROR' "$response"; ERRORS=$((ERRORS+1)); fi
    elif [[ "$LOOKUP_STATUS" == 404 && "$LOOKUP_RC" == 0 ]]; then
      body_to_report 'RUN-ID RELEASE NOT FOUND' "$LOOKUP_BODY"
      release_notes="Workflow-wide diagnostic logs. Repository: $REPO_FULL; run: $RUN_ID; attempt: $ATTEMPT; workflow: ${GITHUB_WORKFLOW:-unknown}; commit: ${GITHUB_SHA:-unknown}"
      if (( FALLBACK_USED )); then release_notes="$release_notes

### Release tag fallback

$FALLBACK_NOTICE

Requested tag: $TAG
Fallback release tag: $RUN_ID"; fi
      jq -n --arg tag "$RUN_ID" --arg name "Workflow logs — run $RUN_ID (attempt $ATTEMPT)" --arg body "$release_notes" --arg target "${GITHUB_SHA:-main}" '{tag_name:$tag,target_commitish:$target,name:$name,body:$body,draft:false,prerelease:false,make_latest:"true"}' > "$body"
      curl_call "Create fallback release $RUN_ID at workflow commit" POST "$API/repos/$OWNER/$REPO/releases" "$response" api "$body" application/json
      if [[ "$STATUS" == 201 ]] && jq -e '.id and .upload_url' "$response" >/dev/null; then
        cp "$response" "$WORK/selected-release.json"; body_to_report 'CREATE RELEASE RESPONSE' "$response"
      elif [[ "$STATUS" == 403 || "$STATUS" == 404 ]]; then
        body_to_report 'CREATE RELEASE AT WORKFLOW COMMIT FAILED; RETRYING DEFAULT BRANCH' "$response"
        emit 'Retrying release creation without target_commitish so GitHub uses the repository default branch.'
        release_notes="Workflow-wide diagnostic logs. Repository: $REPO_FULL; run: $RUN_ID; attempt: $ATTEMPT; workflow: ${GITHUB_WORKFLOW:-unknown}; commit: ${GITHUB_SHA:-unknown}. Release tag target defaults to the repository default branch."
        if (( FALLBACK_USED )); then release_notes="$release_notes

### Release tag fallback

$FALLBACK_NOTICE

Requested tag: $TAG
Fallback release tag: $RUN_ID"; fi
        jq -n --arg tag "$RUN_ID" --arg name "Workflow logs — run $RUN_ID (attempt $ATTEMPT)" --arg body "$release_notes" '{tag_name:$tag,name:$name,body:$body,draft:false,prerelease:false,make_latest:"true"}' > "$body"
        curl_call "Create fallback release $RUN_ID on default branch" POST "$API/repos/$OWNER/$REPO/releases" "$response" api "$body" application/json
        if [[ "$STATUS" == 201 ]] && jq -e '.id and .upload_url' "$response" >/dev/null; then
          cp "$response" "$WORK/selected-release.json"; body_to_report 'CREATE RELEASE DEFAULT-BRANCH FALLBACK RESPONSE' "$response"
        else body_to_report 'CREATE RELEASE FALLBACK ERROR' "$response"; ERRORS=$((ERRORS+1)); return 1; fi
      else body_to_report 'CREATE RELEASE ERROR' "$response"; ERRORS=$((ERRORS+1)); return 1; fi
    else body_to_report 'RUN-ID RELEASE LOOKUP ERROR' "$LOOKUP_BODY"; ERRORS=$((ERRORS+1)); return 1; fi
  fi
  SELECTED_TAG="$selected"; RELEASE_ID="$(jq -r '.id' "$WORK/selected-release.json")"
  UPLOAD_URL="$(jq -r '.upload_url' "$WORK/selected-release.json" | sed 's/{?name,label}$//')"
  RELEASE_HTML="$(jq -r '.html_url // ""' "$WORK/selected-release.json")"
  emit "Selected release: tag=$SELECTED_TAG id=$RELEASE_ID url=$RELEASE_HTML"
}

publish_report() {
  local stamp short_sha base file suffix asset existing page assets="$WORK/assets.json"
  local upload_body="$WORK/upload.json" verify="$WORK/verify.json" size actual_size
  stamp="$(TZ=Asia/Kolkata date '+%Y%m%d-%H%M%S')"
  short_sha="${GITHUB_SHA:-unknown}"; short_sha="${short_sha:0:7}"
  base="${OWNER}_${REPO}_${RUN_ID}_${stamp}_${short_sha}"
  page=1; existing='[]'
  while :; do
    curl_call "List release assets page $page" GET "$API/repos/$OWNER/$REPO/releases/$RELEASE_ID/assets?per_page=100&page=$page" "$assets" api
    [[ "$STATUS" == 200 && "$CURL_RC" == 0 ]] || { body_to_report 'LIST ASSETS ERROR' "$assets"; ERRORS=$((ERRORS+1)); return 1; }
    existing="$(jq -s '.[0] + .[1]' <(printf '%s' "$existing") "$assets")"
    (( $(jq 'length' "$assets") < 100 )) && break
    page=$((page+1))
  done
  body_to_report 'CURRENT RELEASE ASSETS' "$assets"
  for file in "$VERBOSE_REPORT" "$ESSENTIAL_REPORT"; do
    local kind encoded endpoint snapshot
    if [[ "$file" == "$VERBOSE_REPORT" ]]; then kind=verbose; else kind=essential; fi
    # Freeze each report before measuring/uploading it. Console diagnostics must
    # never mutate the bytes being verified.
    snapshot="$WORK/upload-${kind}.log"
    cp "$file" "$snapshot"
    suffix=0; asset="${base}-${kind}.log"
    while jq -e --arg n "$asset" 'any(.[]; .name==$n)' <<< "$existing" >/dev/null; do suffix=$((suffix+1)); asset="${base}-${kind}-${suffix}.log"; done
    size="$(wc -c < "$snapshot" | tr -d ' ')"
    emit "Uploading $kind report: $asset ($size bytes)"
    encoded="$(jq -rn --arg n "$asset" '$n|@uri')"; endpoint="$UPLOAD_URL?name=$encoded"
    curl_call "Upload $kind report $asset" POST "$endpoint" "$upload_body" upload "$snapshot" 'text/plain; charset=utf-8'
    body_to_report "$kind REPORT UPLOAD RESPONSE" "$upload_body"
    [[ "$STATUS" == 201 && "$CURL_RC" == 0 ]] || { ERRORS=$((ERRORS+1)); return 1; }
    curl_call "Verify uploaded $kind report" GET "$API/repos/$OWNER/$REPO/releases/$RELEASE_ID" "$verify" api
    [[ "$STATUS" == 200 ]] || { body_to_report "$kind REPORT VERIFICATION ERROR" "$verify"; ERRORS=$((ERRORS+1)); return 1; }
    actual_size="$(jq -r --arg n "$asset" '.assets[]?|select(.name==$n)|.size' "$verify" | head -n1)"
    if [[ "$actual_size" != "$size" ]]; then emit "ERROR: $kind report size mismatch; expected=$size actual=${actual_size:-missing}"; ERRORS=$((ERRORS+1)); return 1; fi
    emit "VERIFIED: $asset ($actual_size bytes)"
    existing="$(jq -s '.[0] + [.[1].assets[]?]' <(printf '%s' "$existing") "$verify")"
  done
}

record_release_destination() {
  local result="$1" selected="${SELECTED_TAG:-}" release_id="${RELEASE_ID:-}" release_url="${RELEASE_HTML:-}" reason
  if [[ "$result" == selected ]]; then
    if (( FALLBACK_USED )); then
      reason="Requested tag $TAG was unavailable; selected the run-ID fallback."
    elif [[ -n "$TAG" ]]; then
      reason="Requested release tag was found and selected."
    else
      reason="No release tag was supplied; selected the workflow run-ID release."
    fi
    {
      printf 'RELEASE DESTINATION\n'
      printf 'Selected release tag: %s\n' "$selected"
      printf 'Release ID: %s\n' "$release_id"
      printf 'Release URL: %s\n' "${release_url:-unavailable}"
      printf 'Selection: %s\n\n' "$reason"
    } > "$WORK/release-destination.txt"
  else
    {
      printf 'RELEASE DESTINATION\n'
      printf 'Selected release: NONE\n'
      printf 'Reason: release selection failed; no report upload destination was selected.\n\n'
    } > "$WORK/release-destination.txt"
  fi
  # Prepend after collection and release selection, so both reports state the
  # actual destination before their job details and before being uploaded.
  for report_file in "$VERBOSE_REPORT" "$ESSENTIAL_REPORT"; do
    local combined="$WORK/prepend-$(basename "$report_file")"
    cat "$WORK/release-destination.txt" "$report_file" > "$combined"
    cat "$combined" > "$report_file"
  done
}

emit '================================================================'
emit 'GITHUB ACTIONS WORKFLOW-WIDE LOG COLLECTOR'
emit 'REPORT GUIDE'
emit '  1. Run metadata and automatic collector identity detection'
emit '  2. Workflow-job discovery (complete paginated API response)'
emit '  3. Numbered index of every job, including this collector'
emit '  4. Detailed job sections; completed step logs are nested under each job'
emit '  5. Collection summary and release publication'
emit '================================================================'
emit "Version: $VERSION"
emit "Log collection started: $(TZ=Asia/Kolkata date '+%Y-%m-%d %H:%M:%S IST')"
emit "Repository: $REPO_FULL"
emit "Workflow: ${GITHUB_WORKFLOW:-unknown}"
emit "Run ID: $RUN_ID | Attempt: $ATTEMPT"
emit "Commit: ${GITHUB_SHA:-unknown} | Ref: ${GITHUB_REF:-unknown} | Event: ${GITHUB_EVENT_NAME:-unknown}"
emit "Runner: ${RUNNER_NAME:-unknown} | OS: ${RUNNER_OS:-unknown} | Arch: ${RUNNER_ARCH:-unknown}"
emit "Collector job identity: automatic detection from unique runner metadata, with a single-active-job fallback"
emit "Requested release tag: ${TAG:-<none; run ID fallback>}"
emit "API: $API | Version: $API_VERSION"
emit "Verbose report: $VERBOSE_REPORT"; emit "Essential report: $ESSENTIAL_REPORT"
emit 'curl diagnostics: complete API GET traces and full curl verbose output for downloads and mutations; response headers and transfer metadata are captured.'
emit 'Verbose report includes complete collector diagnostics, HTTP traces, response headers/bodies, and unmodified downloaded job logs. Essential report contains run/job/step metadata, unmodified downloaded logs, and collection summary.'; emit 'No script-level redaction, masking, censorship, or content filtering is applied to captured diagnostics or downloaded log bodies.'

if fetch_jobs; then
  if ! process_jobs; then emit 'ERROR: Unexpected job-processing failure; continuing to publish partial report.'; ERRORS=$((ERRORS+1)); fi
else emit 'WARNING: Job discovery failed; continuing to publish diagnostics collected so far.'; fi

emit ''; emit '================ COLLECTION SUMMARY ================'
emit "Jobs discovered: $JOBS (collector included)"; emit "Job numbering: 1 through $JOBS (start-time order; no job removed from the total)"; emit "Collector job: $COLLECTOR_JOB_ID (job $COLLECTOR_JOB_INDEX of $JOBS)"; emit "Collector job log: deferred; this script does not retrieve its own log while running"; emit "Step log attempts: $ATTEMPTS"; emit "Step logs retrieved: $SUCCEEDED"; emit "Step log failures: $FAILED"; emit "Other jobs not completed yet: $INCOMPLETE_JOBS"; emit "Steps excluded (not completed/skipped): $SKIPPED"; emit "Whole-job fallbacks: $FALLBACKS"; emit "Step-log bytes: $BYTES"; emit "Other errors: $ERRORS"
emit "Log collection finished: $(TZ=Asia/Kolkata date '+%Y-%m-%d %H:%M:%S IST')"
{
  printf '\nCOLLECTION SUMMARY\n'
  printf 'Jobs discovered: %s (collector included)\nJob numbering: 1 through %s (start-time order; no job removed from the total)\nCollector job: %s (job %s of %s)\nCollector job log: deferred; this script does not retrieve its own log while running\nStep-log attempts: %s\nStep logs retrieved: %s\nStep log failures: %s\nOther jobs not completed yet: %s\nSteps skipped/excluded: %s\nWhole-job fallbacks: %s\nStep-log bytes: %s\nOther errors: %s\n' "$JOBS" "$JOBS" "$COLLECTOR_JOB_ID" "$COLLECTOR_JOB_INDEX" "$JOBS" "$ATTEMPTS" "$SUCCEEDED" "$FAILED" "$INCOMPLETE_JOBS" "$SKIPPED" "$FALLBACKS" "$BYTES" "$ERRORS"
  printf 'Log collection finished: %s\n' "$(TZ=Asia/Kolkata date '+%Y-%m-%d %H:%M:%S IST')"
} >> "$ESSENTIAL_REPORT"

if (( SELF_ID_ERROR )); then
  record_release_destination failed
  emit 'FATAL: refusing to publish reports because the collector job could not be identified safely.'
elif select_release; then
  record_release_destination selected
  publish_report || true
else
  record_release_destination failed
  emit 'ERROR: release selection failed; report remains available locally.'
fi

emit ''; emit '================ FINAL RESULT ================'
emit "Verbose report: $VERBOSE_REPORT"; emit "Essential report: $ESSENTIAL_REPORT"; emit "Jobs: $JOBS | Retrieved step logs: $SUCCEEDED/$ATTEMPTS | Failed step logs: $FAILED | Other errors: $ERRORS"
[[ -z "${RELEASE_HTML:-}" ]] || emit "Release: $RELEASE_HTML"
if (( ERRORS > 0 || FAILED > 0 )); then emit 'COLLECTOR RESULT: PARTIAL/FAILED'; exit 1; fi
emit 'COLLECTOR RESULT: SUCCESS'; exit 0
\n\t'
VERSION=0.5.2
API_VERSION="${GITHUB_API_VERSION:-2026-03-10}"
API="${GITHUB_API_URL:-https://api.github.com}"
RETRIES="${LOG_COLLECTOR_CURL_RETRIES:-3}"
RETRY_DELAY="${LOG_COLLECTOR_CURL_RETRY_DELAY:-2}"
STEP_RETRIES="${LOG_COLLECTOR_STEP_RETRIES:-3}"
STEP_DELAY="${LOG_COLLECTOR_STEP_RETRY_DELAY:-3}"
TAG=""; OUTPUT=""; TAG_SET=0

usage() {
  cat <<USAGE
GitHub Actions Workflow Log Collector v$VERSION
  $0 [OPTIONS] [TAG]
  $0 --tag TAG
  $0 -TAG

RELEASE TAG
  --tag TAG, -t TAG   Publish both reports to the specified existing GitHub
                      Release. If the tag does not exist, publish to a
                      release tagged with GITHUB_RUN_ID and record the
                      requested-tag fallback in the release notes.
  -TAG                Shorthand for --tag TAG. Example: -app-v1.2.0
  No tag               Use the GITHUB_RUN_ID release.

OTHER OPTIONS
  --output FILE, -o FILE
                      Also write the verbose report to FILE. The essential
                      report remains in the collector's temporary directory.
  --help, -h           Display this help and exit.

REQUIRED ENVIRONMENT
  GITHUB_REPOSITORY    Repository in owner/name form.
  GITHUB_RUN_ID        GitHub Actions workflow run ID.
  GH_TOKEN or
  GITHUB_TOKEN         Token with Actions: read and Contents: write access.

OPTIONAL ENVIRONMENT
  GITHUB_RUN_ATTEMPT   Run attempt number (defaults to 1).
  GITHUB_WORKFLOW      Workflow name included in report metadata.
  GITHUB_SHA           Commit SHA included in report metadata and release.
  GITHUB_REF           Git ref included in report metadata.
  GITHUB_EVENT_NAME    Trigger event included in report metadata.
  GITHUB_API_URL       GitHub API base URL (defaults to https://api.github.com).
  GITHUB_API_VERSION   REST API version (defaults to 2026-03-10).
  LOG_COLLECTOR_CURL_RETRIES
                       curl GET retry count (defaults to 3).
  LOG_COLLECTOR_CURL_RETRY_DELAY
                       Delay between curl retries in seconds (defaults to 2).
  LOG_COLLECTOR_STEP_RETRIES
                       Step-log download attempts (defaults to 3).
  LOG_COLLECTOR_STEP_RETRY_DELAY
                       Delay between step-log attempts in seconds (defaults to 3).

REPORTS
  Verbose report       Collector output, complete HTTP diagnostics, response
                       headers/bodies, and downloaded workflow logs.
  Essential report     Run/job/step metadata, downloaded workflow logs, and
                       the collection summary.
  Both reports are uploaded as assets to the selected GitHub Release.
  All timestamps are displayed in India Standard Time (IST).

BEHAVIOR
  Every job returned for this workflow-run attempt is listed and numbered,
  including the active collector job. This script does not attempt to retrieve
  its own log while running; the complete final log is available after the job
  finishes. Other jobs' completed step logs are retrieved in step-number order.
  The collector identifies itself from the active job and runner metadata; it
  does not assume that it is the last job. Downloaded log bodies are copied
  without modification. No script-level redaction, masking, or censorship is
  applied to captured HTTP diagnostics or downloaded log bodies.

EXAMPLES
  $0
  $0 --tag app-a1b2c3d
  $0 -app-a1b2c3d
  $0 --output ./workflow-logs.log --tag app-a1b2c3d

EXIT STATUS
  0  Collection and publication completed without reported log errors.
  1  Collection was partial/failed or publication reported an error.
  2  Invalid arguments, missing required environment, or missing dependency.
USAGE
}
while (($#)); do
  case "$1" in
    --tag|-t)
      [[ $# -ge 2 && -n "$2" ]] || { echo 'ERROR: --tag requires a non-empty value.' >&2; exit 2; }
      (( TAG_SET == 0 )) || { echo 'ERROR: specify the release tag only once.' >&2; exit 2; }
      TAG="$2"; TAG_SET=1; shift 2 ;;
    --output|-o)
      [[ $# -ge 2 && -n "$2" ]] || { echo 'ERROR: --output requires a non-empty path.' >&2; exit 2; }
      OUTPUT="$2"; shift 2 ;;
    --help|-h) usage; exit 0 ;;
    --*) echo "ERROR: unknown option: $1" >&2; usage >&2; exit 2 ;;
    -?*)
      (( TAG_SET == 0 )) || { echo 'ERROR: specify the release tag only once.' >&2; exit 2; }
      TAG="$(printf '%s' "$1" | cut -c2-)"
      [[ -n "$TAG" ]] || { echo 'ERROR: shorthand tag cannot be empty.' >&2; exit 2; }
      TAG_SET=1; shift ;;
    *)
      (( TAG_SET == 0 )) || { echo 'ERROR: specify the release tag only once.' >&2; exit 2; }
      TAG="$1"; TAG_SET=1; shift ;;
  esac
done

REPO_FULL="${GITHUB_REPOSITORY:-}"
RUN_ID="${GITHUB_RUN_ID:-}"
ATTEMPT="${GITHUB_RUN_ATTEMPT:-1}"
TOKEN="${GH_TOKEN:-${GITHUB_TOKEN:-}}"
[[ -n "$REPO_FULL" && -n "$RUN_ID" && -n "$TOKEN" ]] || {
  echo 'ERROR: GITHUB_REPOSITORY, GITHUB_RUN_ID, and GH_TOKEN/GITHUB_TOKEN are required.' >&2; exit 2;
}
command -v curl >/dev/null || { echo 'ERROR: curl is required' >&2; exit 2; }
command -v jq >/dev/null || { echo 'ERROR: jq is required' >&2; exit 2; }
OWNER="${REPO_FULL%%/*}"; REPO="${REPO_FULL#*/}"
[[ -n "$OWNER" && -n "$REPO" && "$OWNER" != "$REPO" ]] || { echo "Invalid GITHUB_REPOSITORY: $REPO_FULL" >&2; exit 2; }

TMP_ROOT="${RUNNER_TEMP:-${TMPDIR:-/tmp}}"
WORK="$(mktemp -d "$TMP_ROOT/log-collector-${RUN_ID}-${ATTEMPT}.XXXXXX")"
VERBOSE_REPORT="${OUTPUT:-$WORK/workflow-logs-${RUN_ID}-attempt-${ATTEMPT}-verbose.log}"
ESSENTIAL_REPORT="$WORK/workflow-logs-${RUN_ID}-attempt-${ATTEMPT}-essential.log"
REPORT="$VERBOSE_REPORT"
mkdir -p "$(dirname "$REPORT")"; : > "$VERBOSE_REPORT"; : > "$ESSENTIAL_REPORT"
JOBS_ARRAY="$WORK/jobs-array.json"; JOBS_JSON="$WORK/jobs.json"; printf '[]\n' > "$JOBS_ARRAY"
ERRORS=0; JOBS=0; ATTEMPTS=0; SUCCEEDED=0; FAILED=0; SKIPPED=0; BYTES=0; FALLBACKS=0; INCOMPLETE_JOBS=0; SELF_ID_ERROR=0; COLLECTOR_JOB_ID=""; COLLECTOR_JOB_INDEX=0
# Verbose captures the complete collector console stream and HTTP diagnostics.
# Essential receives only run/job/step metadata, unmodified downloaded logs,
# and the final collection summary.
log_stream() { tee -a "$VERBOSE_REPORT"; }
emit() { printf '%s\n' "$*" | tee -a "$VERBOSE_REPORT"; }
essential() { printf '%s\n' "$*" >> "$ESSENTIAL_REPORT"; }
body_to_report() {
  local title="$1" file="$2"; emit "----- $title -----"
  if [[ -s "$file" ]]; then cat "$file" | log_stream; printf '\n' | log_stream >/dev/null; else emit '[empty body]'; fi
  emit "----- END $title -----"
}
# Seed the essential report with identifying metadata. Step bodies are appended
# byte-for-byte later; only surrounding labels and metadata are added.
{
  printf 'WORKFLOW LOG COLLECTION\n'
  printf 'Repository: %s\n' "$REPO_FULL"
  printf 'Workflow/run name: %s\n' "${GITHUB_WORKFLOW:-unknown}"
  printf 'Run ID: %s\nAttempt: %s\n' "$RUN_ID" "$ATTEMPT"
  printf 'Commit: %s\nRef: %s\nEvent: %s\n' "${GITHUB_SHA:-unknown}" "${GITHUB_REF:-unknown}" "${GITHUB_EVENT_NAME:-unknown}"
  printf 'Log collection started: %s\n\n' "$(TZ=Asia/Kolkata date '+%Y-%m-%d %H:%M:%S IST')"
} >> "$ESSENTIAL_REPORT"

# HTTP diagnostics are emitted verbatim to verbose only. Downloaded step-log bodies are never transformed.

# curl_call LABEL METHOD URL BODY_FILE AUTH(api|upload|none) [REQUEST_FILE] [CONTENT_TYPE] [FOLLOW(0|1)]
# Globals: STATUS CURL_RC HEADERS BODY VERBOSE REDIRECTS TRANSFER_BYTES ELAPSED.
curl_call() {
  local label="$1" method="$2" url="$3" out="$4" auth="$5" req="${6:-}" ctype="${7:-}" follow="${8:-0}"
  local headers="$WORK/headers.$$.${RANDOM}" verbose="$WORK/verbose.$$.${RANDOM}" trace="$WORK/trace.$$.${RANDOM}" meta rc
  local -a args
  : > "$headers"; : > "$verbose"; : > "$trace"; : > "$out"
  args=(--silent --show-error --trace-time --connect-timeout 30 --max-time 600 --max-redirs 10
        --request "$method" --dump-header "$headers" --output "$out"
        --write-out $'\n__META__%{http_code}\t%{num_redirects}\t%{size_download}\t%{time_total}\n')
  [[ "$method" != GET ]] || args+=(--retry "$RETRIES" --retry-delay "$RETRY_DELAY" --retry-connrefused)
  [[ "$follow" != 1 ]] || args+=(--location)
  if [[ "$auth" == api || "$auth" == upload ]]; then
    args+=(--header "Authorization: Bearer $TOKEN" --header 'Accept: application/vnd.github+json' --header "X-GitHub-Api-Version: $API_VERSION")
  else args+=(--header 'Accept: */*'); fi
  [[ -z "$ctype" ]] || args+=(--header "Content-Type: $ctype")
  [[ -z "$req" ]] || args+=(--data-binary "@$req")
  # Record complete API request/response traces and full curl diagnostics for
  # downloads and mutations. Temporary download URLs are displayed in full.
  if [[ "$method" == GET && "$auth" == api ]]; then args+=(--trace-ascii "$trace" --trace-time --trace-ids)
  else args+=(--verbose); fi

  emit ''; emit "========== HTTP: $label =========="; emit "$method $url"
  emit 'curl: full --trace-ascii for API GETs; --verbose for downloads and mutations; --connect-timeout 30, --max-time 600, --max-redirs 10'
  [[ "$method" != GET ]] || emit "GET retry policy: $RETRIES retries; delay ${RETRY_DELAY}s; retry connection refused"
  if [[ "$auth" == api || "$auth" == upload ]]; then emit "Authorization: Bearer $TOKEN"; emit 'Accept: application/vnd.github+json'; emit "X-GitHub-Api-Version: $API_VERSION"; else emit 'Authorization: not sent to download host'; fi
  [[ -z "$ctype" ]] || emit "Content-Type: $ctype"
  if [[ -n "$req" ]]; then
    req_bytes="$(wc -c < "$req" | tr -d ' ')"
    emit "Request body: $req (${req_bytes} bytes)"
    [[ "$ctype" != application/json ]] || body_to_report 'JSON REQUEST BODY' "$req"
  fi

  set +e; meta="$(curl "${args[@]}" "$url" 2>"$verbose")"; rc=$?; set -e
  STATUS="$(printf '%s' "$meta" | sed -n 's/.*__META__\([0-9][0-9][0-9]\).*/\1/p' | tail -n1)"; STATUS="${STATUS:-000}"
  REDIRECTS="$(printf '%s' "$meta" | awk -F '\t' '/__META__/ {print $2}' | tail -n1)"; REDIRECTS="${REDIRECTS:-0}"
  TRANSFER_BYTES="$(printf '%s' "$meta" | awk -F '\t' '/__META__/ {print $3}' | tail -n1)"; TRANSFER_BYTES="${TRANSFER_BYTES:-0}"
  ELAPSED="$(printf '%s' "$meta" | awk -F '\t' '/__META__/ {print $4}' | tail -n1)"; ELAPSED="${ELAPSED:-unknown}"
  CURL_RC="$rc"; HEADERS="$headers"
  emit "curl exit=$CURL_RC HTTP=$STATUS redirects=$REDIRECTS bytes=$TRANSFER_BYTES seconds=$ELAPSED"
  if [[ -s "$trace" ]]; then
    emit '--- full curl protocol trace (complete, unmodified) ---'
    cat "$trace" | log_stream
    emit '--- end full curl protocol trace ---'
  else
    emit '--- curl verbose diagnostics (complete, unmodified) ---'
    cat "$verbose" | log_stream
  fi
  emit '--- response headers (complete, unmodified) ---'
  [[ ! -s "$headers" ]] || cat "$headers" | log_stream
  (( rc == 0 )) || { emit "WARNING: curl transport exit code $rc"; ERRORS=$((ERRORS+1)); }
}

location_from_headers() {
  awk 'tolower($1)=="location:" {$1=""; sub(/^[[:space:]]+/,""); sub(/\r$/,""); v=$0} END {if(v!="") print v}' "$1"
}

# GitHub's step/job log endpoints return 302. Fetch the Location separately so
# the API bearer token is never forwarded to the temporary blob-download host.
download_redirected_log() {
  local label="$1" endpoint="$2" dest="$3" api_body="$WORK/api-redirect-$RANDOM.body" loc
  curl_call "$label: request redirect" GET "$endpoint" "$api_body" api
  if [[ "$STATUS" == 200 ]]; then cp "$api_body" "$dest"; return 0; fi
  if [[ "$STATUS" != 302 ]]; then body_to_report "$label API ERROR BODY" "$api_body"; return 1; fi
  loc="$(location_from_headers "$HEADERS")"
  if [[ -z "$loc" ]]; then emit "ERROR: $label returned 302 without Location"; return 1; fi
  curl_call "$label: fetch temporary log URL" GET "$loc" "$dest" none '' '' 1
  [[ "$STATUS" == 200 && "$CURL_RC" == 0 ]] || { body_to_report "$label DOWNLOAD ERROR BODY" "$dest"; return 1; }
  return 0
}

download_step() {
  local jid="$1" number="$2" name="$3" dest url attempt bytes
  dest="$WORK/step-${jid}-${number}.log"
  url="$API/repos/$OWNER/$REPO/actions/jobs/$jid/steps/$number/logs"
  ATTEMPTS=$((ATTEMPTS+1))
  emit ''; emit "---------------- STEP $number: $name ----------------"
  for ((attempt=1; attempt<=STEP_RETRIES; attempt++)); do
    emit "Step-log attempt $attempt/$STEP_RETRIES"
    if download_redirected_log "Step log job=$jid step=$number" "$url" "$dest"; then break; fi
    if (( attempt < STEP_RETRIES )); then emit "Retrying in ${STEP_DELAY}s"; sleep "$STEP_DELAY"; fi
  done
  if [[ ! -s "$dest" ]] || grep -Eiq '<Error>|BlobNotFound|<Code>[^<]*(NotFound|Forbidden)' "$dest" 2>/dev/null; then
    emit "STEP LOG FAILED: job=$jid step=$number"; body_to_report 'FAILED STEP RESPONSE BODY' "$dest"; FAILED=$((FAILED+1)); return 1
  fi
  bytes="$(wc -c < "$dest" | tr -d ' ')"; BYTES=$((BYTES+bytes)); SUCCEEDED=$((SUCCEEDED+1))
  emit "Step log retrieved: $bytes bytes"; emit '========== BEGIN ACTUAL STEP LOG BODY (UNMODIFIED) =========='
  essential "----- BEGIN STEP LOG: job=$jid step=$number name=$name -----"
  cat "$dest" | tee -a "$VERBOSE_REPORT"
  cat "$dest" >> "$ESSENTIAL_REPORT"; printf '\n' >> "$ESSENTIAL_REPORT"
  printf '\n' | log_stream >/dev/null
  emit '========== END ACTUAL STEP LOG BODY (UNMODIFIED) =========='
  essential "----- END STEP LOG: job=$jid step=$number -----"
}

fetch_jobs() {
  local page=1 file count next
  emit ''; emit '========== DISCOVER WORKFLOW JOBS =========='
  emit "Repository=$REPO_FULL run=$RUN_ID attempt=$ATTEMPT"
  while :; do
    file="$WORK/jobs-page-$page.json"
    curl_call "List jobs for run attempt page $page" GET "$API/repos/$OWNER/$REPO/actions/runs/$RUN_ID/attempts/$ATTEMPT/jobs?per_page=100&page=$page" "$file" api
    if [[ "$STATUS" != 200 || "$CURL_RC" != 0 ]] || ! jq -e '.jobs|type=="array"' "$file" >/dev/null 2>&1; then
      emit "ERROR: jobs API failed on page $page"; body_to_report 'JOBS API ERROR BODY' "$file"; ERRORS=$((ERRORS+1)); return 1
    fi
    body_to_report "RAW JOBS API PAGE $page" "$file"
    next="$WORK/jobs-array-next.json"; jq -s '.[0] + .[1].jobs' "$JOBS_ARRAY" "$file" > "$next"; mv "$next" "$JOBS_ARRAY"
    count="$(jq '.jobs|length' "$file")"; emit "Jobs on page $page: $count"
    (( count < 100 )) && break
    page=$((page+1))
  done
  # Retain every job in the report. The collector's own live log cannot
  # be retrieved while this script is still executing.
  jq -n --slurpfile jobs "$JOBS_ARRAY" '{jobs:$jobs[0]}' > "$JOBS_JSON"
  JOBS="$(jq '.jobs|length' "$JOBS_JSON")"
  local active_count runner_count
  active_count="$(jq '[.jobs[] | select(.status=="in_progress")] | length' "$JOBS_JSON")"
  runner_count=0
  if [[ -n "${RUNNER_NAME:-}" ]]; then
    runner_count="$(jq --arg runner "$RUNNER_NAME" '[.jobs[] | select(.runner_name==$runner)] | length' "$JOBS_JSON")"
  fi

  # Prefer the unique runner assigned to this executing job. If runner
  # metadata is not uniquely available, fall back to a single in-progress
  # job. Never infer identity from job order or assume the collector is last.
  if [[ "$runner_count" == 1 ]]; then
    COLLECTOR_JOB_ID="$(jq -r --arg runner "$RUNNER_NAME" '.jobs[] | select(.runner_name==$runner) | .id' "$JOBS_JSON")"
    emit "Identified collector by unique runner name: $RUNNER_NAME (job $COLLECTOR_JOB_ID)"
  elif [[ "$active_count" == 1 ]]; then
    COLLECTOR_JOB_ID="$(jq -r '.jobs[] | select(.status=="in_progress") | .id' "$JOBS_JSON")"
    emit "Identified the only in-progress job as the collector: $COLLECTOR_JOB_ID"
  else
    emit "ERROR: cannot uniquely identify collector: active jobs=$active_count; jobs matching this runner=$runner_count."
    emit "The collector will not guess based on job order; refusing to omit or misidentify a job."
    SELF_ID_ERROR=1; ERRORS=$((ERRORS+1)); return 1
  fi
  emit "All workflow jobs retained for reporting: $JOBS (collector included)."
}

process_jobs() {
  local objfile job jid name status conclusion started completed n detail url step job_index=0 index=0 marker
  local ordered="$WORK/jobs-ordered.json"
  jq '.jobs |= sort_by([if .started_at then 0 else 1 end, (.started_at // ""), (.id|tostring)])' "$JOBS_JSON" > "$ordered"
  emit ''
  emit '================ JOB INDEX — ALL WORKFLOW JOBS ================'
  emit "Total jobs: $JOBS (collector included)"
  essential ''
  essential 'JOB INDEX — ALL WORKFLOW JOBS'
  essential "Total jobs: $JOBS (collector included)"
  while IFS= read -r job; do
    index=$((index+1))
    jid="$(jq -r '.id' <<< "$job")"
    name="$(jq -r '.name // "(unnamed job)"' <<< "$job")"
    status="$(jq -r '.status // "unknown"' <<< "$job")"
    conclusion="$(jq -r '.conclusion // "null"' <<< "$job")"
    marker=""
    if [[ "$jid" == "$COLLECTOR_JOB_ID" ]]; then marker=" [COLLECTOR — OWN LOG DEFERRED]"; COLLECTOR_JOB_INDEX="$index"; fi
    emit "$(printf '%02d' "$index")/$JOBS  $name | id=$jid | status=$status | conclusion=$conclusion$marker"
    essential "$(printf '%02d' "$index")/$JOBS  $name | id=$jid | status=$status | conclusion=$conclusion$marker"
  done < <(jq -c '.jobs[]' "$ordered")
  emit '================ END JOB INDEX ================'
  essential 'END JOB INDEX'
  while IFS= read -r objfile; do
    job_index=$((job_index+1))
    job="$(cat "$objfile")"; jid="$(jq -r '.id // empty' <<< "$job")"; name="$(jq -r '.name // "(unnamed job)"' <<< "$job")"
    status="$(jq -r '.status // "unknown"' <<< "$job")"; conclusion="$(jq -r '.conclusion // "null"' <<< "$job")"
    started="$(jq -r '.started_at // "unknown"' <<< "$job")"; completed="$(jq -r '.completed_at // "not completed"' <<< "$job")"
    n="$(jq '(.steps // [])|length' <<< "$job")"
    emit ''; emit '################################################################'
    emit "JOB $job_index OF $JOBS — $name"; emit "Job number: $job_index of $JOBS"; emit "Job ID: $jid"; emit "Status: $status"; emit "Conclusion: $conclusion"
    emit "Runner: $(jq -r '.runner_name // "unknown"' <<< "$job") (ID $(jq -r '.runner_id // "unknown"' <<< "$job"))"
    emit "Job started: $(TZ=Asia/Kolkata date -d "$started" "+%Y-%m-%d %H:%M:%S IST" 2>/dev/null || printf "%s" "$started")"; emit "Job completed: $(TZ=Asia/Kolkata date -d "$completed" "+%Y-%m-%d %H:%M:%S IST" 2>/dev/null || printf "%s" "$completed")"; emit "Step summaries: $n"
    essential "JOB $job_index OF $JOBS — $name | id=$jid | status=$status | conclusion=$conclusion"
    essential "Runner: $(jq -r '.runner_name // "unknown"' <<< "$job")"
    essential "Job started: $(TZ=Asia/Kolkata date -d "$started" "+%Y-%m-%d %H:%M:%S IST" 2>/dev/null || printf "%s" "$started")"
    essential "Job completed: $(TZ=Asia/Kolkata date -d "$completed" "+%Y-%m-%d %H:%M:%S IST" 2>/dev/null || printf "%s" "$completed")"
    [[ -n "$jid" ]] || { emit 'ERROR: job ID missing'; ERRORS=$((ERRORS+1)); continue; }
    if [[ "$jid" == "$COLLECTOR_JOB_ID" ]]; then
      emit ''
      emit 'THIS IS THE LOG-COLLECTOR JOB.'
      emit 'It is included in the workflow job count and numbering.'
      emit 'This script does not retrieve its own log while it is running; the complete final log is available only after the collector job finishes.'
      emit 'Other jobs are still processed normally, regardless of this job position.'
      essential '  THIS IS THE LOG-COLLECTOR JOB.'
      essential '  Included in total job count and numbering. This script does not retrieve its own log while running; the complete final log is available after the collector job finishes.'
      continue
    fi
    if [[ "$status" != completed ]]; then
      INCOMPLETE_JOBS=$((INCOMPLETE_JOBS+1))
      if (( n == 0 )); then
        emit "Job is not completed (status=$status); it remains listed and numbered, but no log is available to collect yet."
        essential "  Job not completed (status=$status); listed and numbered, no log retrieved yet."
        continue
      fi
    fi
    if (( n == 0 )); then
      detail="$WORK/job-$jid.json"; url="$API/repos/$OWNER/$REPO/actions/jobs/$jid"
      local detail_try
      for ((detail_try=1; detail_try<=3; detail_try++)); do
        emit "Step metadata fallback lookup for job $jid: attempt $detail_try/3"
        curl_call "Get individual job details $jid" GET "$url" "$detail" api
        if [[ "$STATUS" == 200 && "$CURL_RC" == 0 ]] && jq -e '.steps|type=="array"' "$detail" >/dev/null 2>&1; then
          job="$(cat "$detail")"; n="$(jq '(.steps // [])|length' <<< "$job")"
          if (( n > 0 )); then body_to_report "INDIVIDUAL JOB DETAILS $jid" "$detail"; break; fi
        fi
        (( detail_try == 3 )) || sleep 2
      done
    fi
    if (( n == 0 )); then
      if [[ "$status" == completed && "$conclusion" != skipped ]]; then
        FALLBACKS=$((FALLBACKS+1)); emit 'No step summaries: trying complete job-log fallback.'
        local fallback="$WORK/job-$jid-fallback.log"
        if download_redirected_log "Complete job log fallback job=$jid" "$API/repos/$OWNER/$REPO/actions/jobs/$jid/logs" "$fallback"; then
          emit '--------------- BEGIN ACTUAL COMPLETE JOB LOG (UNMODIFIED) ---------------'
          essential "----- BEGIN COMPLETE JOB LOG: job=$jid name=$name -----"
          cat "$fallback" | tee -a "$VERBOSE_REPORT"
          cat "$fallback" >> "$ESSENTIAL_REPORT"; printf '\n' >> "$ESSENTIAL_REPORT"
          emit '--------------- END ACTUAL COMPLETE JOB LOG (UNMODIFIED) ---------------'
          essential "----- END COMPLETE JOB LOG: job=$jid -----"
        else emit 'Complete job-log fallback failed.'; ERRORS=$((ERRORS+1)); fi
      elif [[ "$conclusion" == skipped ]]; then emit 'Job skipped; no job log expected.'
      else emit "No step summaries for non-completed job ($status); job log may not yet be available."; ERRORS=$((ERRORS+1)); fi
      continue
    fi
    local unfinished
    unfinished="$(jq '[.steps[]?|select(.status!="completed")]|length' <<< "$job")"
    if (( unfinished > 0 )); then emit "Not-yet-completed steps excluded: $unfinished (collector step/future/in-progress)."; SKIPPED=$((SKIPPED+unfinished)); fi
    while IFS= read -r step; do
      local sn sname sstatus sconclusion sstarted scompleted
      sn="$(jq -r '.number // empty' <<< "$step")"; sname="$(jq -r '.name // "(unnamed step)"' <<< "$step")"
      sstatus="$(jq -r '.status // "unknown"' <<< "$step")"; sconclusion="$(jq -r '.conclusion // "null"' <<< "$step")"
      sstarted="$(jq -r '.started_at // "unknown"' <<< "$step")"; scompleted="$(jq -r '.completed_at // "unknown"' <<< "$step")"
      emit ''; emit "STEP $sn: $sname"; emit "Number=$sn Status=$sstatus Conclusion=$sconclusion Step started=$(TZ=Asia/Kolkata date -d "$sstarted" "+%Y-%m-%d %H:%M:%S IST" 2>/dev/null || printf "%s" "$sstarted") Step completed=$(TZ=Asia/Kolkata date -d "$scompleted" "+%Y-%m-%d %H:%M:%S IST" 2>/dev/null || printf "%s" "$scompleted")"
      essential "  STEP $sn: $sname | status=$sstatus | conclusion=$sconclusion"
      essential "  Step started: $(TZ=Asia/Kolkata date -d "$sstarted" "+%Y-%m-%d %H:%M:%S IST" 2>/dev/null || printf "%s" "$sstarted")"
      essential "  Step completed: $(TZ=Asia/Kolkata date -d "$scompleted" "+%Y-%m-%d %H:%M:%S IST" 2>/dev/null || printf "%s" "$scompleted")"
      if [[ "$sconclusion" == skipped ]]; then emit 'Skipped step; no log expected.'; essential '  Step log skipped.'; SKIPPED=$((SKIPPED+1)); continue; fi
      [[ "$sn" =~ ^[0-9]+$ ]] || { emit 'ERROR: invalid step number'; FAILED=$((FAILED+1)); continue; }
      download_step "$jid" "$sn" "$sname" || true
    done < <(jq -c '(.steps//[])|map(select(.status=="completed"))|sort_by(.number)[]' <<< "$job")
  done < <(jq -c '.jobs[]' "$ordered" | while IFS= read -r j; do f="$WORK/job-object-$RANDOM.json"; printf '%s\n' "$j" > "$f"; printf '%s\n' "$f"; done)
}

release_lookup() {
  local tag="$1" encoded="$WORK/tag-$RANDOM.txt" response="$WORK/release-$RANDOM.json"
  jq -rn --arg t "$tag" '$t|@uri' > "$encoded"
  local escaped; escaped="$(cat "$encoded")"
  curl_call "Look up release tag $tag" GET "$API/repos/$OWNER/$REPO/releases/tags/$escaped" "$response" api
  LOOKUP_STATUS="$STATUS"; LOOKUP_RC="$CURL_RC"; LOOKUP_BODY="$response"
}

select_release() {
  local selected="$RUN_ID" fallback=1 id body="$WORK/release-request.json" response="$WORK/release-response.json"
  FALLBACK_USED=0
  FALLBACK_NOTICE="The requested release tag $TAG was unavailable; this report is being published to run-ID release tag $RUN_ID."
  if [[ -n "$TAG" ]]; then
    release_lookup "$TAG"
    if [[ "$LOOKUP_STATUS" == 200 ]] && jq -e '.id and .upload_url' "$LOOKUP_BODY" >/dev/null; then
      selected="$TAG"; fallback=0; cp "$LOOKUP_BODY" "$WORK/selected-release.json"; body_to_report 'REQUESTED RELEASE RESPONSE' "$LOOKUP_BODY"
    elif [[ "$LOOKUP_STATUS" == 404 && "$LOOKUP_RC" == 0 ]]; then
      body_to_report 'REQUESTED RELEASE NOT FOUND' "$LOOKUP_BODY"; emit "Requested tag $TAG is unavailable; using run-ID release tag $RUN_ID."; FALLBACK_USED=1
    else body_to_report 'REQUESTED RELEASE LOOKUP ERROR' "$LOOKUP_BODY"; ERRORS=$((ERRORS+1)); return 1; fi
  fi
  if (( fallback )); then
    release_lookup "$RUN_ID"
    if [[ "$LOOKUP_STATUS" == 200 ]] && jq -e '.id and .upload_url' "$LOOKUP_BODY" >/dev/null; then
      cp "$LOOKUP_BODY" "$WORK/selected-release.json"; id="$(jq -r '.id' "$LOOKUP_BODY")"; body_to_report 'RUN-ID RELEASE RESPONSE' "$LOOKUP_BODY"
      if (( FALLBACK_USED )); then
        release_notes="$(jq -r '.body // ""' "$LOOKUP_BODY")"
        if [[ "$release_notes" != *"$FALLBACK_NOTICE"* ]]; then
          release_notes="$release_notes

### Release tag fallback

$FALLBACK_NOTICE

Requested tag: $TAG
Fallback release tag: $RUN_ID"
        fi
        jq -n --arg body "$release_notes" '{body:$body,make_latest:"true"}' > "$body"
      else
        jq -n '{make_latest:"true"}' > "$body"
      fi
      curl_call 'Update run-ID release metadata' PATCH "$API/repos/$OWNER/$REPO/releases/$id" "$response" api "$body" application/json
      if [[ "$STATUS" == 200 ]]; then cp "$response" "$WORK/selected-release.json"; body_to_report 'SET LATEST RELEASE RESPONSE' "$response"; else body_to_report 'SET LATEST RELEASE ERROR' "$response"; ERRORS=$((ERRORS+1)); fi
    elif [[ "$LOOKUP_STATUS" == 404 && "$LOOKUP_RC" == 0 ]]; then
      body_to_report 'RUN-ID RELEASE NOT FOUND' "$LOOKUP_BODY"
      release_notes="Workflow-wide diagnostic logs. Repository: $REPO_FULL; run: $RUN_ID; attempt: $ATTEMPT; workflow: ${GITHUB_WORKFLOW:-unknown}; commit: ${GITHUB_SHA:-unknown}"
      if (( FALLBACK_USED )); then release_notes="$release_notes

### Release tag fallback

$FALLBACK_NOTICE

Requested tag: $TAG
Fallback release tag: $RUN_ID"; fi
      jq -n --arg tag "$RUN_ID" --arg name "Workflow logs — run $RUN_ID (attempt $ATTEMPT)" --arg body "$release_notes" --arg target "${GITHUB_SHA:-main}" '{tag_name:$tag,target_commitish:$target,name:$name,body:$body,draft:false,prerelease:false,make_latest:"true"}' > "$body"
      curl_call "Create fallback release $RUN_ID at workflow commit" POST "$API/repos/$OWNER/$REPO/releases" "$response" api "$body" application/json
      if [[ "$STATUS" == 201 ]] && jq -e '.id and .upload_url' "$response" >/dev/null; then
        cp "$response" "$WORK/selected-release.json"; body_to_report 'CREATE RELEASE RESPONSE' "$response"
      elif [[ "$STATUS" == 403 || "$STATUS" == 404 ]]; then
        body_to_report 'CREATE RELEASE AT WORKFLOW COMMIT FAILED; RETRYING DEFAULT BRANCH' "$response"
        emit 'Retrying release creation without target_commitish so GitHub uses the repository default branch.'
        release_notes="Workflow-wide diagnostic logs. Repository: $REPO_FULL; run: $RUN_ID; attempt: $ATTEMPT; workflow: ${GITHUB_WORKFLOW:-unknown}; commit: ${GITHUB_SHA:-unknown}. Release tag target defaults to the repository default branch."
        if (( FALLBACK_USED )); then release_notes="$release_notes

### Release tag fallback

$FALLBACK_NOTICE

Requested tag: $TAG
Fallback release tag: $RUN_ID"; fi
        jq -n --arg tag "$RUN_ID" --arg name "Workflow logs — run $RUN_ID (attempt $ATTEMPT)" --arg body "$release_notes" '{tag_name:$tag,name:$name,body:$body,draft:false,prerelease:false,make_latest:"true"}' > "$body"
        curl_call "Create fallback release $RUN_ID on default branch" POST "$API/repos/$OWNER/$REPO/releases" "$response" api "$body" application/json
        if [[ "$STATUS" == 201 ]] && jq -e '.id and .upload_url' "$response" >/dev/null; then
          cp "$response" "$WORK/selected-release.json"; body_to_report 'CREATE RELEASE DEFAULT-BRANCH FALLBACK RESPONSE' "$response"
        else body_to_report 'CREATE RELEASE FALLBACK ERROR' "$response"; ERRORS=$((ERRORS+1)); return 1; fi
      else body_to_report 'CREATE RELEASE ERROR' "$response"; ERRORS=$((ERRORS+1)); return 1; fi
    else body_to_report 'RUN-ID RELEASE LOOKUP ERROR' "$LOOKUP_BODY"; ERRORS=$((ERRORS+1)); return 1; fi
  fi
  SELECTED_TAG="$selected"; RELEASE_ID="$(jq -r '.id' "$WORK/selected-release.json")"
  UPLOAD_URL="$(jq -r '.upload_url' "$WORK/selected-release.json" | sed 's/{?name,label}$//')"
  RELEASE_HTML="$(jq -r '.html_url // ""' "$WORK/selected-release.json")"
  emit "Selected release: tag=$SELECTED_TAG id=$RELEASE_ID url=$RELEASE_HTML"
}

publish_report() {
  local stamp short_sha base file suffix asset existing page assets="$WORK/assets.json"
  local upload_body="$WORK/upload.json" verify="$WORK/verify.json" size actual_size
  stamp="$(TZ=Asia/Kolkata date '+%Y%m%d-%H%M%S')"
  short_sha="${GITHUB_SHA:-unknown}"; short_sha="${short_sha:0:7}"
  base="${OWNER}_${REPO}_${RUN_ID}_${stamp}_${short_sha}"
  page=1; existing='[]'
  while :; do
    curl_call "List release assets page $page" GET "$API/repos/$OWNER/$REPO/releases/$RELEASE_ID/assets?per_page=100&page=$page" "$assets" api
    [[ "$STATUS" == 200 && "$CURL_RC" == 0 ]] || { body_to_report 'LIST ASSETS ERROR' "$assets"; ERRORS=$((ERRORS+1)); return 1; }
    existing="$(jq -s '.[0] + .[1]' <(printf '%s' "$existing") "$assets")"
    (( $(jq 'length' "$assets") < 100 )) && break
    page=$((page+1))
  done
  body_to_report 'CURRENT RELEASE ASSETS' "$assets"
  for file in "$VERBOSE_REPORT" "$ESSENTIAL_REPORT"; do
    local kind encoded endpoint snapshot
    if [[ "$file" == "$VERBOSE_REPORT" ]]; then kind=verbose; else kind=essential; fi
    # Freeze each report before measuring/uploading it. Console diagnostics must
    # never mutate the bytes being verified.
    snapshot="$WORK/upload-${kind}.log"
    cp "$file" "$snapshot"
    suffix=0; asset="${base}-${kind}.log"
    while jq -e --arg n "$asset" 'any(.[]; .name==$n)' <<< "$existing" >/dev/null; do suffix=$((suffix+1)); asset="${base}-${kind}-${suffix}.log"; done
    size="$(wc -c < "$snapshot" | tr -d ' ')"
    emit "Uploading $kind report: $asset ($size bytes)"
    encoded="$(jq -rn --arg n "$asset" '$n|@uri')"; endpoint="$UPLOAD_URL?name=$encoded"
    curl_call "Upload $kind report $asset" POST "$endpoint" "$upload_body" upload "$snapshot" 'text/plain; charset=utf-8'
    body_to_report "$kind REPORT UPLOAD RESPONSE" "$upload_body"
    [[ "$STATUS" == 201 && "$CURL_RC" == 0 ]] || { ERRORS=$((ERRORS+1)); return 1; }
    curl_call "Verify uploaded $kind report" GET "$API/repos/$OWNER/$REPO/releases/$RELEASE_ID" "$verify" api
    [[ "$STATUS" == 200 ]] || { body_to_report "$kind REPORT VERIFICATION ERROR" "$verify"; ERRORS=$((ERRORS+1)); return 1; }
    actual_size="$(jq -r --arg n "$asset" '.assets[]?|select(.name==$n)|.size' "$verify" | head -n1)"
    if [[ "$actual_size" != "$size" ]]; then emit "ERROR: $kind report size mismatch; expected=$size actual=${actual_size:-missing}"; ERRORS=$((ERRORS+1)); return 1; fi
    emit "VERIFIED: $asset ($actual_size bytes)"
    existing="$(jq -s '.[0] + [.[1].assets[]?]' <(printf '%s' "$existing") "$verify")"
  done
}

record_release_destination() {
  local result="$1" selected="${SELECTED_TAG:-}" release_id="${RELEASE_ID:-}" release_url="${RELEASE_HTML:-}" reason
  if [[ "$result" == selected ]]; then
    if (( FALLBACK_USED )); then
      reason="Requested tag $TAG was unavailable; selected the run-ID fallback."
    elif [[ -n "$TAG" ]]; then
      reason="Requested release tag was found and selected."
    else
      reason="No release tag was supplied; selected the workflow run-ID release."
    fi
    {
      printf 'RELEASE DESTINATION\n'
      printf 'Selected release tag: %s\n' "$selected"
      printf 'Release ID: %s\n' "$release_id"
      printf 'Release URL: %s\n' "${release_url:-unavailable}"
      printf 'Selection: %s\n\n' "$reason"
    } > "$WORK/release-destination.txt"
  else
    {
      printf 'RELEASE DESTINATION\n'
      printf 'Selected release: NONE\n'
      printf 'Reason: release selection failed; no report upload destination was selected.\n\n'
    } > "$WORK/release-destination.txt"
  fi
  # Prepend after collection and release selection, so both reports state the
  # actual destination before their job details and before being uploaded.
  for report_file in "$VERBOSE_REPORT" "$ESSENTIAL_REPORT"; do
    local combined="$WORK/prepend-$(basename "$report_file")"
    cat "$WORK/release-destination.txt" "$report_file" > "$combined"
    cat "$combined" > "$report_file"
  done
}

emit '================================================================'
emit 'GITHUB ACTIONS WORKFLOW-WIDE LOG COLLECTOR'
emit 'REPORT GUIDE'
emit '  1. Run metadata and automatic collector identity detection'
emit '  2. Workflow-job discovery (complete paginated API response)'
emit '  3. Numbered index of every job, including this collector'
emit '  4. Detailed job sections; completed step logs are nested under each job'
emit '  5. Collection summary and release publication'
emit '================================================================'
emit "Version: $VERSION"
emit "Log collection started: $(TZ=Asia/Kolkata date '+%Y-%m-%d %H:%M:%S IST')"
emit "Repository: $REPO_FULL"
emit "Workflow: ${GITHUB_WORKFLOW:-unknown}"
emit "Run ID: $RUN_ID | Attempt: $ATTEMPT"
emit "Commit: ${GITHUB_SHA:-unknown} | Ref: ${GITHUB_REF:-unknown} | Event: ${GITHUB_EVENT_NAME:-unknown}"
emit "Runner: ${RUNNER_NAME:-unknown} | OS: ${RUNNER_OS:-unknown} | Arch: ${RUNNER_ARCH:-unknown}"
emit "Collector job identity: automatic detection from unique runner metadata, with a single-active-job fallback"
emit "Requested release tag: ${TAG:-<none; run ID fallback>}"
emit "API: $API | Version: $API_VERSION"
emit "Verbose report: $VERBOSE_REPORT"; emit "Essential report: $ESSENTIAL_REPORT"
emit 'curl diagnostics: complete API GET traces and full curl verbose output for downloads and mutations; response headers and transfer metadata are captured.'
emit 'Verbose report includes complete collector diagnostics, HTTP traces, response headers/bodies, and unmodified downloaded job logs. Essential report contains run/job/step metadata, unmodified downloaded logs, and collection summary.'; emit 'No script-level redaction, masking, censorship, or content filtering is applied to captured diagnostics or downloaded log bodies.'

if fetch_jobs; then
  if ! process_jobs; then emit 'ERROR: Unexpected job-processing failure; continuing to publish partial report.'; ERRORS=$((ERRORS+1)); fi
else emit 'WARNING: Job discovery failed; continuing to publish diagnostics collected so far.'; fi

emit ''; emit '================ COLLECTION SUMMARY ================'
emit "Jobs discovered: $JOBS (collector included)"; emit "Job numbering: 1 through $JOBS (start-time order; no job removed from the total)"; emit "Collector job: $COLLECTOR_JOB_ID (job $COLLECTOR_JOB_INDEX of $JOBS)"; emit "Collector job log: deferred; this script does not retrieve its own log while running"; emit "Step log attempts: $ATTEMPTS"; emit "Step logs retrieved: $SUCCEEDED"; emit "Step log failures: $FAILED"; emit "Other jobs not completed yet: $INCOMPLETE_JOBS"; emit "Steps excluded (not completed/skipped): $SKIPPED"; emit "Whole-job fallbacks: $FALLBACKS"; emit "Step-log bytes: $BYTES"; emit "Other errors: $ERRORS"
emit "Log collection finished: $(TZ=Asia/Kolkata date '+%Y-%m-%d %H:%M:%S IST')"
{
  printf '\nCOLLECTION SUMMARY\n'
  printf 'Jobs discovered: %s (collector included)\nJob numbering: 1 through %s (start-time order; no job removed from the total)\nCollector job: %s (job %s of %s)\nCollector job log: deferred; this script does not retrieve its own log while running\nStep-log attempts: %s\nStep logs retrieved: %s\nStep log failures: %s\nOther jobs not completed yet: %s\nSteps skipped/excluded: %s\nWhole-job fallbacks: %s\nStep-log bytes: %s\nOther errors: %s\n' "$JOBS" "$JOBS" "$COLLECTOR_JOB_ID" "$COLLECTOR_JOB_INDEX" "$JOBS" "$ATTEMPTS" "$SUCCEEDED" "$FAILED" "$INCOMPLETE_JOBS" "$SKIPPED" "$FALLBACKS" "$BYTES" "$ERRORS"
  printf 'Log collection finished: %s\n' "$(TZ=Asia/Kolkata date '+%Y-%m-%d %H:%M:%S IST')"
} >> "$ESSENTIAL_REPORT"

if (( SELF_ID_ERROR )); then
  record_release_destination failed
  emit 'FATAL: refusing to publish reports because the collector job could not be identified safely.'
elif select_release; then
  record_release_destination selected
  publish_report || true
else
  record_release_destination failed
  emit 'ERROR: release selection failed; report remains available locally.'
fi

emit ''; emit '================ FINAL RESULT ================'
emit "Verbose report: $VERBOSE_REPORT"; emit "Essential report: $ESSENTIAL_REPORT"; emit "Jobs: $JOBS | Retrieved step logs: $SUCCEEDED/$ATTEMPTS | Failed step logs: $FAILED | Other errors: $ERRORS"
[[ -z "${RELEASE_HTML:-}" ]] || emit "Release: $RELEASE_HTML"
if (( ERRORS > 0 || FAILED > 0 )); then emit 'COLLECTOR RESULT: PARTIAL/FAILED'; exit 1; fi
emit 'COLLECTOR RESULT: SUCCESS'; exit 0
\n\t'

# Catch unexpected failures that are not handled by the script's normal
# API/collection error paths. Always print to the Actions console; also append
# to the verbose report when it has already been initialized.
collector_unexpected_error() {
  local status="$1" line="$2" command="$3"
  trap - ERR
  printf 'FATAL: unexpected command failure (exit %s) at script line %s: %s\n' \
    "$status" "$line" "$command" >&2
  if [[ -n "${VERBOSE_REPORT:-}" ]]; then
    printf 'FATAL: unexpected command failure (exit %s) at script line %s: %s\n' \
      "$status" "$line" "$command" >> "$VERBOSE_REPORT" 2>/dev/null || true
  fi
  exit "$status"
}
trap 'collector_unexpected_error "$?" "$LINENO" "$BASH_COMMAND"' ERR

VERSION=0.5.2
API_VERSION="${GITHUB_API_VERSION:-2026-03-10}"
API="${GITHUB_API_URL:-https://api.github.com}"
RETRIES="${LOG_COLLECTOR_CURL_RETRIES:-3}"
RETRY_DELAY="${LOG_COLLECTOR_CURL_RETRY_DELAY:-2}"
STEP_RETRIES="${LOG_COLLECTOR_STEP_RETRIES:-3}"
STEP_DELAY="${LOG_COLLECTOR_STEP_RETRY_DELAY:-3}"
TAG=""; OUTPUT=""; TAG_SET=0

usage() {
  cat <<USAGE
GitHub Actions Workflow Log Collector v$VERSION
  $0 [OPTIONS] [TAG]
  $0 --tag TAG
  $0 -TAG

RELEASE TAG
  --tag TAG, -t TAG   Publish both reports to the specified existing GitHub
                      Release. If the tag does not exist, publish to a
                      release tagged with GITHUB_RUN_ID and record the
                      requested-tag fallback in the release notes.
  -TAG                Shorthand for --tag TAG. Example: -app-v1.2.0
  No tag               Use the GITHUB_RUN_ID release.

OTHER OPTIONS
  --output FILE, -o FILE
                      Also write the verbose report to FILE. The essential
                      report remains in the collector's temporary directory.
  --help, -h           Display this help and exit.

REQUIRED ENVIRONMENT
  GITHUB_REPOSITORY    Repository in owner/name form.
  GITHUB_RUN_ID        GitHub Actions workflow run ID.
  GH_TOKEN or
  GITHUB_TOKEN         Token with Actions: read and Contents: write access.

OPTIONAL ENVIRONMENT
  GITHUB_RUN_ATTEMPT   Run attempt number (defaults to 1).
  GITHUB_WORKFLOW      Workflow name included in report metadata.
  GITHUB_SHA           Commit SHA included in report metadata and release.
  GITHUB_REF           Git ref included in report metadata.
  GITHUB_EVENT_NAME    Trigger event included in report metadata.
  GITHUB_API_URL       GitHub API base URL (defaults to https://api.github.com).
  GITHUB_API_VERSION   REST API version (defaults to 2026-03-10).
  LOG_COLLECTOR_CURL_RETRIES
                       curl GET retry count (defaults to 3).
  LOG_COLLECTOR_CURL_RETRY_DELAY
                       Delay between curl retries in seconds (defaults to 2).
  LOG_COLLECTOR_STEP_RETRIES
                       Step-log download attempts (defaults to 3).
  LOG_COLLECTOR_STEP_RETRY_DELAY
                       Delay between step-log attempts in seconds (defaults to 3).

REPORTS
  Verbose report       Collector output, complete HTTP diagnostics, response
                       headers/bodies, and downloaded workflow logs.
  Essential report     Run/job/step metadata, downloaded workflow logs, and
                       the collection summary.
  Both reports are uploaded as assets to the selected GitHub Release.
  All timestamps are displayed in India Standard Time (IST).

BEHAVIOR
  Every job returned for this workflow-run attempt is listed and numbered,
  including the active collector job. This script does not attempt to retrieve
  its own log while running; the complete final log is available after the job
  finishes. Other jobs' completed step logs are retrieved in step-number order.
  The collector identifies itself from the active job and runner metadata; it
  does not assume that it is the last job. Downloaded log bodies are copied
  without modification. No script-level redaction, masking, or censorship is
  applied to captured HTTP diagnostics or downloaded log bodies.

EXAMPLES
  $0
  $0 --tag app-a1b2c3d
  $0 -app-a1b2c3d
  $0 --output ./workflow-logs.log --tag app-a1b2c3d

EXIT STATUS
  0  Collection and publication completed without reported log errors.
  1  Collection was partial/failed or publication reported an error.
  2  Invalid arguments, missing required environment, or missing dependency.
USAGE
}
while (($#)); do
  case "$1" in
    --tag|-t)
      [[ $# -ge 2 && -n "$2" ]] || { echo 'ERROR: --tag requires a non-empty value.' >&2; exit 2; }
      (( TAG_SET == 0 )) || { echo 'ERROR: specify the release tag only once.' >&2; exit 2; }
      TAG="$2"; TAG_SET=1; shift 2 ;;
    --output|-o)
      [[ $# -ge 2 && -n "$2" ]] || { echo 'ERROR: --output requires a non-empty path.' >&2; exit 2; }
      OUTPUT="$2"; shift 2 ;;
    --help|-h) usage; exit 0 ;;
    --*) echo "ERROR: unknown option: $1" >&2; usage >&2; exit 2 ;;
    -?*)
      (( TAG_SET == 0 )) || { echo 'ERROR: specify the release tag only once.' >&2; exit 2; }
      TAG="$(printf '%s' "$1" | cut -c2-)"
      [[ -n "$TAG" ]] || { echo 'ERROR: shorthand tag cannot be empty.' >&2; exit 2; }
      TAG_SET=1; shift ;;
    *)
      (( TAG_SET == 0 )) || { echo 'ERROR: specify the release tag only once.' >&2; exit 2; }
      TAG="$1"; TAG_SET=1; shift ;;
  esac
done

REPO_FULL="${GITHUB_REPOSITORY:-}"
RUN_ID="${GITHUB_RUN_ID:-}"
ATTEMPT="${GITHUB_RUN_ATTEMPT:-1}"
TOKEN="${GH_TOKEN:-${GITHUB_TOKEN:-}}"
[[ -n "$REPO_FULL" && -n "$RUN_ID" && -n "$TOKEN" ]] || {
  echo 'ERROR: GITHUB_REPOSITORY, GITHUB_RUN_ID, and GH_TOKEN/GITHUB_TOKEN are required.' >&2; exit 2;
}
command -v curl >/dev/null || { echo 'ERROR: curl is required' >&2; exit 2; }
command -v jq >/dev/null || { echo 'ERROR: jq is required' >&2; exit 2; }
OWNER="${REPO_FULL%%/*}"; REPO="${REPO_FULL#*/}"
[[ -n "$OWNER" && -n "$REPO" && "$OWNER" != "$REPO" ]] || { echo "Invalid GITHUB_REPOSITORY: $REPO_FULL" >&2; exit 2; }

TMP_ROOT="${RUNNER_TEMP:-${TMPDIR:-/tmp}}"
WORK="$(mktemp -d "$TMP_ROOT/log-collector-${RUN_ID}-${ATTEMPT}.XXXXXX")"
VERBOSE_REPORT="${OUTPUT:-$WORK/workflow-logs-${RUN_ID}-attempt-${ATTEMPT}-verbose.log}"
ESSENTIAL_REPORT="$WORK/workflow-logs-${RUN_ID}-attempt-${ATTEMPT}-essential.log"
REPORT="$VERBOSE_REPORT"
mkdir -p "$(dirname "$REPORT")"; : > "$VERBOSE_REPORT"; : > "$ESSENTIAL_REPORT"
JOBS_ARRAY="$WORK/jobs-array.json"; JOBS_JSON="$WORK/jobs.json"; printf '[]\n' > "$JOBS_ARRAY"
ERRORS=0; JOBS=0; ATTEMPTS=0; SUCCEEDED=0; FAILED=0; SKIPPED=0; BYTES=0; FALLBACKS=0; INCOMPLETE_JOBS=0; SELF_ID_ERROR=0; COLLECTOR_JOB_ID=""; COLLECTOR_JOB_INDEX=0
# Verbose captures the complete collector console stream and HTTP diagnostics.
# Essential receives only run/job/step metadata, unmodified downloaded logs,
# and the final collection summary.
log_stream() { tee -a "$VERBOSE_REPORT"; }
emit() { printf '%s\n' "$*" | tee -a "$VERBOSE_REPORT"; }
essential() { printf '%s\n' "$*" >> "$ESSENTIAL_REPORT"; }
body_to_report() {
  local title="$1" file="$2"; emit "----- $title -----"
  if [[ -s "$file" ]]; then cat "$file" | log_stream; printf '\n' | log_stream >/dev/null; else emit '[empty body]'; fi
  emit "----- END $title -----"
}
# Seed the essential report with identifying metadata. Step bodies are appended
# byte-for-byte later; only surrounding labels and metadata are added.
{
  printf 'WORKFLOW LOG COLLECTION\n'
  printf 'Repository: %s\n' "$REPO_FULL"
  printf 'Workflow/run name: %s\n' "${GITHUB_WORKFLOW:-unknown}"
  printf 'Run ID: %s\nAttempt: %s\n' "$RUN_ID" "$ATTEMPT"
  printf 'Commit: %s\nRef: %s\nEvent: %s\n' "${GITHUB_SHA:-unknown}" "${GITHUB_REF:-unknown}" "${GITHUB_EVENT_NAME:-unknown}"
  printf 'Log collection started: %s\n\n' "$(TZ=Asia/Kolkata date '+%Y-%m-%d %H:%M:%S IST')"
} >> "$ESSENTIAL_REPORT"

# HTTP diagnostics are emitted verbatim to verbose only. Downloaded step-log bodies are never transformed.

# curl_call LABEL METHOD URL BODY_FILE AUTH(api|upload|none) [REQUEST_FILE] [CONTENT_TYPE] [FOLLOW(0|1)]
# Globals: STATUS CURL_RC HEADERS BODY VERBOSE REDIRECTS TRANSFER_BYTES ELAPSED.
curl_call() {
  local label="$1" method="$2" url="$3" out="$4" auth="$5" req="${6:-}" ctype="${7:-}" follow="${8:-0}"
  local headers="$WORK/headers.$$.${RANDOM}" verbose="$WORK/verbose.$$.${RANDOM}" trace="$WORK/trace.$$.${RANDOM}" meta rc
  local -a args
  : > "$headers"; : > "$verbose"; : > "$trace"; : > "$out"
  args=(--silent --show-error --trace-time --connect-timeout 30 --max-time 600 --max-redirs 10
        --request "$method" --dump-header "$headers" --output "$out"
        --write-out $'\n__META__%{http_code}\t%{num_redirects}\t%{size_download}\t%{time_total}\n')
  [[ "$method" != GET ]] || args+=(--retry "$RETRIES" --retry-delay "$RETRY_DELAY" --retry-connrefused)
  [[ "$follow" != 1 ]] || args+=(--location)
  if [[ "$auth" == api || "$auth" == upload ]]; then
    args+=(--header "Authorization: Bearer $TOKEN" --header 'Accept: application/vnd.github+json' --header "X-GitHub-Api-Version: $API_VERSION")
  else args+=(--header 'Accept: */*'); fi
  [[ -z "$ctype" ]] || args+=(--header "Content-Type: $ctype")
  [[ -z "$req" ]] || args+=(--data-binary "@$req")
  # Record complete API request/response traces and full curl diagnostics for
  # downloads and mutations. Temporary download URLs are displayed in full.
  if [[ "$method" == GET && "$auth" == api ]]; then args+=(--trace-ascii "$trace" --trace-time --trace-ids)
  else args+=(--verbose); fi

  emit ''; emit "========== HTTP: $label =========="; emit "$method $url"
  emit 'curl: full --trace-ascii for API GETs; --verbose for downloads and mutations; --connect-timeout 30, --max-time 600, --max-redirs 10'
  [[ "$method" != GET ]] || emit "GET retry policy: $RETRIES retries; delay ${RETRY_DELAY}s; retry connection refused"
  if [[ "$auth" == api || "$auth" == upload ]]; then emit "Authorization: Bearer $TOKEN"; emit 'Accept: application/vnd.github+json'; emit "X-GitHub-Api-Version: $API_VERSION"; else emit 'Authorization: not sent to download host'; fi
  [[ -z "$ctype" ]] || emit "Content-Type: $ctype"
  if [[ -n "$req" ]]; then
    req_bytes="$(wc -c < "$req" | tr -d ' ')"
    emit "Request body: $req (${req_bytes} bytes)"
    [[ "$ctype" != application/json ]] || body_to_report 'JSON REQUEST BODY' "$req"
  fi

  set +e; meta="$(curl "${args[@]}" "$url" 2>"$verbose")"; rc=$?; set -e
  STATUS="$(printf '%s' "$meta" | sed -n 's/.*__META__\([0-9][0-9][0-9]\).*/\1/p' | tail -n1)"; STATUS="${STATUS:-000}"
  REDIRECTS="$(printf '%s' "$meta" | awk -F '\t' '/__META__/ {print $2}' | tail -n1)"; REDIRECTS="${REDIRECTS:-0}"
  TRANSFER_BYTES="$(printf '%s' "$meta" | awk -F '\t' '/__META__/ {print $3}' | tail -n1)"; TRANSFER_BYTES="${TRANSFER_BYTES:-0}"
  ELAPSED="$(printf '%s' "$meta" | awk -F '\t' '/__META__/ {print $4}' | tail -n1)"; ELAPSED="${ELAPSED:-unknown}"
  CURL_RC="$rc"; HEADERS="$headers"
  emit "curl exit=$CURL_RC HTTP=$STATUS redirects=$REDIRECTS bytes=$TRANSFER_BYTES seconds=$ELAPSED"
  if [[ -s "$trace" ]]; then
    emit '--- full curl protocol trace (complete, unmodified) ---'
    cat "$trace" | log_stream
    emit '--- end full curl protocol trace ---'
  else
    emit '--- curl verbose diagnostics (complete, unmodified) ---'
    cat "$verbose" | log_stream
  fi
  emit '--- response headers (complete, unmodified) ---'
  [[ ! -s "$headers" ]] || cat "$headers" | log_stream
  (( rc == 0 )) || { emit "WARNING: curl transport exit code $rc"; ERRORS=$((ERRORS+1)); }
}

location_from_headers() {
  awk 'tolower($1)=="location:" {$1=""; sub(/^[[:space:]]+/,""); sub(/\r$/,""); v=$0} END {if(v!="") print v}' "$1"
}

# GitHub's step/job log endpoints return 302. Fetch the Location separately so
# the API bearer token is never forwarded to the temporary blob-download host.
download_redirected_log() {
  local label="$1" endpoint="$2" dest="$3" api_body="$WORK/api-redirect-$RANDOM.body" loc
  curl_call "$label: request redirect" GET "$endpoint" "$api_body" api
  if [[ "$STATUS" == 200 ]]; then cp "$api_body" "$dest"; return 0; fi
  if [[ "$STATUS" != 302 ]]; then body_to_report "$label API ERROR BODY" "$api_body"; return 1; fi
  loc="$(location_from_headers "$HEADERS")"
  if [[ -z "$loc" ]]; then emit "ERROR: $label returned 302 without Location"; return 1; fi
  curl_call "$label: fetch temporary log URL" GET "$loc" "$dest" none '' '' 1
  [[ "$STATUS" == 200 && "$CURL_RC" == 0 ]] || { body_to_report "$label DOWNLOAD ERROR BODY" "$dest"; return 1; }
  return 0
}

download_step() {
  local jid="$1" number="$2" name="$3" dest url attempt bytes
  dest="$WORK/step-${jid}-${number}.log"
  url="$API/repos/$OWNER/$REPO/actions/jobs/$jid/steps/$number/logs"
  ATTEMPTS=$((ATTEMPTS+1))
  emit ''; emit "---------------- STEP $number: $name ----------------"
  for ((attempt=1; attempt<=STEP_RETRIES; attempt++)); do
    emit "Step-log attempt $attempt/$STEP_RETRIES"
    if download_redirected_log "Step log job=$jid step=$number" "$url" "$dest"; then break; fi
    if (( attempt < STEP_RETRIES )); then emit "Retrying in ${STEP_DELAY}s"; sleep "$STEP_DELAY"; fi
  done
  if [[ ! -s "$dest" ]] || grep -Eiq '<Error>|BlobNotFound|<Code>[^<]*(NotFound|Forbidden)' "$dest" 2>/dev/null; then
    emit "STEP LOG FAILED: job=$jid step=$number"; body_to_report 'FAILED STEP RESPONSE BODY' "$dest"; FAILED=$((FAILED+1)); return 1
  fi
  bytes="$(wc -c < "$dest" | tr -d ' ')"; BYTES=$((BYTES+bytes)); SUCCEEDED=$((SUCCEEDED+1))
  emit "Step log retrieved: $bytes bytes"; emit '========== BEGIN ACTUAL STEP LOG BODY (UNMODIFIED) =========='
  essential "----- BEGIN STEP LOG: job=$jid step=$number name=$name -----"
  cat "$dest" | tee -a "$VERBOSE_REPORT"
  cat "$dest" >> "$ESSENTIAL_REPORT"; printf '\n' >> "$ESSENTIAL_REPORT"
  printf '\n' | log_stream >/dev/null
  emit '========== END ACTUAL STEP LOG BODY (UNMODIFIED) =========='
  essential "----- END STEP LOG: job=$jid step=$number -----"
}

fetch_jobs() {
  local page=1 file count next
  emit ''; emit '========== DISCOVER WORKFLOW JOBS =========='
  emit "Repository=$REPO_FULL run=$RUN_ID attempt=$ATTEMPT"
  while :; do
    file="$WORK/jobs-page-$page.json"
    curl_call "List jobs for run attempt page $page" GET "$API/repos/$OWNER/$REPO/actions/runs/$RUN_ID/attempts/$ATTEMPT/jobs?per_page=100&page=$page" "$file" api
    if [[ "$STATUS" != 200 || "$CURL_RC" != 0 ]] || ! jq -e '.jobs|type=="array"' "$file" >/dev/null 2>&1; then
      emit "ERROR: jobs API failed on page $page"; body_to_report 'JOBS API ERROR BODY' "$file"; ERRORS=$((ERRORS+1)); return 1
    fi
    body_to_report "RAW JOBS API PAGE $page" "$file"
    next="$WORK/jobs-array-next.json"; jq -s '.[0] + .[1].jobs' "$JOBS_ARRAY" "$file" > "$next"; mv "$next" "$JOBS_ARRAY"
    count="$(jq '.jobs|length' "$file")"; emit "Jobs on page $page: $count"
    (( count < 100 )) && break
    page=$((page+1))
  done
  # Retain every job in the report. The collector's own live log cannot
  # be retrieved while this script is still executing.
  jq -n --slurpfile jobs "$JOBS_ARRAY" '{jobs:$jobs[0]}' > "$JOBS_JSON"
  JOBS="$(jq '.jobs|length' "$JOBS_JSON")"
  local active_count runner_count
  active_count="$(jq '[.jobs[] | select(.status=="in_progress")] | length' "$JOBS_JSON")"
  runner_count=0
  if [[ -n "${RUNNER_NAME:-}" ]]; then
    runner_count="$(jq --arg runner "$RUNNER_NAME" '[.jobs[] | select(.runner_name==$runner)] | length' "$JOBS_JSON")"
  fi

  # Prefer the unique runner assigned to this executing job. If runner
  # metadata is not uniquely available, fall back to a single in-progress
  # job. Never infer identity from job order or assume the collector is last.
  if [[ "$runner_count" == 1 ]]; then
    COLLECTOR_JOB_ID="$(jq -r --arg runner "$RUNNER_NAME" '.jobs[] | select(.runner_name==$runner) | .id' "$JOBS_JSON")"
    emit "Identified collector by unique runner name: $RUNNER_NAME (job $COLLECTOR_JOB_ID)"
  elif [[ "$active_count" == 1 ]]; then
    COLLECTOR_JOB_ID="$(jq -r '.jobs[] | select(.status=="in_progress") | .id' "$JOBS_JSON")"
    emit "Identified the only in-progress job as the collector: $COLLECTOR_JOB_ID"
  else
    emit "ERROR: cannot uniquely identify collector: active jobs=$active_count; jobs matching this runner=$runner_count."
    emit "The collector will not guess based on job order; refusing to omit or misidentify a job."
    SELF_ID_ERROR=1; ERRORS=$((ERRORS+1)); return 1
  fi
  emit "All workflow jobs retained for reporting: $JOBS (collector included)."
}

process_jobs() {
  local objfile job jid name status conclusion started completed n detail url step job_index=0 index=0 marker
  local ordered="$WORK/jobs-ordered.json"
  jq '.jobs |= sort_by([if .started_at then 0 else 1 end, (.started_at // ""), (.id|tostring)])' "$JOBS_JSON" > "$ordered"
  emit ''
  emit '================ JOB INDEX — ALL WORKFLOW JOBS ================'
  emit "Total jobs: $JOBS (collector included)"
  essential ''
  essential 'JOB INDEX — ALL WORKFLOW JOBS'
  essential "Total jobs: $JOBS (collector included)"
  while IFS= read -r job; do
    index=$((index+1))
    jid="$(jq -r '.id' <<< "$job")"
    name="$(jq -r '.name // "(unnamed job)"' <<< "$job")"
    status="$(jq -r '.status // "unknown"' <<< "$job")"
    conclusion="$(jq -r '.conclusion // "null"' <<< "$job")"
    marker=""
    if [[ "$jid" == "$COLLECTOR_JOB_ID" ]]; then marker=" [COLLECTOR — OWN LOG DEFERRED]"; COLLECTOR_JOB_INDEX="$index"; fi
    emit "$(printf '%02d' "$index")/$JOBS  $name | id=$jid | status=$status | conclusion=$conclusion$marker"
    essential "$(printf '%02d' "$index")/$JOBS  $name | id=$jid | status=$status | conclusion=$conclusion$marker"
  done < <(jq -c '.jobs[]' "$ordered")
  emit '================ END JOB INDEX ================'
  essential 'END JOB INDEX'
  while IFS= read -r objfile; do
    job_index=$((job_index+1))
    job="$(cat "$objfile")"; jid="$(jq -r '.id // empty' <<< "$job")"; name="$(jq -r '.name // "(unnamed job)"' <<< "$job")"
    status="$(jq -r '.status // "unknown"' <<< "$job")"; conclusion="$(jq -r '.conclusion // "null"' <<< "$job")"
    started="$(jq -r '.started_at // "unknown"' <<< "$job")"; completed="$(jq -r '.completed_at // "not completed"' <<< "$job")"
    n="$(jq '(.steps // [])|length' <<< "$job")"
    emit ''; emit '################################################################'
    emit "JOB $job_index OF $JOBS — $name"; emit "Job number: $job_index of $JOBS"; emit "Job ID: $jid"; emit "Status: $status"; emit "Conclusion: $conclusion"
    emit "Runner: $(jq -r '.runner_name // "unknown"' <<< "$job") (ID $(jq -r '.runner_id // "unknown"' <<< "$job"))"
    emit "Job started: $(TZ=Asia/Kolkata date -d "$started" "+%Y-%m-%d %H:%M:%S IST" 2>/dev/null || printf "%s" "$started")"; emit "Job completed: $(TZ=Asia/Kolkata date -d "$completed" "+%Y-%m-%d %H:%M:%S IST" 2>/dev/null || printf "%s" "$completed")"; emit "Step summaries: $n"
    essential "JOB $job_index OF $JOBS — $name | id=$jid | status=$status | conclusion=$conclusion"
    essential "Runner: $(jq -r '.runner_name // "unknown"' <<< "$job")"
    essential "Job started: $(TZ=Asia/Kolkata date -d "$started" "+%Y-%m-%d %H:%M:%S IST" 2>/dev/null || printf "%s" "$started")"
    essential "Job completed: $(TZ=Asia/Kolkata date -d "$completed" "+%Y-%m-%d %H:%M:%S IST" 2>/dev/null || printf "%s" "$completed")"
    [[ -n "$jid" ]] || { emit 'ERROR: job ID missing'; ERRORS=$((ERRORS+1)); continue; }
    if [[ "$jid" == "$COLLECTOR_JOB_ID" ]]; then
      emit ''
      emit 'THIS IS THE LOG-COLLECTOR JOB.'
      emit 'It is included in the workflow job count and numbering.'
      emit 'This script does not retrieve its own log while it is running; the complete final log is available only after the collector job finishes.'
      emit 'Other jobs are still processed normally, regardless of this job position.'
      essential '  THIS IS THE LOG-COLLECTOR JOB.'
      essential '  Included in total job count and numbering. This script does not retrieve its own log while running; the complete final log is available after the collector job finishes.'
      continue
    fi
    if [[ "$status" != completed ]]; then
      INCOMPLETE_JOBS=$((INCOMPLETE_JOBS+1))
      if (( n == 0 )); then
        emit "Job is not completed (status=$status); it remains listed and numbered, but no log is available to collect yet."
        essential "  Job not completed (status=$status); listed and numbered, no log retrieved yet."
        continue
      fi
    fi
    if (( n == 0 )); then
      detail="$WORK/job-$jid.json"; url="$API/repos/$OWNER/$REPO/actions/jobs/$jid"
      local detail_try
      for ((detail_try=1; detail_try<=3; detail_try++)); do
        emit "Step metadata fallback lookup for job $jid: attempt $detail_try/3"
        curl_call "Get individual job details $jid" GET "$url" "$detail" api
        if [[ "$STATUS" == 200 && "$CURL_RC" == 0 ]] && jq -e '.steps|type=="array"' "$detail" >/dev/null 2>&1; then
          job="$(cat "$detail")"; n="$(jq '(.steps // [])|length' <<< "$job")"
          if (( n > 0 )); then body_to_report "INDIVIDUAL JOB DETAILS $jid" "$detail"; break; fi
        fi
        (( detail_try == 3 )) || sleep 2
      done
    fi
    if (( n == 0 )); then
      if [[ "$status" == completed && "$conclusion" != skipped ]]; then
        FALLBACKS=$((FALLBACKS+1)); emit 'No step summaries: trying complete job-log fallback.'
        local fallback="$WORK/job-$jid-fallback.log"
        if download_redirected_log "Complete job log fallback job=$jid" "$API/repos/$OWNER/$REPO/actions/jobs/$jid/logs" "$fallback"; then
          emit '--------------- BEGIN ACTUAL COMPLETE JOB LOG (UNMODIFIED) ---------------'
          essential "----- BEGIN COMPLETE JOB LOG: job=$jid name=$name -----"
          cat "$fallback" | tee -a "$VERBOSE_REPORT"
          cat "$fallback" >> "$ESSENTIAL_REPORT"; printf '\n' >> "$ESSENTIAL_REPORT"
          emit '--------------- END ACTUAL COMPLETE JOB LOG (UNMODIFIED) ---------------'
          essential "----- END COMPLETE JOB LOG: job=$jid -----"
        else emit 'Complete job-log fallback failed.'; ERRORS=$((ERRORS+1)); fi
      elif [[ "$conclusion" == skipped ]]; then emit 'Job skipped; no job log expected.'
      else emit "No step summaries for non-completed job ($status); job log may not yet be available."; ERRORS=$((ERRORS+1)); fi
      continue
    fi
    local unfinished
    unfinished="$(jq '[.steps[]?|select(.status!="completed")]|length' <<< "$job")"
    if (( unfinished > 0 )); then emit "Not-yet-completed steps excluded: $unfinished (collector step/future/in-progress)."; SKIPPED=$((SKIPPED+unfinished)); fi
    while IFS= read -r step; do
      local sn sname sstatus sconclusion sstarted scompleted
      sn="$(jq -r '.number // empty' <<< "$step")"; sname="$(jq -r '.name // "(unnamed step)"' <<< "$step")"
      sstatus="$(jq -r '.status // "unknown"' <<< "$step")"; sconclusion="$(jq -r '.conclusion // "null"' <<< "$step")"
      sstarted="$(jq -r '.started_at // "unknown"' <<< "$step")"; scompleted="$(jq -r '.completed_at // "unknown"' <<< "$step")"
      emit ''; emit "STEP $sn: $sname"; emit "Number=$sn Status=$sstatus Conclusion=$sconclusion Step started=$(TZ=Asia/Kolkata date -d "$sstarted" "+%Y-%m-%d %H:%M:%S IST" 2>/dev/null || printf "%s" "$sstarted") Step completed=$(TZ=Asia/Kolkata date -d "$scompleted" "+%Y-%m-%d %H:%M:%S IST" 2>/dev/null || printf "%s" "$scompleted")"
      essential "  STEP $sn: $sname | status=$sstatus | conclusion=$sconclusion"
      essential "  Step started: $(TZ=Asia/Kolkata date -d "$sstarted" "+%Y-%m-%d %H:%M:%S IST" 2>/dev/null || printf "%s" "$sstarted")"
      essential "  Step completed: $(TZ=Asia/Kolkata date -d "$scompleted" "+%Y-%m-%d %H:%M:%S IST" 2>/dev/null || printf "%s" "$scompleted")"
      if [[ "$sconclusion" == skipped ]]; then emit 'Skipped step; no log expected.'; essential '  Step log skipped.'; SKIPPED=$((SKIPPED+1)); continue; fi
      [[ "$sn" =~ ^[0-9]+$ ]] || { emit 'ERROR: invalid step number'; FAILED=$((FAILED+1)); continue; }
      download_step "$jid" "$sn" "$sname" || true
    done < <(jq -c '(.steps//[])|map(select(.status=="completed"))|sort_by(.number)[]' <<< "$job")
  done < <(jq -c '.jobs[]' "$ordered" | while IFS= read -r j; do f="$WORK/job-object-$RANDOM.json"; printf '%s\n' "$j" > "$f"; printf '%s\n' "$f"; done)
}

release_lookup() {
  local tag="$1" encoded="$WORK/tag-$RANDOM.txt" response="$WORK/release-$RANDOM.json"
  jq -rn --arg t "$tag" '$t|@uri' > "$encoded"
  local escaped; escaped="$(cat "$encoded")"
  curl_call "Look up release tag $tag" GET "$API/repos/$OWNER/$REPO/releases/tags/$escaped" "$response" api
  LOOKUP_STATUS="$STATUS"; LOOKUP_RC="$CURL_RC"; LOOKUP_BODY="$response"
}

select_release() {
  local selected="$RUN_ID" fallback=1 id body="$WORK/release-request.json" response="$WORK/release-response.json"
  FALLBACK_USED=0
  FALLBACK_NOTICE="The requested release tag $TAG was unavailable; this report is being published to run-ID release tag $RUN_ID."
  if [[ -n "$TAG" ]]; then
    release_lookup "$TAG"
    if [[ "$LOOKUP_STATUS" == 200 ]] && jq -e '.id and .upload_url' "$LOOKUP_BODY" >/dev/null; then
      selected="$TAG"; fallback=0; cp "$LOOKUP_BODY" "$WORK/selected-release.json"; body_to_report 'REQUESTED RELEASE RESPONSE' "$LOOKUP_BODY"
    elif [[ "$LOOKUP_STATUS" == 404 && "$LOOKUP_RC" == 0 ]]; then
      body_to_report 'REQUESTED RELEASE NOT FOUND' "$LOOKUP_BODY"; emit "Requested tag $TAG is unavailable; using run-ID release tag $RUN_ID."; FALLBACK_USED=1
    else body_to_report 'REQUESTED RELEASE LOOKUP ERROR' "$LOOKUP_BODY"; ERRORS=$((ERRORS+1)); return 1; fi
  fi
  if (( fallback )); then
    release_lookup "$RUN_ID"
    if [[ "$LOOKUP_STATUS" == 200 ]] && jq -e '.id and .upload_url' "$LOOKUP_BODY" >/dev/null; then
      cp "$LOOKUP_BODY" "$WORK/selected-release.json"; id="$(jq -r '.id' "$LOOKUP_BODY")"; body_to_report 'RUN-ID RELEASE RESPONSE' "$LOOKUP_BODY"
      if (( FALLBACK_USED )); then
        release_notes="$(jq -r '.body // ""' "$LOOKUP_BODY")"
        if [[ "$release_notes" != *"$FALLBACK_NOTICE"* ]]; then
          release_notes="$release_notes

### Release tag fallback

$FALLBACK_NOTICE

Requested tag: $TAG
Fallback release tag: $RUN_ID"
        fi
        jq -n --arg body "$release_notes" '{body:$body,make_latest:"true"}' > "$body"
      else
        jq -n '{make_latest:"true"}' > "$body"
      fi
      curl_call 'Update run-ID release metadata' PATCH "$API/repos/$OWNER/$REPO/releases/$id" "$response" api "$body" application/json
      if [[ "$STATUS" == 200 ]]; then cp "$response" "$WORK/selected-release.json"; body_to_report 'SET LATEST RELEASE RESPONSE' "$response"; else body_to_report 'SET LATEST RELEASE ERROR' "$response"; ERRORS=$((ERRORS+1)); fi
    elif [[ "$LOOKUP_STATUS" == 404 && "$LOOKUP_RC" == 0 ]]; then
      body_to_report 'RUN-ID RELEASE NOT FOUND' "$LOOKUP_BODY"
      release_notes="Workflow-wide diagnostic logs. Repository: $REPO_FULL; run: $RUN_ID; attempt: $ATTEMPT; workflow: ${GITHUB_WORKFLOW:-unknown}; commit: ${GITHUB_SHA:-unknown}"
      if (( FALLBACK_USED )); then release_notes="$release_notes

### Release tag fallback

$FALLBACK_NOTICE

Requested tag: $TAG
Fallback release tag: $RUN_ID"; fi
      jq -n --arg tag "$RUN_ID" --arg name "Workflow logs — run $RUN_ID (attempt $ATTEMPT)" --arg body "$release_notes" --arg target "${GITHUB_SHA:-main}" '{tag_name:$tag,target_commitish:$target,name:$name,body:$body,draft:false,prerelease:false,make_latest:"true"}' > "$body"
      curl_call "Create fallback release $RUN_ID at workflow commit" POST "$API/repos/$OWNER/$REPO/releases" "$response" api "$body" application/json
      if [[ "$STATUS" == 201 ]] && jq -e '.id and .upload_url' "$response" >/dev/null; then
        cp "$response" "$WORK/selected-release.json"; body_to_report 'CREATE RELEASE RESPONSE' "$response"
      elif [[ "$STATUS" == 403 || "$STATUS" == 404 ]]; then
        body_to_report 'CREATE RELEASE AT WORKFLOW COMMIT FAILED; RETRYING DEFAULT BRANCH' "$response"
        emit 'Retrying release creation without target_commitish so GitHub uses the repository default branch.'
        release_notes="Workflow-wide diagnostic logs. Repository: $REPO_FULL; run: $RUN_ID; attempt: $ATTEMPT; workflow: ${GITHUB_WORKFLOW:-unknown}; commit: ${GITHUB_SHA:-unknown}. Release tag target defaults to the repository default branch."
        if (( FALLBACK_USED )); then release_notes="$release_notes

### Release tag fallback

$FALLBACK_NOTICE

Requested tag: $TAG
Fallback release tag: $RUN_ID"; fi
        jq -n --arg tag "$RUN_ID" --arg name "Workflow logs — run $RUN_ID (attempt $ATTEMPT)" --arg body "$release_notes" '{tag_name:$tag,name:$name,body:$body,draft:false,prerelease:false,make_latest:"true"}' > "$body"
        curl_call "Create fallback release $RUN_ID on default branch" POST "$API/repos/$OWNER/$REPO/releases" "$response" api "$body" application/json
        if [[ "$STATUS" == 201 ]] && jq -e '.id and .upload_url' "$response" >/dev/null; then
          cp "$response" "$WORK/selected-release.json"; body_to_report 'CREATE RELEASE DEFAULT-BRANCH FALLBACK RESPONSE' "$response"
        else body_to_report 'CREATE RELEASE FALLBACK ERROR' "$response"; ERRORS=$((ERRORS+1)); return 1; fi
      else body_to_report 'CREATE RELEASE ERROR' "$response"; ERRORS=$((ERRORS+1)); return 1; fi
    else body_to_report 'RUN-ID RELEASE LOOKUP ERROR' "$LOOKUP_BODY"; ERRORS=$((ERRORS+1)); return 1; fi
  fi
  SELECTED_TAG="$selected"; RELEASE_ID="$(jq -r '.id' "$WORK/selected-release.json")"
  UPLOAD_URL="$(jq -r '.upload_url' "$WORK/selected-release.json" | sed 's/{?name,label}$//')"
  RELEASE_HTML="$(jq -r '.html_url // ""' "$WORK/selected-release.json")"
  emit "Selected release: tag=$SELECTED_TAG id=$RELEASE_ID url=$RELEASE_HTML"
}

publish_report() {
  local stamp short_sha base file suffix asset existing page assets="$WORK/assets.json"
  local upload_body="$WORK/upload.json" verify="$WORK/verify.json" size actual_size
  stamp="$(TZ=Asia/Kolkata date '+%Y%m%d-%H%M%S')"
  short_sha="${GITHUB_SHA:-unknown}"; short_sha="${short_sha:0:7}"
  base="${OWNER}_${REPO}_${RUN_ID}_${stamp}_${short_sha}"
  page=1; existing='[]'
  while :; do
    curl_call "List release assets page $page" GET "$API/repos/$OWNER/$REPO/releases/$RELEASE_ID/assets?per_page=100&page=$page" "$assets" api
    [[ "$STATUS" == 200 && "$CURL_RC" == 0 ]] || { body_to_report 'LIST ASSETS ERROR' "$assets"; ERRORS=$((ERRORS+1)); return 1; }
    existing="$(jq -s '.[0] + .[1]' <(printf '%s' "$existing") "$assets")"
    (( $(jq 'length' "$assets") < 100 )) && break
    page=$((page+1))
  done
  body_to_report 'CURRENT RELEASE ASSETS' "$assets"
  for file in "$VERBOSE_REPORT" "$ESSENTIAL_REPORT"; do
    local kind encoded endpoint snapshot
    if [[ "$file" == "$VERBOSE_REPORT" ]]; then kind=verbose; else kind=essential; fi
    # Freeze each report before measuring/uploading it. Console diagnostics must
    # never mutate the bytes being verified.
    snapshot="$WORK/upload-${kind}.log"
    cp "$file" "$snapshot"
    suffix=0; asset="${base}-${kind}.log"
    while jq -e --arg n "$asset" 'any(.[]; .name==$n)' <<< "$existing" >/dev/null; do suffix=$((suffix+1)); asset="${base}-${kind}-${suffix}.log"; done
    size="$(wc -c < "$snapshot" | tr -d ' ')"
    emit "Uploading $kind report: $asset ($size bytes)"
    encoded="$(jq -rn --arg n "$asset" '$n|@uri')"; endpoint="$UPLOAD_URL?name=$encoded"
    curl_call "Upload $kind report $asset" POST "$endpoint" "$upload_body" upload "$snapshot" 'text/plain; charset=utf-8'
    body_to_report "$kind REPORT UPLOAD RESPONSE" "$upload_body"
    [[ "$STATUS" == 201 && "$CURL_RC" == 0 ]] || { ERRORS=$((ERRORS+1)); return 1; }
    curl_call "Verify uploaded $kind report" GET "$API/repos/$OWNER/$REPO/releases/$RELEASE_ID" "$verify" api
    [[ "$STATUS" == 200 ]] || { body_to_report "$kind REPORT VERIFICATION ERROR" "$verify"; ERRORS=$((ERRORS+1)); return 1; }
    actual_size="$(jq -r --arg n "$asset" '.assets[]?|select(.name==$n)|.size' "$verify" | head -n1)"
    if [[ "$actual_size" != "$size" ]]; then emit "ERROR: $kind report size mismatch; expected=$size actual=${actual_size:-missing}"; ERRORS=$((ERRORS+1)); return 1; fi
    emit "VERIFIED: $asset ($actual_size bytes)"
    existing="$(jq -s '.[0] + [.[1].assets[]?]' <(printf '%s' "$existing") "$verify")"
  done
}

record_release_destination() {
  local result="$1" selected="${SELECTED_TAG:-}" release_id="${RELEASE_ID:-}" release_url="${RELEASE_HTML:-}" reason
  if [[ "$result" == selected ]]; then
    if (( FALLBACK_USED )); then
      reason="Requested tag $TAG was unavailable; selected the run-ID fallback."
    elif [[ -n "$TAG" ]]; then
      reason="Requested release tag was found and selected."
    else
      reason="No release tag was supplied; selected the workflow run-ID release."
    fi
    {
      printf 'RELEASE DESTINATION\n'
      printf 'Selected release tag: %s\n' "$selected"
      printf 'Release ID: %s\n' "$release_id"
      printf 'Release URL: %s\n' "${release_url:-unavailable}"
      printf 'Selection: %s\n\n' "$reason"
    } > "$WORK/release-destination.txt"
  else
    {
      printf 'RELEASE DESTINATION\n'
      printf 'Selected release: NONE\n'
      printf 'Reason: release selection failed; no report upload destination was selected.\n\n'
    } > "$WORK/release-destination.txt"
  fi
  # Prepend after collection and release selection, so both reports state the
  # actual destination before their job details and before being uploaded.
  for report_file in "$VERBOSE_REPORT" "$ESSENTIAL_REPORT"; do
    local combined="$WORK/prepend-$(basename "$report_file")"
    cat "$WORK/release-destination.txt" "$report_file" > "$combined"
    cat "$combined" > "$report_file"
  done
}

emit '================================================================'
emit 'GITHUB ACTIONS WORKFLOW-WIDE LOG COLLECTOR'
emit 'REPORT GUIDE'
emit '  1. Run metadata and automatic collector identity detection'
emit '  2. Workflow-job discovery (complete paginated API response)'
emit '  3. Numbered index of every job, including this collector'
emit '  4. Detailed job sections; completed step logs are nested under each job'
emit '  5. Collection summary and release publication'
emit '================================================================'
emit "Version: $VERSION"
emit "Log collection started: $(TZ=Asia/Kolkata date '+%Y-%m-%d %H:%M:%S IST')"
emit "Repository: $REPO_FULL"
emit "Workflow: ${GITHUB_WORKFLOW:-unknown}"
emit "Run ID: $RUN_ID | Attempt: $ATTEMPT"
emit "Commit: ${GITHUB_SHA:-unknown} | Ref: ${GITHUB_REF:-unknown} | Event: ${GITHUB_EVENT_NAME:-unknown}"
emit "Runner: ${RUNNER_NAME:-unknown} | OS: ${RUNNER_OS:-unknown} | Arch: ${RUNNER_ARCH:-unknown}"
emit "Collector job identity: automatic detection from unique runner metadata, with a single-active-job fallback"
emit "Requested release tag: ${TAG:-<none; run ID fallback>}"
emit "API: $API | Version: $API_VERSION"
emit "Verbose report: $VERBOSE_REPORT"; emit "Essential report: $ESSENTIAL_REPORT"
emit 'curl diagnostics: complete API GET traces and full curl verbose output for downloads and mutations; response headers and transfer metadata are captured.'
emit 'Verbose report includes complete collector diagnostics, HTTP traces, response headers/bodies, and unmodified downloaded job logs. Essential report contains run/job/step metadata, unmodified downloaded logs, and collection summary.'; emit 'No script-level redaction, masking, censorship, or content filtering is applied to captured diagnostics or downloaded log bodies.'

if fetch_jobs; then
  if ! process_jobs; then emit 'ERROR: Unexpected job-processing failure; continuing to publish partial report.'; ERRORS=$((ERRORS+1)); fi
else emit 'WARNING: Job discovery failed; continuing to publish diagnostics collected so far.'; fi

emit ''; emit '================ COLLECTION SUMMARY ================'
emit "Jobs discovered: $JOBS (collector included)"; emit "Job numbering: 1 through $JOBS (start-time order; no job removed from the total)"; emit "Collector job: $COLLECTOR_JOB_ID (job $COLLECTOR_JOB_INDEX of $JOBS)"; emit "Collector job log: deferred; this script does not retrieve its own log while running"; emit "Step log attempts: $ATTEMPTS"; emit "Step logs retrieved: $SUCCEEDED"; emit "Step log failures: $FAILED"; emit "Other jobs not completed yet: $INCOMPLETE_JOBS"; emit "Steps excluded (not completed/skipped): $SKIPPED"; emit "Whole-job fallbacks: $FALLBACKS"; emit "Step-log bytes: $BYTES"; emit "Other errors: $ERRORS"
emit "Log collection finished: $(TZ=Asia/Kolkata date '+%Y-%m-%d %H:%M:%S IST')"
{
  printf '\nCOLLECTION SUMMARY\n'
  printf 'Jobs discovered: %s (collector included)\nJob numbering: 1 through %s (start-time order; no job removed from the total)\nCollector job: %s (job %s of %s)\nCollector job log: deferred; this script does not retrieve its own log while running\nStep-log attempts: %s\nStep logs retrieved: %s\nStep log failures: %s\nOther jobs not completed yet: %s\nSteps skipped/excluded: %s\nWhole-job fallbacks: %s\nStep-log bytes: %s\nOther errors: %s\n' "$JOBS" "$JOBS" "$COLLECTOR_JOB_ID" "$COLLECTOR_JOB_INDEX" "$JOBS" "$ATTEMPTS" "$SUCCEEDED" "$FAILED" "$INCOMPLETE_JOBS" "$SKIPPED" "$FALLBACKS" "$BYTES" "$ERRORS"
  printf 'Log collection finished: %s\n' "$(TZ=Asia/Kolkata date '+%Y-%m-%d %H:%M:%S IST')"
} >> "$ESSENTIAL_REPORT"

if (( SELF_ID_ERROR )); then
  record_release_destination failed
  emit 'FATAL: refusing to publish reports because the collector job could not be identified safely.'
elif select_release; then
  record_release_destination selected
  publish_report || true
else
  record_release_destination failed
  emit 'ERROR: release selection failed; report remains available locally.'
fi

emit ''; emit '================ FINAL RESULT ================'
emit "Verbose report: $VERBOSE_REPORT"; emit "Essential report: $ESSENTIAL_REPORT"; emit "Jobs: $JOBS | Retrieved step logs: $SUCCEEDED/$ATTEMPTS | Failed step logs: $FAILED | Other errors: $ERRORS"
[[ -z "${RELEASE_HTML:-}" ]] || emit "Release: $RELEASE_HTML"
if (( ERRORS > 0 || FAILED > 0 )); then emit 'COLLECTOR RESULT: PARTIAL/FAILED'; exit 1; fi
emit 'COLLECTOR RESULT: SUCCESS'; exit 0
