#!/usr/bin/env bash
set -euo pipefail

# ── Config helpers ────────────────────────────────────────────────────────────

plugin_read_config() {
  local key="$1"
  local default="${2:-}"
  local var="BUILDKITE_PLUGIN_LAST9_DEPLOYMENT_MARKER_${key}"
  echo "${!var:-${default}}"
}

# ── Token exchange ─────────────────────────────────────────────────────────────

last9_get_access_token() {
  local api_base_url="$1"
  local refresh_token="$2"

  # Use jq to build the payload so token value is safely JSON-encoded
  local token_payload
  token_payload=$(jq --null-input \
    --arg refresh_token "${refresh_token}" \
    '{"refresh_token": $refresh_token, "grant_type": "refresh_token"}')

  local tmp_file
  tmp_file=$(mktemp)
  # shellcheck disable=SC2064
  trap "rm -f ${tmp_file}" RETURN

  local http_code
  http_code=$(curl --silent --output "${tmp_file}" --write-out "%{http_code}" \
    --request POST \
    --header "Content-Type: application/json" \
    --data-raw "${token_payload}" \
    "${api_base_url}/api/v4/oauth/access_token")

  if [[ "${http_code}" -lt 200 || "${http_code}" -ge 300 ]]; then
    echo "last9: token exchange failed (HTTP ${http_code}): $(cat "${tmp_file}")" >&2
    return 1
  fi

  jq --raw-output '.access_token' "${tmp_file}"
}

# ── Attribute collection ───────────────────────────────────────────────────────

last9_build_attributes() {
  local service_name="$1"
  local env="$2"
  local result="$3"
  local duration_ms="${4:-}"

  jq --null-input \
    --arg service                   "${service_name}" \
    --arg env                       "${env}" \
    --arg result                    "${result}" \
    --arg pipeline_slug             "${BUILDKITE_PIPELINE_SLUG:-}" \
    --arg pipeline_name             "${BUILDKITE_PIPELINE_NAME:-}" \
    --arg build_id                  "${BUILDKITE_BUILD_ID:-}" \
    --arg build_number              "${BUILDKITE_BUILD_NUMBER:-}" \
    --arg build_url                 "${BUILDKITE_BUILD_URL:-}" \
    --arg commit_sha                "${BUILDKITE_COMMIT:-}" \
    --arg branch                    "${BUILDKITE_BRANCH:-}" \
    --arg tag                       "${BUILDKITE_TAG:-}" \
    --arg commit_msg                "${BUILDKITE_MESSAGE:-}" \
    --arg actor                     "${BUILDKITE_BUILD_CREATOR:-${BUILDKITE_BUILD_AUTHOR:-}}" \
    --arg step_label                "${BUILDKITE_LABEL:-}" \
    --arg step_key                  "${BUILDKITE_STEP_KEY:-}" \
    --arg job_id                    "${BUILDKITE_JOB_ID:-}" \
    --arg source                    "${BUILDKITE_SOURCE:-}" \
    --arg retry_count               "${BUILDKITE_RETRY_COUNT:-}" \
    --arg triggered_from_build_id   "${BUILDKITE_TRIGGERED_FROM_BUILD_ID:-}" \
    --arg rebuilt_from_build_id     "${BUILDKITE_REBUILT_FROM_BUILD_ID:-}" \
    --arg duration_ms               "${duration_ms}" \
    '{
      service:                  $service,
      env:                      $env,
      result:                   $result,
      pipeline_slug:            $pipeline_slug,
      pipeline_name:            $pipeline_name,
      build_id:                 $build_id,
      build_number:             $build_number,
      build_url:                $build_url,
      commit_sha:               $commit_sha,
      branch:                   $branch,
      tag:                      $tag,
      commit_message:           $commit_msg,
      summary:                  ($commit_msg
                                  | gsub("\r\n?"; "\n")
                                  | split("\n")
                                  | map(gsub("^\\s+|\\s+$"; ""))
                                  | map(select(length > 0))
                                  | join("; ")
                                  | if length > 512 then (.[0:511] + "…") else . end),
      actor:                    $actor,
      step_label:               $step_label,
      step_key:                 $step_key,
      job_id:                   $job_id,
      source:                   $source,
      retry_count:              $retry_count,
      triggered_from_build_id:  $triggered_from_build_id,
      rebuilt_from_build_id:    $rebuilt_from_build_id,
      duration_ms:              $duration_ms
    }
    | with_entries(select(.value != ""))'
}

# ── Payload builder ────────────────────────────────────────────────────────────

last9_build_payload() {
  local event_name="$1"
  local event_state="$2"
  local attributes_json="$3"
  local data_source_name="$4"

  local payload
  payload=$(jq --null-input \
    --arg event_name      "${event_name}" \
    --arg event_state     "${event_state}" \
    --arg timestamp       "$(date -u +"%Y-%m-%dT%H:%M:%SZ")" \
    --argjson attributes  "${attributes_json}" \
    '{
      event_name:  $event_name,
      event_state: $event_state,
      timestamp:   $timestamp,
      attributes:  $attributes
    }')

  if [[ -n "${data_source_name}" ]]; then
    payload=$(echo "${payload}" | jq --arg dsn "${data_source_name}" '. + {data_source_name: $dsn}')
  fi

  echo "${payload}"
}

# ── HTTP send with retry ───────────────────────────────────────────────────────

last9_send_event() {
  local api_base_url="$1"
  local org_slug="$2"
  local access_token="$3"
  local payload="$4"
  local max_attempts="$5"
  local backoff_ms="$6"
  local max_backoff_ms="$7"

  local attempt=1
  local wait_ms="${backoff_ms}"

  while true; do
    local http_code
    http_code=$(curl --silent --output /dev/stderr --write-out "%{http_code}" \
      --request PUT \
      --header "Content-Type: application/json" \
      --header "X-LAST9-API-TOKEN: Bearer ${access_token}" \
      --data-raw "${payload}" \
      "${api_base_url}/api/v4/organizations/${org_slug}/change_events")

    if [[ "${http_code}" -ge 200 && "${http_code}" -lt 300 ]]; then
      return 0
    fi

    # Do not retry on client errors (4xx) other than 429 (rate limit)
    if [[ "${http_code}" -ge 400 && "${http_code}" -lt 500 && "${http_code}" -ne 429 ]]; then
      echo "last9: API returned client error ${http_code}, not retrying" >&2
      return 1
    fi

    if [[ "${attempt}" -ge "${max_attempts}" ]]; then
      echo "last9: API call failed after ${max_attempts} attempts (last status: ${http_code})" >&2
      return 1
    fi

    local sleep_sec
    sleep_sec="$(echo "scale=3; ${wait_ms}/1000" | bc)"
    echo "last9: attempt ${attempt}/${max_attempts} failed (status ${http_code}), retrying in ${sleep_sec}s..." >&2
    sleep "${sleep_sec}"

    # Exponential backoff, capped at max_backoff_ms
    wait_ms=$(( wait_ms * 2 ))
    if [[ "${wait_ms}" -gt "${max_backoff_ms}" ]]; then
      wait_ms="${max_backoff_ms}"
    fi

    attempt=$(( attempt + 1 ))
  done
}

# ── Entrypoints ───────────────────────────────────────────────────────────────

last9_send_start_marker() {
  local refresh_token org_slug api_base_url env service_name event_name data_source_name
  local max_attempts backoff_ms max_backoff_ms

  refresh_token=$(plugin_read_config "REFRESH_TOKEN")
  org_slug=$(plugin_read_config "ORG_SLUG")
  env=$(plugin_read_config "ENV")
  service_name=$(plugin_read_config "SERVICE" "${BUILDKITE_PIPELINE_SLUG:-unknown}")
  event_name=$(plugin_read_config "EVENT_NAME" "deployment")
  data_source_name=$(plugin_read_config "DATA_SOURCE_NAME" "")
  api_base_url=$(plugin_read_config "API_BASE_URL" "https://app.last9.io")
  max_attempts=$(plugin_read_config "MAX_RETRY_ATTEMPTS" "3")
  backoff_ms=$(plugin_read_config "RETRY_BACKOFF_MS" "1000")
  max_backoff_ms=$(plugin_read_config "MAX_RETRY_BACKOFF_MS" "30000")

  echo "--- :last9: Sending deployment start marker to Last9"

  local access_token
  access_token=$(last9_get_access_token "${api_base_url}" "${refresh_token}")

  # result and duration_ms are empty for start — omitted by the jq filter
  local attributes
  attributes=$(last9_build_attributes "${service_name}" "${env}" "" "")

  local payload
  payload=$(last9_build_payload "${event_name}" "start" "${attributes}" "${data_source_name}")

  last9_send_event \
    "${api_base_url}" \
    "${org_slug}" \
    "${access_token}" \
    "${payload}" \
    "${max_attempts}" \
    "${backoff_ms}" \
    "${max_backoff_ms}"

  echo "last9: deployment start marker sent (env=${env}, service=${service_name})"
}

last9_send_deployment_marker() {
  local exit_status="${1:-0}"

  local refresh_token
  local org_slug api_base_url env service_name event_name data_source_name
  local max_attempts backoff_ms max_backoff_ms

  refresh_token=$(plugin_read_config "REFRESH_TOKEN")
  org_slug=$(plugin_read_config "ORG_SLUG")
  env=$(plugin_read_config "ENV")
  service_name=$(plugin_read_config "SERVICE" "${BUILDKITE_PIPELINE_SLUG:-unknown}")
  event_name=$(plugin_read_config "EVENT_NAME" "deployment")
  data_source_name=$(plugin_read_config "DATA_SOURCE_NAME" "")
  api_base_url=$(plugin_read_config "API_BASE_URL" "https://app.last9.io")
  max_attempts=$(plugin_read_config "MAX_RETRY_ATTEMPTS" "3")
  backoff_ms=$(plugin_read_config "RETRY_BACKOFF_MS" "1000")
  max_backoff_ms=$(plugin_read_config "MAX_RETRY_BACKOFF_MS" "30000")

  # Normalize exit_status to integer; treat non-numeric values as failure
  local exit_code
  if [[ "${exit_status}" =~ ^[0-9]+$ ]]; then
    exit_code="${exit_status}"
  else
    echo "last9: WARNING: unexpected exit status '${exit_status}', treating as failure" >&2
    exit_code=1
  fi

  local result
  if [[ "${exit_code}" -eq 0 ]]; then
    result="success"
  else
    result="failure"
  fi

  # Compute deployment duration if pre-command hook recorded a start time
  local duration_ms=""
  if [[ -n "${LAST9_DEPLOYMENT_START_MS:-}" && "${LAST9_DEPLOYMENT_START_MS}" =~ ^[0-9]+$ ]]; then
    duration_ms=$(( $(date +%s%3N) - LAST9_DEPLOYMENT_START_MS ))
  fi

  echo "--- :last9: Sending deployment marker to Last9 (${result})"

  local access_token
  access_token=$(last9_get_access_token "${api_base_url}" "${refresh_token}")

  local attributes
  attributes=$(last9_build_attributes "${service_name}" "${env}" "${result}" "${duration_ms}")

  local payload
  payload=$(last9_build_payload "${event_name}" "stop" "${attributes}" "${data_source_name}")

  last9_send_event \
    "${api_base_url}" \
    "${org_slug}" \
    "${access_token}" \
    "${payload}" \
    "${max_attempts}" \
    "${backoff_ms}" \
    "${max_backoff_ms}"

  echo "last9: deployment marker sent (result=${result}, env=${env}, service=${service_name})"
}
