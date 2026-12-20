#!/usr/bin/env bash
# Workflow-wide GitHub Actions step-log collector. Version 0.2.0
# Dependencies: bash, curl, jq, sed, awk, coreutils.
set -Eeuo pipefail
IFS=$'\n\t'

VERSION=0.2.0
API_VERSION="${GITHUB_API_VERSION:-2026-03-10}"
API="${GITHUB_API_URL:-https://api.github.com}"
RETRIES="${LOG_COLLECTOR_CURL_RETRIES:-3}"
RETRY_DELAY="${LOG_COLLECTOR_CURL_RETRY_DELAY:-2}"
STEP_RETRIES="${LOG_COLLECTOR_STEP_RETRIES:-3}"
STEP_DELAY="${LOG_COLLECTOR_STEP_RETRY_DELAY:-3}"
TAG=""; OUTPUT=""; DRY_RUN=0

usage() {
  cat <<USAGE
Usage: $0 [--tag RELEASE_TAG] [--output FILE] [--dry-run] [--help]
  --tag TAG       Use this existing release; if absent, fall back to GITHUB_RUN_ID.
  --output FILE   Also write the combined report to this exact path.
  --dry-run       Collect logs but skip release lookup/create/upload.
  --help          Show help.
USAGE
}
while (($#)); do
  case "$1" in
    --tag|-t) [[ $# -ge 2 ]] || { echo '--tag needs a value' >&2; exit 2; }; TAG="$2"; shift 2 ;;
    --output|-o) [[ $# -ge 2 ]] || { echo '--output needs a path' >&2; exit 2; }; OUTPUT="$2"; shift 2 ;;
    --dry-run) DRY_RUN=1; shift ;;
    --help|-h) usage; exit 0 ;;
    *) echo "Unknown argument: $1" >&2; usage >&2; exit 2 ;;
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
REPORT="${OUTPUT:-$WORK/workflow-logs-${RUN_ID}-attempt-${ATTEMPT}.txt}"
mkdir -p "$(dirname "$REPORT")"; : > "$REPORT"
JOBS_ARRAY="$WORK/jobs-array.json"; JOBS_JSON="$WORK/jobs.json"; printf '[]\n' > "$JOBS_ARRAY"
ERRORS=0; JOBS=0; ATTEMPTS=0; SUCCEEDED=0; FAILED=0; SKIPPED=0; BYTES=0; FALLBACKS=0
REPORT_APPEND=1
log_stream() { if [[ "$REPORT_APPEND" == 1 ]]; then tee -a "$REPORT"; else cat; fi; }
emit() { printf '%s\n' "$*" | log_stream; }
body_to_report() {
  local title="$1" file="$2"; emit "----- $title -----"
  if [[ -s "$file" ]]; then cat "$file" | log_stream; printf '\n' | log_stream >/dev/null; else emit '[empty body]'; fi
  emit "----- END $title -----"
}
# HTTP diagnostics are emitted verbatim. Downloaded step-log bodies are never transformed.

# curl_call LABEL METHOD URL BODY_FILE AUTH(api|upload|none) [REQUEST_FILE] [CONTENT_TYPE] [FOLLOW(0|1)]
# Globals: STATUS CURL_RC HEADERS BODY VERBOSE REDIRECTS TRANSFER_BYTES ELAPSED.
curl_call() {
  local label="$1" method="$2" url="$3" out="$4" auth="$5" req="${6:-}" ctype="${7:-}" follow="${8:-0}"
  local headers="$WORK/headers.$$.${RANDOM}" verbose="$WORK/verbose.$$.${RANDOM}" trace="$WORK/trace.$$.${RANDOM}" meta rc shown_url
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
  # Full ASCII protocol trace for authenticated GET/API discovery calls. For
  # large log downloads and uploads, verbose headers plus the separately saved
  # body avoid duplicating huge payloads inside the report.
  if [[ "$method" == GET && "$auth" == api ]]; then args+=(--trace-ascii "$trace"); else args+=(--verbose); fi

  shown_url="$url"; if [[ "$auth" == none && "$shown_url" == *\?* ]]; then shown_url="${shown_url%%\?*}?[SIGNED_QUERY_REDACTED]"; fi
  emit ''; emit "========== HTTP: $label =========="; emit "$method $shown_url"
  emit 'curl: --trace-ascii (full API GET trace) or --verbose (large payload/mutation), --trace-time, --connect-timeout 30, --max-time 600, --max-redirs 10'
  [[ "$method" != GET ]] || emit "GET retry policy: $RETRIES retries; delay ${RETRY_DELAY}s; retry connection refused"
  if [[ "$auth" == api || "$auth" == upload ]]; then emit 'Authorization: Bearer [REDACTED]'; emit 'Accept: application/vnd.github+json'; emit "X-GitHub-Api-Version: $API_VERSION"; else emit 'Authorization: not sent to signed-download host'; fi
  [[ -z "$ctype" ]] || emit "Content-Type: $ctype"
  if [[ -n "$req" ]]; then emit "Request body: $req ($(wc -c < "$req" | tr -d ' ') bytes)"; [[ "$ctype" != application/json ]] || body_to_report 'JSON REQUEST BODY' "$req"; fi

  set +e; meta="$(curl "${args[@]}" "$url" 2>"$verbose")"; rc=$?; set -e
  STATUS="$(printf '%s' "$meta" | sed -n 's/.*__META__\([0-9][0-9][0-9]\).*/\1/p' | tail -n1)"; STATUS="${STATUS:-000}"
  REDIRECTS="$(printf '%s' "$meta" | awk -F '\t' '/__META__/ {print $2}' | tail -n1)"; REDIRECTS="${REDIRECTS:-0}"
  TRANSFER_BYTES="$(printf '%s' "$meta" | awk -F '\t' '/__META__/ {print $3}' | tail -n1)"; TRANSFER_BYTES="${TRANSFER_BYTES:-0}"
  ELAPSED="$(printf '%s' "$meta" | awk -F '\t' '/__META__/ {print $4}' | tail -n1)"; ELAPSED="${ELAPSED:-unknown}"
  CURL_RC="$rc"; HEADERS="$headers"
  emit "curl exit=$CURL_RC HTTP=$STATUS redirects=$REDIRECTS bytes=$TRANSFER_BYTES seconds=$ELAPSED"
  if [[ -s "$trace" ]]; then
    emit '--- full curl ASCII trace (credential values and signed query strings redacted) ---'
    cat "$trace" | log_stream
    emit '--- end full curl ASCII trace ---'
  else
    emit '--- curl verbose diagnostics (credential values redacted) ---'
    [[ ! -s "$verbose" ]] || cat "$verbose" | log_stream
  fi
  emit '--- response headers (credential values and signed query strings redacted) ---'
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
  cat "$dest" | log_stream; printf '\n' | log_stream >/dev/null
  emit '========== END ACTUAL STEP LOG BODY (UNMODIFIED) =========='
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
  jq -n --slurpfile j "$JOBS_ARRAY" '{total_count:($j[0]|length),jobs:$j[0]}' > "$JOBS_JSON"
  JOBS="$(jq '.jobs|length' "$JOBS_JSON")"; emit "Total jobs: $JOBS"
}

process_jobs() {
  local objfile job jid name status conclusion started completed n detail url step
  while IFS= read -r objfile; do
    job="$(cat "$objfile")"; jid="$(jq -r '.id // empty' <<< "$job")"; name="$(jq -r '.name // "(unnamed job)"' <<< "$job")"
    status="$(jq -r '.status // "unknown"' <<< "$job")"; conclusion="$(jq -r '.conclusion // "null"' <<< "$job")"
    started="$(jq -r '.started_at // "unknown"' <<< "$job")"; completed="$(jq -r '.completed_at // "not completed"' <<< "$job")"
    n="$(jq '(.steps // [])|length' <<< "$job")"
    emit ''; emit '################################################################'
    emit "JOB: $name"; emit "Job ID: $jid"; emit "Status: $status"; emit "Conclusion: $conclusion"
    emit "Runner: $(jq -r '.runner_name // "unknown"' <<< "$job") (ID $(jq -r '.runner_id // "unknown"' <<< "$job"))"
    emit "Started: $(TZ=Asia/Kolkata date -d "$started" "+%Y-%m-%d %H:%M:%S IST" 2>/dev/null || printf "%s" "$started")"; emit "Completed: $(TZ=Asia/Kolkata date -d "$completed" "+%Y-%m-%d %H:%M:%S IST" 2>/dev/null || printf "%s" "$completed")"; emit "Step summaries: $n"
    [[ -n "$jid" ]] || { emit 'ERROR: job ID missing'; ERRORS=$((ERRORS+1)); continue; }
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
          emit '--------------- COMPLETE JOB LOG FALLBACK ---------------'; cat "$fallback" | log_stream; emit '------------- END COMPLETE JOB LOG FALLBACK -------------'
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
      emit ''; emit "STEP $sn: $sname"; emit "Number=$sn Status=$sstatus Conclusion=$sconclusion Started=$(TZ=Asia/Kolkata date -d "$sstarted" "+%Y-%m-%d %H:%M:%S IST" 2>/dev/null || printf "%s" "$sstarted") Completed=$(TZ=Asia/Kolkata date -d "$scompleted" "+%Y-%m-%d %H:%M:%S IST" 2>/dev/null || printf "%s" "$scompleted")"
      if [[ "$sconclusion" == skipped ]]; then emit 'Skipped step; no log expected.'; SKIPPED=$((SKIPPED+1)); continue; fi
      [[ "$sn" =~ ^[0-9]+$ ]] || { emit 'ERROR: invalid step number'; FAILED=$((FAILED+1)); continue; }
      download_step "$jid" "$sn" "$sname" || true
    done < <(jq -c '(.steps//[])|map(select(.status=="completed"))|sort_by(.number)[]' <<< "$job")
  done < <(jq -c '.jobs|sort_by(.started_at//"")[]' "$JOBS_JSON" | while IFS= read -r j; do f="$WORK/job-object-$RANDOM.json"; printf '%s\n' "$j" > "$f"; printf '%s\n' "$f"; done)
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
  FALLBACK_NOTICE="The requested release tag $TAG was not available. This release uses workflow run ID $RUN_ID as its tag so the workflow log report can still be published."
  if [[ -n "$TAG" ]]; then
    release_lookup "$TAG"
    if [[ "$LOOKUP_STATUS" == 200 ]] && jq -e '.id and .upload_url' "$LOOKUP_BODY" >/dev/null; then
      selected="$TAG"; fallback=0; cp "$LOOKUP_BODY" "$WORK/selected-release.json"; body_to_report 'REQUESTED RELEASE RESPONSE' "$LOOKUP_BODY"
    elif [[ "$LOOKUP_STATUS" == 404 && "$LOOKUP_RC" == 0 ]]; then
      body_to_report 'REQUESTED RELEASE NOT FOUND' "$LOOKUP_BODY"; emit "Requested tag $TAG is unavailable; falling back to run-ID release tag $RUN_ID."; FALLBACK_USED=1
    else body_to_report 'REQUESTED RELEASE LOOKUP ERROR' "$LOOKUP_BODY"; ERRORS=$((ERRORS+1)); return 1; fi
  fi
  if (( fallback )); then
    release_lookup "$RUN_ID"
    if [[ "$LOOKUP_STATUS" == 200 ]] && jq -e '.id and .upload_url' "$LOOKUP_BODY" >/dev/null; then
      cp "$LOOKUP_BODY" "$WORK/selected-release.json"; id="$(jq -r '.id' "$LOOKUP_BODY")"; body_to_report 'RUN-ID RELEASE RESPONSE' "$LOOKUP_BODY"
      jq -n '{make_latest:"true"}' > "$body"
      curl_call 'Set run-ID release as latest' PATCH "$API/repos/$OWNER/$REPO/releases/$id" "$response" api "$body" application/json
      if [[ "$STATUS" == 200 ]]; then cp "$response" "$WORK/selected-release.json"; body_to_report 'SET LATEST RELEASE RESPONSE' "$response"; else body_to_report 'SET LATEST RELEASE ERROR' "$response"; ERRORS=$((ERRORS+1)); fi
    elif [[ "$LOOKUP_STATUS" == 404 && "$LOOKUP_RC" == 0 ]]; then
      body_to_report 'RUN-ID RELEASE NOT FOUND' "$LOOKUP_BODY"
      release_notes="Workflow-wide diagnostic logs. Repository: $REPO_FULL; run: $RUN_ID; attempt: $ATTEMPT; workflow: ${GITHUB_WORKFLOW:-unknown}; commit: ${GITHUB_SHA:-unknown}"
      if (( FALLBACK_USED )); then release_notes+=
      curl_call "Create fallback release $RUN_ID at workflow commit" POST "$API/repos/$OWNER/$REPO/releases" "$response" api "$body" application/json
      if [[ "$STATUS" == 201 ]] && jq -e '.id and .upload_url' "$response" >/dev/null; then
        cp "$response" "$WORK/selected-release.json"; body_to_report 'CREATE RELEASE RESPONSE' "$response"
      elif [[ "$STATUS" == 403 || "$STATUS" == 404 ]]; then
        body_to_report 'CREATE RELEASE AT WORKFLOW COMMIT FAILED; RETRYING DEFAULT BRANCH' "$response"
        emit 'Retrying release creation without target_commitish so GitHub uses the repository default branch.'
        jq -n --arg tag "$RUN_ID" --arg name "Workflow logs — run $RUN_ID (attempt $ATTEMPT)" \
          --arg body "Workflow-wide diagnostic logs. Repository: $REPO_FULL; run: $RUN_ID; attempt: $ATTEMPT; workflow: ${GITHUB_WORKFLOW:-unknown}; commit: ${GITHUB_SHA:-unknown}. Release tag target defaults to the repository default branch." \
          '{tag_name:$tag,name:$name,body:$body,draft:false,prerelease:false,make_latest:"true"}' > "$body"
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
  local stamp short_sha base asset assets="$WORK/assets.json" old_id name_encoded endpoint page existing suffix
  local delete_body="$WORK/delete.json" upload_body="$WORK/upload.json" verify="$WORK/verify.json" size actual_size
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
  suffix=0; asset="${base}.txt"
  while jq -e --arg n "$asset" 'any(.[]; .name==$n)' <<< "$existing" >/dev/null; do
    suffix=$((suffix+1)); asset="${base}-${suffix}.txt"
  done
  size="$(wc -c < "$REPORT" | tr -d ' ')"
  body_to_report 'CURRENT RELEASE ASSETS (LAST PAGE)' "$assets"
  old_id=''
  emit "Unique report asset filename: $asset"
  if [[ -n "$old_id" ]]; then
    curl_call "Delete existing asset $asset" DELETE "$API/repos/$OWNER/$REPO/releases/assets/$old_id" "$delete_body" api
    [[ "$STATUS" == 204 || "$STATUS" == 200 ]] || { body_to_report 'DELETE ASSET ERROR' "$delete_body"; ERRORS=$((ERRORS+1)); return 1; }
  fi

  name_encoded="$(jq -rn --arg n "$asset" '$n|@uri')"; endpoint="$UPLOAD_URL?name=$name_encoded"
  emit "Initial upload snapshot size: $size bytes"
  curl_call "Initial upload of combined report $asset" POST "$endpoint" "$upload_body" upload "$REPORT" 'text/plain; charset=utf-8'
  body_to_report 'INITIAL UPLOAD RESPONSE' "$upload_body"
  [[ "$STATUS" == 201 && "$CURL_RC" == 0 ]] || { ERRORS=$((ERRORS+1)); return 1; }

  curl_call 'Verify initial release asset upload' GET "$API/repos/$OWNER/$REPO/releases/$RELEASE_ID" "$verify" api
  if [[ "$STATUS" == 200 ]]; then
    body_to_report 'INITIAL UPLOAD VERIFICATION METADATA' "$verify"
  else
    body_to_report 'INITIAL UPLOAD VERIFICATION ERROR' "$verify"; ERRORS=$((ERRORS+1)); return 1
  fi

  # Include the initial upload and verification diagnostics in the final asset.
  # A final replacement upload follows. Its response is printed to the Actions
  # console; appending it to the same file after upload would make the asset stale.
  emit 'Final snapshot note: this report includes the initial asset-upload response and verification. The final replacement upload response is shown in the Actions console.'
  old_id="$(jq -r --arg n "$asset" '.assets[]?|select(.name==$n)|.id' "$verify" | head -n1)"
  if [[ -n "$old_id" ]]; then
    curl_call "Replace initial snapshot asset $asset" DELETE "$API/repos/$OWNER/$REPO/releases/assets/$old_id" "$delete_body" api
    [[ "$STATUS" == 204 || "$STATUS" == 200 ]] || { body_to_report 'FINAL REPLACEMENT DELETE ERROR' "$delete_body"; ERRORS=$((ERRORS+1)); return 1; }
  fi

  size="$(wc -c < "$REPORT" | tr -d ' ')"
  REPORT_APPEND=0
  emit "Final report snapshot: $size bytes; uploading replacement asset now."
  curl_call "Final upload of combined report $asset" POST "$endpoint" "$upload_body" upload "$REPORT" 'text/plain; charset=utf-8'
  body_to_report 'FINAL UPLOAD RESPONSE (ACTIONS CONSOLE)' "$upload_body"
  if [[ "$STATUS" != 201 || "$CURL_RC" != 0 ]]; then
    REPORT_APPEND=1; body_to_report 'FINAL UPLOAD FAILURE DETAILS' "$upload_body"; ERRORS=$((ERRORS+1)); return 1
  fi

  curl_call 'Verify final release asset' GET "$API/repos/$OWNER/$REPO/releases/$RELEASE_ID" "$verify" api
  if [[ "$STATUS" == 200 ]]; then
    actual_size="$(jq -r --arg n "$asset" '.assets[]?|select(.name==$n)|.size' "$verify" | head -n1)"
    if [[ "$actual_size" == "$size" ]]; then
      emit "FINAL UPLOAD VERIFIED: $asset ($actual_size bytes); uploaded file matches the final report snapshot."
    else
      emit "ERROR: final asset size mismatch; expected=$size actual=${actual_size:-missing}"
      ERRORS=$((ERRORS+1))
    fi
  else
    emit "ERROR: final release verification failed (HTTP $STATUS)"
    body_to_report 'FINAL VERIFICATION RESPONSE (ACTIONS CONSOLE)' "$verify"
    ERRORS=$((ERRORS+1))
  fi
  # Keep REPORT_APPEND=0: the on-disk report now matches the final uploaded asset.
}

emit '================================================================'
emit 'GITHUB ACTIONS WORKFLOW-WIDE LOG COLLECTOR'
emit "Version: $VERSION"
emit "Started: $(TZ=Asia/Kolkata date '+%Y-%m-%d %H:%M:%S IST')"
emit "Repository: $REPO_FULL"
emit "Workflow: ${GITHUB_WORKFLOW:-unknown}"
emit "Run ID: $RUN_ID | Attempt: $ATTEMPT"
emit "Commit: ${GITHUB_SHA:-unknown} | Ref: ${GITHUB_REF:-unknown} | Event: ${GITHUB_EVENT_NAME:-unknown}"
emit "Runner: ${RUNNER_NAME:-unknown} | OS: ${RUNNER_OS:-unknown} | Arch: ${RUNNER_ARCH:-unknown}"
emit "GITHUB_JOB: ${GITHUB_JOB:-unknown}"
emit "Requested release tag: ${TAG:-<none; run ID fallback>}"
emit "API: $API | Version: $API_VERSION"
emit "Report: $REPORT"
emit 'curl verbosity: full --trace-ascii for API GETs; --verbose for log payload transfers and mutations; headers and transfer metadata captured.'
emit 'HTTP diagnostics are emitted verbatim; actual step-log bodies are preserved exactly as downloaded.'

if fetch_jobs; then
  if ! process_jobs; then emit 'ERROR: Unexpected job-processing failure; continuing to publish partial report.'; ERRORS=$((ERRORS+1)); fi
else emit 'WARNING: Job discovery failed; continuing to publish diagnostics collected so far.'; fi

emit ''; emit '================ COLLECTION SUMMARY ================'
emit "Jobs discovered: $JOBS"; emit "Step log attempts: $ATTEMPTS"; emit "Step logs retrieved: $SUCCEEDED"; emit "Step log failures: $FAILED"; emit "Steps excluded (not completed/skipped): $SKIPPED"; emit "Whole-job fallbacks: $FALLBACKS"; emit "Step-log bytes: $BYTES"; emit "Other errors: $ERRORS"
emit "Collection finished: $(TZ=Asia/Kolkata date '+%Y-%m-%d %H:%M:%S IST')"

if (( DRY_RUN )); then emit 'DRY RUN: release operations skipped.'
elif select_release; then publish_report || true
else emit 'ERROR: release selection failed; report remains available locally.'; fi

emit ''; emit '================ FINAL RESULT ================'
emit "Report: $REPORT"; emit "Jobs: $JOBS | Retrieved step logs: $SUCCEEDED/$ATTEMPTS | Failed step logs: $FAILED | Other errors: $ERRORS"
[[ -z "${RELEASE_HTML:-}" ]] || emit "Release: $RELEASE_HTML"
if (( ERRORS > 0 || FAILED > 0 )); then emit 'COLLECTOR RESULT: PARTIAL/FAILED'; exit 1; fi
emit 'COLLECTOR RESULT: SUCCESS'; exit 0
\\n\\n### Release tag fallback\\n\\n'"$FALLBACK_NOTICE"
      curl_call "Create fallback release $RUN_ID at workflow commit" POST "$API/repos/$OWNER/$REPO/releases" "$response" api "$body" application/json
      if [[ "$STATUS" == 201 ]] && jq -e '.id and .upload_url' "$response" >/dev/null; then
        cp "$response" "$WORK/selected-release.json"; body_to_report 'CREATE RELEASE RESPONSE' "$response"
      elif [[ "$STATUS" == 403 || "$STATUS" == 404 ]]; then
        body_to_report 'CREATE RELEASE AT WORKFLOW COMMIT FAILED; RETRYING DEFAULT BRANCH' "$response"
        emit 'Retrying release creation without target_commitish so GitHub uses the repository default branch.'
        jq -n --arg tag "$RUN_ID" --arg name "Workflow logs — run $RUN_ID (attempt $ATTEMPT)" \
          --arg body "Workflow-wide diagnostic logs. Repository: $REPO_FULL; run: $RUN_ID; attempt: $ATTEMPT; workflow: ${GITHUB_WORKFLOW:-unknown}; commit: ${GITHUB_SHA:-unknown}. Release tag target defaults to the repository default branch." \
          '{tag_name:$tag,name:$name,body:$body,draft:false,prerelease:false,make_latest:"true"}' > "$body"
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
  local asset="workflow-logs-${RUN_ID}-attempt-${ATTEMPT}.txt" assets="$WORK/assets.json" old_id name_encoded endpoint
  local delete_body="$WORK/delete.json" upload_body="$WORK/upload.json" verify="$WORK/verify.json" size actual_size
  size="$(wc -c < "$REPORT" | tr -d ' ')"
  curl_call 'List release assets' GET "$API/repos/$OWNER/$REPO/releases/$RELEASE_ID/assets?per_page=100" "$assets" api
  [[ "$STATUS" == 200 && "$CURL_RC" == 0 ]] || { body_to_report 'LIST ASSETS ERROR' "$assets"; ERRORS=$((ERRORS+1)); return 1; }
  body_to_report 'CURRENT RELEASE ASSETS' "$assets"
  old_id="$(jq -r --arg n "$asset" '.[]?|select(.name==$n)|.id' "$assets" | head -n1)"
  if [[ -n "$old_id" ]]; then
    curl_call "Delete existing asset $asset" DELETE "$API/repos/$OWNER/$REPO/releases/assets/$old_id" "$delete_body" api
    [[ "$STATUS" == 204 || "$STATUS" == 200 ]] || { body_to_report 'DELETE ASSET ERROR' "$delete_body"; ERRORS=$((ERRORS+1)); return 1; }
  fi

  name_encoded="$(jq -rn --arg n "$asset" '$n|@uri')"; endpoint="$UPLOAD_URL?name=$name_encoded"
  emit "Initial upload snapshot size: $size bytes"
  curl_call "Initial upload of combined report $asset" POST "$endpoint" "$upload_body" upload "$REPORT" 'text/plain; charset=utf-8'
  body_to_report 'INITIAL UPLOAD RESPONSE' "$upload_body"
  [[ "$STATUS" == 201 && "$CURL_RC" == 0 ]] || { ERRORS=$((ERRORS+1)); return 1; }

  curl_call 'Verify initial release asset upload' GET "$API/repos/$OWNER/$REPO/releases/$RELEASE_ID" "$verify" api
  if [[ "$STATUS" == 200 ]]; then
    body_to_report 'INITIAL UPLOAD VERIFICATION METADATA' "$verify"
  else
    body_to_report 'INITIAL UPLOAD VERIFICATION ERROR' "$verify"; ERRORS=$((ERRORS+1)); return 1
  fi

  # Include the initial upload and verification diagnostics in the final asset.
  # A final replacement upload follows. Its response is printed to the Actions
  # console; appending it to the same file after upload would make the asset stale.
  emit 'Final snapshot note: this report includes the initial asset-upload response and verification. The final replacement upload response is shown in the Actions console.'
  old_id="$(jq -r --arg n "$asset" '.assets[]?|select(.name==$n)|.id' "$verify" | head -n1)"
  if [[ -n "$old_id" ]]; then
    curl_call "Replace initial snapshot asset $asset" DELETE "$API/repos/$OWNER/$REPO/releases/assets/$old_id" "$delete_body" api
    [[ "$STATUS" == 204 || "$STATUS" == 200 ]] || { body_to_report 'FINAL REPLACEMENT DELETE ERROR' "$delete_body"; ERRORS=$((ERRORS+1)); return 1; }
  fi

  size="$(wc -c < "$REPORT" | tr -d ' ')"
  REPORT_APPEND=0
  emit "Final report snapshot: $size bytes; uploading replacement asset now."
  curl_call "Final upload of combined report $asset" POST "$endpoint" "$upload_body" upload "$REPORT" 'text/plain; charset=utf-8'
  body_to_report 'FINAL UPLOAD RESPONSE (ACTIONS CONSOLE)' "$upload_body"
  if [[ "$STATUS" != 201 || "$CURL_RC" != 0 ]]; then
    REPORT_APPEND=1; body_to_report 'FINAL UPLOAD FAILURE DETAILS' "$upload_body"; ERRORS=$((ERRORS+1)); return 1
  fi

  curl_call 'Verify final release asset' GET "$API/repos/$OWNER/$REPO/releases/$RELEASE_ID" "$verify" api
  if [[ "$STATUS" == 200 ]]; then
    actual_size="$(jq -r --arg n "$asset" '.assets[]?|select(.name==$n)|.size' "$verify" | head -n1)"
    if [[ "$actual_size" == "$size" ]]; then
      emit "FINAL UPLOAD VERIFIED: $asset ($actual_size bytes); uploaded file matches the final report snapshot."
    else
      emit "ERROR: final asset size mismatch; expected=$size actual=${actual_size:-missing}"
      ERRORS=$((ERRORS+1))
    fi
  else
    emit "ERROR: final release verification failed (HTTP $STATUS)"
    body_to_report 'FINAL VERIFICATION RESPONSE (ACTIONS CONSOLE)' "$verify"
    ERRORS=$((ERRORS+1))
  fi
  # Keep REPORT_APPEND=0: the on-disk report now matches the final uploaded asset.
}

emit '================================================================'
emit 'GITHUB ACTIONS WORKFLOW-WIDE LOG COLLECTOR'
emit "Version: $VERSION"
emit "Started: $(TZ=Asia/Kolkata date '+%Y-%m-%d %H:%M:%S IST')"
emit "Repository: $REPO_FULL"
emit "Workflow: ${GITHUB_WORKFLOW:-unknown}"
emit "Run ID: $RUN_ID | Attempt: $ATTEMPT"
emit "Commit: ${GITHUB_SHA:-unknown} | Ref: ${GITHUB_REF:-unknown} | Event: ${GITHUB_EVENT_NAME:-unknown}"
emit "Runner: ${RUNNER_NAME:-unknown} | OS: ${RUNNER_OS:-unknown} | Arch: ${RUNNER_ARCH:-unknown}"
emit "GITHUB_JOB: ${GITHUB_JOB:-unknown}"
emit "Requested release tag: ${TAG:-<none; run ID fallback>}"
emit "API: $API | Version: $API_VERSION"
emit "Report: $REPORT"
emit 'curl verbosity: full --trace-ascii for API GETs; --verbose for log payload transfers and mutations; headers and transfer metadata captured.'
emit 'HTTP diagnostics are emitted verbatim; actual step-log bodies are preserved exactly as downloaded.'

if fetch_jobs; then
  if ! process_jobs; then emit 'ERROR: Unexpected job-processing failure; continuing to publish partial report.'; ERRORS=$((ERRORS+1)); fi
else emit 'WARNING: Job discovery failed; continuing to publish diagnostics collected so far.'; fi

emit ''; emit '================ COLLECTION SUMMARY ================'
emit "Jobs discovered: $JOBS"; emit "Step log attempts: $ATTEMPTS"; emit "Step logs retrieved: $SUCCEEDED"; emit "Step log failures: $FAILED"; emit "Steps excluded (not completed/skipped): $SKIPPED"; emit "Whole-job fallbacks: $FALLBACKS"; emit "Step-log bytes: $BYTES"; emit "Other errors: $ERRORS"
emit "Collection finished: $(TZ=Asia/Kolkata date '+%Y-%m-%d %H:%M:%S IST')"

if (( DRY_RUN )); then emit 'DRY RUN: release operations skipped.'
elif select_release; then publish_report || true
else emit 'ERROR: release selection failed; report remains available locally.'; fi

emit ''; emit '================ FINAL RESULT ================'
emit "Report: $REPORT"; emit "Jobs: $JOBS | Retrieved step logs: $SUCCEEDED/$ATTEMPTS | Failed step logs: $FAILED | Other errors: $ERRORS"
[[ -z "${RELEASE_HTML:-}" ]] || emit "Release: $RELEASE_HTML"
if (( ERRORS > 0 || FAILED > 0 )); then emit 'COLLECTOR RESULT: PARTIAL/FAILED'; exit 1; fi
emit 'COLLECTOR RESULT: SUCCESS'; exit 0
\\n\\nRequested tag: '"$TAG"
      curl_call "Create fallback release $RUN_ID at workflow commit" POST "$API/repos/$OWNER/$REPO/releases" "$response" api "$body" application/json
      if [[ "$STATUS" == 201 ]] && jq -e '.id and .upload_url' "$response" >/dev/null; then
        cp "$response" "$WORK/selected-release.json"; body_to_report 'CREATE RELEASE RESPONSE' "$response"
      elif [[ "$STATUS" == 403 || "$STATUS" == 404 ]]; then
        body_to_report 'CREATE RELEASE AT WORKFLOW COMMIT FAILED; RETRYING DEFAULT BRANCH' "$response"
        emit 'Retrying release creation without target_commitish so GitHub uses the repository default branch.'
        jq -n --arg tag "$RUN_ID" --arg name "Workflow logs — run $RUN_ID (attempt $ATTEMPT)" \
          --arg body "Workflow-wide diagnostic logs. Repository: $REPO_FULL; run: $RUN_ID; attempt: $ATTEMPT; workflow: ${GITHUB_WORKFLOW:-unknown}; commit: ${GITHUB_SHA:-unknown}. Release tag target defaults to the repository default branch." \
          '{tag_name:$tag,name:$name,body:$body,draft:false,prerelease:false,make_latest:"true"}' > "$body"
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
  local asset="workflow-logs-${RUN_ID}-attempt-${ATTEMPT}.txt" assets="$WORK/assets.json" old_id name_encoded endpoint
  local delete_body="$WORK/delete.json" upload_body="$WORK/upload.json" verify="$WORK/verify.json" size actual_size
  size="$(wc -c < "$REPORT" | tr -d ' ')"
  curl_call 'List release assets' GET "$API/repos/$OWNER/$REPO/releases/$RELEASE_ID/assets?per_page=100" "$assets" api
  [[ "$STATUS" == 200 && "$CURL_RC" == 0 ]] || { body_to_report 'LIST ASSETS ERROR' "$assets"; ERRORS=$((ERRORS+1)); return 1; }
  body_to_report 'CURRENT RELEASE ASSETS' "$assets"
  old_id="$(jq -r --arg n "$asset" '.[]?|select(.name==$n)|.id' "$assets" | head -n1)"
  if [[ -n "$old_id" ]]; then
    curl_call "Delete existing asset $asset" DELETE "$API/repos/$OWNER/$REPO/releases/assets/$old_id" "$delete_body" api
    [[ "$STATUS" == 204 || "$STATUS" == 200 ]] || { body_to_report 'DELETE ASSET ERROR' "$delete_body"; ERRORS=$((ERRORS+1)); return 1; }
  fi

  name_encoded="$(jq -rn --arg n "$asset" '$n|@uri')"; endpoint="$UPLOAD_URL?name=$name_encoded"
  emit "Initial upload snapshot size: $size bytes"
  curl_call "Initial upload of combined report $asset" POST "$endpoint" "$upload_body" upload "$REPORT" 'text/plain; charset=utf-8'
  body_to_report 'INITIAL UPLOAD RESPONSE' "$upload_body"
  [[ "$STATUS" == 201 && "$CURL_RC" == 0 ]] || { ERRORS=$((ERRORS+1)); return 1; }

  curl_call 'Verify initial release asset upload' GET "$API/repos/$OWNER/$REPO/releases/$RELEASE_ID" "$verify" api
  if [[ "$STATUS" == 200 ]]; then
    body_to_report 'INITIAL UPLOAD VERIFICATION METADATA' "$verify"
  else
    body_to_report 'INITIAL UPLOAD VERIFICATION ERROR' "$verify"; ERRORS=$((ERRORS+1)); return 1
  fi

  # Include the initial upload and verification diagnostics in the final asset.
  # A final replacement upload follows. Its response is printed to the Actions
  # console; appending it to the same file after upload would make the asset stale.
  emit 'Final snapshot note: this report includes the initial asset-upload response and verification. The final replacement upload response is shown in the Actions console.'
  old_id="$(jq -r --arg n "$asset" '.assets[]?|select(.name==$n)|.id' "$verify" | head -n1)"
  if [[ -n "$old_id" ]]; then
    curl_call "Replace initial snapshot asset $asset" DELETE "$API/repos/$OWNER/$REPO/releases/assets/$old_id" "$delete_body" api
    [[ "$STATUS" == 204 || "$STATUS" == 200 ]] || { body_to_report 'FINAL REPLACEMENT DELETE ERROR' "$delete_body"; ERRORS=$((ERRORS+1)); return 1; }
  fi

  size="$(wc -c < "$REPORT" | tr -d ' ')"
  REPORT_APPEND=0
  emit "Final report snapshot: $size bytes; uploading replacement asset now."
  curl_call "Final upload of combined report $asset" POST "$endpoint" "$upload_body" upload "$REPORT" 'text/plain; charset=utf-8'
  body_to_report 'FINAL UPLOAD RESPONSE (ACTIONS CONSOLE)' "$upload_body"
  if [[ "$STATUS" != 201 || "$CURL_RC" != 0 ]]; then
    REPORT_APPEND=1; body_to_report 'FINAL UPLOAD FAILURE DETAILS' "$upload_body"; ERRORS=$((ERRORS+1)); return 1
  fi

  curl_call 'Verify final release asset' GET "$API/repos/$OWNER/$REPO/releases/$RELEASE_ID" "$verify" api
  if [[ "$STATUS" == 200 ]]; then
    actual_size="$(jq -r --arg n "$asset" '.assets[]?|select(.name==$n)|.size' "$verify" | head -n1)"
    if [[ "$actual_size" == "$size" ]]; then
      emit "FINAL UPLOAD VERIFIED: $asset ($actual_size bytes); uploaded file matches the final report snapshot."
    else
      emit "ERROR: final asset size mismatch; expected=$size actual=${actual_size:-missing}"
      ERRORS=$((ERRORS+1))
    fi
  else
    emit "ERROR: final release verification failed (HTTP $STATUS)"
    body_to_report 'FINAL VERIFICATION RESPONSE (ACTIONS CONSOLE)' "$verify"
    ERRORS=$((ERRORS+1))
  fi
  # Keep REPORT_APPEND=0: the on-disk report now matches the final uploaded asset.
}

emit '================================================================'
emit 'GITHUB ACTIONS WORKFLOW-WIDE LOG COLLECTOR'
emit "Version: $VERSION"
emit "Started: $(TZ=Asia/Kolkata date '+%Y-%m-%d %H:%M:%S IST')"
emit "Repository: $REPO_FULL"
emit "Workflow: ${GITHUB_WORKFLOW:-unknown}"
emit "Run ID: $RUN_ID | Attempt: $ATTEMPT"
emit "Commit: ${GITHUB_SHA:-unknown} | Ref: ${GITHUB_REF:-unknown} | Event: ${GITHUB_EVENT_NAME:-unknown}"
emit "Runner: ${RUNNER_NAME:-unknown} | OS: ${RUNNER_OS:-unknown} | Arch: ${RUNNER_ARCH:-unknown}"
emit "GITHUB_JOB: ${GITHUB_JOB:-unknown}"
emit "Requested release tag: ${TAG:-<none; run ID fallback>}"
emit "API: $API | Version: $API_VERSION"
emit "Report: $REPORT"
emit 'curl verbosity: full --trace-ascii for API GETs; --verbose for log payload transfers and mutations; headers and transfer metadata captured.'
emit 'HTTP diagnostics are emitted verbatim; actual step-log bodies are preserved exactly as downloaded.'

if fetch_jobs; then
  if ! process_jobs; then emit 'ERROR: Unexpected job-processing failure; continuing to publish partial report.'; ERRORS=$((ERRORS+1)); fi
else emit 'WARNING: Job discovery failed; continuing to publish diagnostics collected so far.'; fi

emit ''; emit '================ COLLECTION SUMMARY ================'
emit "Jobs discovered: $JOBS"; emit "Step log attempts: $ATTEMPTS"; emit "Step logs retrieved: $SUCCEEDED"; emit "Step log failures: $FAILED"; emit "Steps excluded (not completed/skipped): $SKIPPED"; emit "Whole-job fallbacks: $FALLBACKS"; emit "Step-log bytes: $BYTES"; emit "Other errors: $ERRORS"
emit "Collection finished: $(TZ=Asia/Kolkata date '+%Y-%m-%d %H:%M:%S IST')"

if (( DRY_RUN )); then emit 'DRY RUN: release operations skipped.'
elif select_release; then publish_report || true
else emit 'ERROR: release selection failed; report remains available locally.'; fi

emit ''; emit '================ FINAL RESULT ================'
emit "Report: $REPORT"; emit "Jobs: $JOBS | Retrieved step logs: $SUCCEEDED/$ATTEMPTS | Failed step logs: $FAILED | Other errors: $ERRORS"
[[ -z "${RELEASE_HTML:-}" ]] || emit "Release: $RELEASE_HTML"
if (( ERRORS > 0 || FAILED > 0 )); then emit 'COLLECTOR RESULT: PARTIAL/FAILED'; exit 1; fi
emit 'COLLECTOR RESULT: SUCCESS'; exit 0
\\nFallback tag: '"$RUN_ID"; fi
      jq -n --arg tag "$RUN_ID" --arg name "Workflow logs — run $RUN_ID (attempt $ATTEMPT)" \
        --arg body "$release_notes" --arg target "${GITHUB_SHA:-main}" \
        '{tag_name:$tag,target_commitish:$target,name:$name,body:$body,draft:false,prerelease:false,make_latest:true}' > "$body"
      curl_call "Create fallback release $RUN_ID at workflow commit" POST "$API/repos/$OWNER/$REPO/releases" "$response" api "$body" application/json
      if [[ "$STATUS" == 201 ]] && jq -e '.id and .upload_url' "$response" >/dev/null; then
        cp "$response" "$WORK/selected-release.json"; body_to_report 'CREATE RELEASE RESPONSE' "$response"
      elif [[ "$STATUS" == 403 || "$STATUS" == 404 ]]; then
        body_to_report 'CREATE RELEASE AT WORKFLOW COMMIT FAILED; RETRYING DEFAULT BRANCH' "$response"
        emit 'Retrying release creation without target_commitish so GitHub uses the repository default branch.'
        jq -n --arg tag "$RUN_ID" --arg name "Workflow logs — run $RUN_ID (attempt $ATTEMPT)" \
          --arg body "Workflow-wide diagnostic logs. Repository: $REPO_FULL; run: $RUN_ID; attempt: $ATTEMPT; workflow: ${GITHUB_WORKFLOW:-unknown}; commit: ${GITHUB_SHA:-unknown}. Release tag target defaults to the repository default branch." \
          '{tag_name:$tag,name:$name,body:$body,draft:false,prerelease:false,make_latest:"true"}' > "$body"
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
  local asset="workflow-logs-${RUN_ID}-attempt-${ATTEMPT}.txt" assets="$WORK/assets.json" old_id name_encoded endpoint
  local delete_body="$WORK/delete.json" upload_body="$WORK/upload.json" verify="$WORK/verify.json" size actual_size
  size="$(wc -c < "$REPORT" | tr -d ' ')"
  curl_call 'List release assets' GET "$API/repos/$OWNER/$REPO/releases/$RELEASE_ID/assets?per_page=100" "$assets" api
  [[ "$STATUS" == 200 && "$CURL_RC" == 0 ]] || { body_to_report 'LIST ASSETS ERROR' "$assets"; ERRORS=$((ERRORS+1)); return 1; }
  body_to_report 'CURRENT RELEASE ASSETS' "$assets"
  old_id="$(jq -r --arg n "$asset" '.[]?|select(.name==$n)|.id' "$assets" | head -n1)"
  if [[ -n "$old_id" ]]; then
    curl_call "Delete existing asset $asset" DELETE "$API/repos/$OWNER/$REPO/releases/assets/$old_id" "$delete_body" api
    [[ "$STATUS" == 204 || "$STATUS" == 200 ]] || { body_to_report 'DELETE ASSET ERROR' "$delete_body"; ERRORS=$((ERRORS+1)); return 1; }
  fi

  name_encoded="$(jq -rn --arg n "$asset" '$n|@uri')"; endpoint="$UPLOAD_URL?name=$name_encoded"
  emit "Initial upload snapshot size: $size bytes"
  curl_call "Initial upload of combined report $asset" POST "$endpoint" "$upload_body" upload "$REPORT" 'text/plain; charset=utf-8'
  body_to_report 'INITIAL UPLOAD RESPONSE' "$upload_body"
  [[ "$STATUS" == 201 && "$CURL_RC" == 0 ]] || { ERRORS=$((ERRORS+1)); return 1; }

  curl_call 'Verify initial release asset upload' GET "$API/repos/$OWNER/$REPO/releases/$RELEASE_ID" "$verify" api
  if [[ "$STATUS" == 200 ]]; then
    body_to_report 'INITIAL UPLOAD VERIFICATION METADATA' "$verify"
  else
    body_to_report 'INITIAL UPLOAD VERIFICATION ERROR' "$verify"; ERRORS=$((ERRORS+1)); return 1
  fi

  # Include the initial upload and verification diagnostics in the final asset.
  # A final replacement upload follows. Its response is printed to the Actions
  # console; appending it to the same file after upload would make the asset stale.
  emit 'Final snapshot note: this report includes the initial asset-upload response and verification. The final replacement upload response is shown in the Actions console.'
  old_id="$(jq -r --arg n "$asset" '.assets[]?|select(.name==$n)|.id' "$verify" | head -n1)"
  if [[ -n "$old_id" ]]; then
    curl_call "Replace initial snapshot asset $asset" DELETE "$API/repos/$OWNER/$REPO/releases/assets/$old_id" "$delete_body" api
    [[ "$STATUS" == 204 || "$STATUS" == 200 ]] || { body_to_report 'FINAL REPLACEMENT DELETE ERROR' "$delete_body"; ERRORS=$((ERRORS+1)); return 1; }
  fi

  size="$(wc -c < "$REPORT" | tr -d ' ')"
  REPORT_APPEND=0
  emit "Final report snapshot: $size bytes; uploading replacement asset now."
  curl_call "Final upload of combined report $asset" POST "$endpoint" "$upload_body" upload "$REPORT" 'text/plain; charset=utf-8'
  body_to_report 'FINAL UPLOAD RESPONSE (ACTIONS CONSOLE)' "$upload_body"
  if [[ "$STATUS" != 201 || "$CURL_RC" != 0 ]]; then
    REPORT_APPEND=1; body_to_report 'FINAL UPLOAD FAILURE DETAILS' "$upload_body"; ERRORS=$((ERRORS+1)); return 1
  fi

  curl_call 'Verify final release asset' GET "$API/repos/$OWNER/$REPO/releases/$RELEASE_ID" "$verify" api
  if [[ "$STATUS" == 200 ]]; then
    actual_size="$(jq -r --arg n "$asset" '.assets[]?|select(.name==$n)|.size' "$verify" | head -n1)"
    if [[ "$actual_size" == "$size" ]]; then
      emit "FINAL UPLOAD VERIFIED: $asset ($actual_size bytes); uploaded file matches the final report snapshot."
    else
      emit "ERROR: final asset size mismatch; expected=$size actual=${actual_size:-missing}"
      ERRORS=$((ERRORS+1))
    fi
  else
    emit "ERROR: final release verification failed (HTTP $STATUS)"
    body_to_report 'FINAL VERIFICATION RESPONSE (ACTIONS CONSOLE)' "$verify"
    ERRORS=$((ERRORS+1))
  fi
  # Keep REPORT_APPEND=0: the on-disk report now matches the final uploaded asset.
}

emit '================================================================'
emit 'GITHUB ACTIONS WORKFLOW-WIDE LOG COLLECTOR'
emit "Version: $VERSION"
emit "Started: $(TZ=Asia/Kolkata date '+%Y-%m-%d %H:%M:%S IST')"
emit "Repository: $REPO_FULL"
emit "Workflow: ${GITHUB_WORKFLOW:-unknown}"
emit "Run ID: $RUN_ID | Attempt: $ATTEMPT"
emit "Commit: ${GITHUB_SHA:-unknown} | Ref: ${GITHUB_REF:-unknown} | Event: ${GITHUB_EVENT_NAME:-unknown}"
emit "Runner: ${RUNNER_NAME:-unknown} | OS: ${RUNNER_OS:-unknown} | Arch: ${RUNNER_ARCH:-unknown}"
emit "GITHUB_JOB: ${GITHUB_JOB:-unknown}"
emit "Requested release tag: ${TAG:-<none; run ID fallback>}"
emit "API: $API | Version: $API_VERSION"
emit "Report: $REPORT"
emit 'curl verbosity: full --trace-ascii for API GETs; --verbose for log payload transfers and mutations; headers and transfer metadata captured.'
emit 'HTTP diagnostics are emitted verbatim; actual step-log bodies are preserved exactly as downloaded.'

if fetch_jobs; then
  if ! process_jobs; then emit 'ERROR: Unexpected job-processing failure; continuing to publish partial report.'; ERRORS=$((ERRORS+1)); fi
else emit 'WARNING: Job discovery failed; continuing to publish diagnostics collected so far.'; fi

emit ''; emit '================ COLLECTION SUMMARY ================'
emit "Jobs discovered: $JOBS"; emit "Step log attempts: $ATTEMPTS"; emit "Step logs retrieved: $SUCCEEDED"; emit "Step log failures: $FAILED"; emit "Steps excluded (not completed/skipped): $SKIPPED"; emit "Whole-job fallbacks: $FALLBACKS"; emit "Step-log bytes: $BYTES"; emit "Other errors: $ERRORS"
emit "Collection finished: $(TZ=Asia/Kolkata date '+%Y-%m-%d %H:%M:%S IST')"

if (( DRY_RUN )); then emit 'DRY RUN: release operations skipped.'
elif select_release; then publish_report || true
else emit 'ERROR: release selection failed; report remains available locally.'; fi

emit ''; emit '================ FINAL RESULT ================'
emit "Report: $REPORT"; emit "Jobs: $JOBS | Retrieved step logs: $SUCCEEDED/$ATTEMPTS | Failed step logs: $FAILED | Other errors: $ERRORS"
[[ -z "${RELEASE_HTML:-}" ]] || emit "Release: $RELEASE_HTML"
if (( ERRORS > 0 || FAILED > 0 )); then emit 'COLLECTOR RESULT: PARTIAL/FAILED'; exit 1; fi
emit 'COLLECTOR RESULT: SUCCESS'; exit 0
