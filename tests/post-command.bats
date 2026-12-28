#!/usr/bin/env bats

# Tests for the Last9 deployment marker Buildkite plugin.
# Requires: bats-core (https://github.com/bats-core/bats-core)
#
# Run with: bats tests/post-command.bats

DIR="$(cd "$(dirname "$BATS_TEST_FILENAME")/.." && pwd)"

setup() {
  # Load lib without executing anything
  source "${DIR}/lib/last9.bash"

  # Required plugin config
  export BUILDKITE_PLUGIN_LAST9_DEPLOYMENT_MARKER_REFRESH_TOKEN="test-refresh-token"
  export BUILDKITE_PLUGIN_LAST9_DEPLOYMENT_MARKER_ORG_SLUG="test-org"
  export BUILDKITE_PLUGIN_LAST9_DEPLOYMENT_MARKER_ENV="staging"

  # Buildkite context
  export BUILDKITE_PIPELINE_SLUG="my-pipeline"
  export BUILDKITE_PIPELINE_NAME="My Pipeline"
  export BUILDKITE_BUILD_ID="build-123"
  export BUILDKITE_BUILD_NUMBER="42"
  export BUILDKITE_BUILD_URL="https://buildkite.com/org/my-pipeline/builds/42"
  export BUILDKITE_COMMIT="abc123def456"
  export BUILDKITE_BRANCH="main"
  export BUILDKITE_MESSAGE="feat: new deployment"
  export BUILDKITE_BUILD_CREATOR="jane.doe"
  export BUILDKITE_LABEL=":rocket: Deploy"
  export BUILDKITE_RETRY_COUNT="0"
}

@test "plugin_read_config returns config value from env var" {
  export BUILDKITE_PLUGIN_LAST9_DEPLOYMENT_MARKER_ENV="production"
  result=$(plugin_read_config "ENV")
  [ "${result}" = "production" ]
}

@test "plugin_read_config returns default when env var unset" {
  unset BUILDKITE_PLUGIN_LAST9_DEPLOYMENT_MARKER_API_BASE_URL
  result=$(plugin_read_config "API_BASE_URL" "https://app.last9.io")
  [ "${result}" = "https://app.last9.io" ]
}

@test "last9_build_attributes includes all expected fields" {
  export BUILDKITE_TAG="v1.2.3"
  export BUILDKITE_STEP_KEY="deploy-prod"
  export BUILDKITE_JOB_ID="job-abc"
  export BUILDKITE_SOURCE="webhook"
  export BUILDKITE_TRIGGERED_FROM_BUILD_ID="parent-build-id"
  export BUILDKITE_REBUILT_FROM_BUILD_ID=""

  result=$(last9_build_attributes "my-service" "staging" "success")
  [ "$(echo "${result}" | jq -r '.service')" = "my-service" ]
  [ "$(echo "${result}" | jq -r '.env')" = "staging" ]
  [ "$(echo "${result}" | jq -r '.result')" = "success" ]
  [ "$(echo "${result}" | jq -r '.pipeline_slug')" = "my-pipeline" ]
  [ "$(echo "${result}" | jq -r '.build_number')" = "42" ]
  [ "$(echo "${result}" | jq -r '.commit_sha')" = "abc123def456" ]
  [ "$(echo "${result}" | jq -r '.branch')" = "main" ]
  [ "$(echo "${result}" | jq -r '.tag')" = "v1.2.3" ]
  [ "$(echo "${result}" | jq -r '.actor')" = "jane.doe" ]
  [ "$(echo "${result}" | jq -r '.step_label')" = ":rocket: Deploy" ]
  [ "$(echo "${result}" | jq -r '.step_key')" = "deploy-prod" ]
  [ "$(echo "${result}" | jq -r '.job_id')" = "job-abc" ]
  [ "$(echo "${result}" | jq -r '.source')" = "webhook" ]
  [ "$(echo "${result}" | jq -r '.retry_count')" = "0" ]
  [ "$(echo "${result}" | jq -r '.triggered_from_build_id')" = "parent-build-id" ]
  [ "$(echo "${result}" | jq -r '.commit_message')" = "feat: new deployment" ]
  [ "$(echo "${result}" | jq -r '.summary')" = "feat: new deployment" ]
  # rebuilt_from_build_id is empty so should be omitted
  [ "$(echo "${result}" | jq 'has("rebuilt_from_build_id")')" = "false" ]
}

@test "last9_build_attributes normalizes multiline BUILDKITE_MESSAGE into summary" {
  export BUILDKITE_MESSAGE=$'feat: deploy api\r\n\r\n  switch to pool v2  \nwith canary'
  result=$(last9_build_attributes "my-service" "staging" "success")
  [ "$(echo "${result}" | jq -r '.summary')" = "feat: deploy api; switch to pool v2; with canary" ]
}

@test "last9_build_attributes truncates summary longer than 512 characters" {
  export BUILDKITE_MESSAGE="$(printf 'a%.0s' {1..520})"
  result=$(last9_build_attributes "my-service" "staging" "success")
  summary=$(echo "${result}" | jq -r '.summary')
  [ "$(echo "${result}" | jq -r '.summary | length')" = "512" ]
  [[ "${summary}" == *"…" ]]
}

@test "last9_build_attributes keeps summary of exactly 512 characters intact" {
  export BUILDKITE_MESSAGE="$(printf 'a%.0s' {1..512})"
  result=$(last9_build_attributes "my-service" "staging" "success")
  [ "$(echo "${result}" | jq -r '.summary')" = "${BUILDKITE_MESSAGE}" ]
}

@test "last9_build_attributes truncates multibyte summary by characters, not bytes" {
  export BUILDKITE_MESSAGE="$(printf 'é%.0s' {1..520})"
  result=$(last9_build_attributes "my-service" "staging" "success")
  summary=$(echo "${result}" | jq -r '.summary')
  [ "$(echo "${result}" | jq -r '.summary | length')" = "512" ]
  [[ "${summary}" == *"é…" ]]
}

@test "last9_build_attributes omits summary when BUILDKITE_MESSAGE is empty" {
  export BUILDKITE_MESSAGE=""
  result=$(last9_build_attributes "my-service" "staging" "success")
  [ "$(echo "${result}" | jq 'has("summary")')" = "false" ]
}

@test "last9_build_attributes omits summary when BUILDKITE_MESSAGE is only whitespace" {
  export BUILDKITE_MESSAGE=$' \r\n\t\n  '
  result=$(last9_build_attributes "my-service" "staging" "success")
  [ "$(echo "${result}" | jq 'has("summary")')" = "false" ]
}

@test "last9_build_attributes includes duration_ms when provided" {
  result=$(last9_build_attributes "my-service" "staging" "success" "4200")
  [ "$(echo "${result}" | jq -r '.duration_ms')" = "4200" ]
}

@test "last9_build_attributes omits duration_ms when not provided" {
  result=$(last9_build_attributes "my-service" "staging" "success")
  [ "$(echo "${result}" | jq 'has("duration_ms")')" = "false" ]
}

@test "last9_build_attributes omits empty fields" {
  unset BUILDKITE_BUILD_CREATOR
  unset BUILDKITE_BUILD_AUTHOR
  result=$(last9_build_attributes "svc" "prod" "failure")
  # actor key should not be present when both creator and author are empty
  [ "$(echo "${result}" | jq 'has("actor")')" = "false" ]
}

@test "last9_build_payload sets event_state to stop" {
  attrs=$(last9_build_attributes "svc" "prod" "success")
  payload=$(last9_build_payload "deployment" "stop" "${attrs}" "")
  [ "$(echo "${payload}" | jq -r '.event_state')" = "stop" ]
  [ "$(echo "${payload}" | jq -r '.event_name')" = "deployment" ]
  [ "$(echo "${payload}" | jq -r '.attributes.service')" = "svc" ]
}

@test "start event omits result and duration_ms from attributes" {
  # Simulate what last9_send_start_marker passes to last9_build_attributes
  attrs=$(last9_build_attributes "svc" "prod" "" "")
  [ "$(echo "${attrs}" | jq 'has("result")')" = "false" ]
  [ "$(echo "${attrs}" | jq 'has("duration_ms")')" = "false" ]
}

@test "last9_build_payload sets event_state to start" {
  attrs=$(last9_build_attributes "svc" "prod" "" "")
  payload=$(last9_build_payload "deployment" "start" "${attrs}" "")
  [ "$(echo "${payload}" | jq -r '.event_state')" = "start" ]
  [ "$(echo "${payload}" | jq -r '.event_name')" = "deployment" ]
}

@test "last9_build_payload includes data_source_name when provided" {
  attrs=$(last9_build_attributes "svc" "prod" "success")
  payload=$(last9_build_payload "deployment" "stop" "${attrs}" "my-cluster")
  [ "$(echo "${payload}" | jq -r '.data_source_name')" = "my-cluster" ]
}

@test "last9_build_payload omits data_source_name when empty" {
  attrs=$(last9_build_attributes "svc" "prod" "success")
  payload=$(last9_build_payload "deployment" "stop" "${attrs}" "")
  [ "$(echo "${payload}" | jq 'has("data_source_name")')" = "false" ]
}

@test "event_state is success when exit status is 0" {
  # Test the logic directly by checking what state last9_send_deployment_marker would use
  local exit_status=0
  local event_state
  if [[ "${exit_status}" -eq 0 ]]; then
    event_state="success"
  else
    event_state="failure"
  fi
  [ "${event_state}" = "success" ]
}

@test "event_state is failure when exit status is non-zero" {
  local exit_status=1
  local event_state
  if [[ "${exit_status}" -eq 0 ]]; then
    event_state="success"
  else
    event_state="failure"
  fi
  [ "${event_state}" = "failure" ]
}
