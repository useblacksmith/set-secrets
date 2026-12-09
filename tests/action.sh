#!/usr/bin/env bash
set -euo pipefail

cd "$(dirname "$0")/.."
export GITHUB_ACTION_PATH=$PWD
export BLACKSMITH_MONITORING_TOKEN=test-monitoring-token
export BLACKSMITH_BACKEND_URL=https://example.invalid/
export GITHUB_WORKFLOW_REF=example/repo/.github/workflows/test.yml@refs/heads/main
export PROOF_SYNC_INTENT_ID=8ae16977-e36d-418a-87d5-3394975b8469
export PROOF_SYNC_NAMES=ALPHA,BETA
export SET_SECRETS_MODE
SET_SECRETS_MODE=$(sed -n '/^  mode:$/,/^  secrets:$/s/^    default: //p' action.yml)
[[ "$SET_SECRETS_MODE" == legacy ]]
export SECRETS=''

export TEST_DIR
TEST_DIR=$(mktemp -d)
trap 'rm -rf "$TEST_DIR"' EXIT
export GITHUB_OUTPUT="$TEST_DIR/output"
export GITHUB_STEP_SUMMARY="$TEST_DIR/summary"
export PROOF_RESPONSE='{}'
sed -n '/run: |/,$p' action.yml | tail -n +2 | sed 's/^        //' > "$TEST_DIR/action.sh"

# Intercept the HTTP and clock boundaries. Exercise both modes through the action's actual Bash step.
curl() {
  local headers= body= url= method= response=/dev/null status
  while (($#)); do
    case "$1" in
      -H) [[ "$2" != @* ]] || headers=${2#@}; shift 2 ;;
      --data-binary) [[ "$2" == @* ]] || return 1; body=${2#@}; shift 2 ;;
      -X) method=$2; shift 2 ;;
      -o) response=$2; shift 2 ;;
      -w|--retry|--max-time) shift 2 ;;
      -q|-s|-sS|--retry-connrefused) shift ;;
      https://example.invalid/api/codesmith/runner/*) url=$1; shift ;;
      *) return 1 ;;
    esac
  done
  [[ "$method" == PUT && "$(<"$headers")" == 'Authorization: Bearer test-monitoring-token' ]] || return 1
  status=$(sed -n "$(($(wc -l < "$TEST_DIR/requests") + 1))p" "$TEST_DIR/statuses") || return 1
  [[ -n "$status" ]] || return 1
  printf '%s\n' "$url" >> "$TEST_DIR/requests"
  cp "$body" "$TEST_DIR/body"
  if [[ "$status" == 200 ]]; then
    if [[ "$url" == */proof-secrets/v1 ]]; then
      printf '%s' "$PROOF_RESPONSE" > "$response"
    else
      printf '%s' '{"created":["ALPHA"],"updated":["BETA"]}' > "$response"
    fi
  else
    printf '%s' '{"message":"never-display-this-body"}' > "$response"
  fi
  printf '%s' "$status"
}
sleep() { printf '%s\n' "$1" >> "$TEST_DIR/delays"; }
export -f curl sleep

run_action() {
  local expected_exit=$1 code=0
  shift
  : > "$GITHUB_OUTPUT"
  : > "$GITHUB_STEP_SUMMARY"
  : > "$TEST_DIR/requests"
  : > "$TEST_DIR/delays"
  printf '%s\n' "$@" > "$TEST_DIR/statuses"
  bash "$TEST_DIR/action.sh" > "$TEST_DIR/log" 2>&1 || code=$?
  if [[ "$code" != "$expected_exit" ]]; then
    printf 'Expected exit %s, got %s\n' "$expected_exit" "$code" >&2
    return 1
  fi
}

receipt() {
  local values=$1 missing=$2 requests=${3:-1}
  jq -e --arg intent "$PROOF_SYNC_INTENT_ID" --argjson values "$values" --argjson missing "$missing" \
    '. == {intent_id: $intent, values: $values, not_found: $missing}' "$TEST_DIR/body" > /dev/null
  [[ $(wc -l < "$TEST_DIR/requests") == "$requests" ]]
  [[ $(sort -u "$TEST_DIR/requests") == https://example.invalid/api/codesmith/runner/proof-secrets/v1 ]]
  [[ $(<"$GITHUB_OUTPUT") == "not_found=$missing" ]]
}

SECRETS=$'ALPHA=  first  \nBETA=second'
run_action 0 200
jq -e --arg ref "$GITHUB_WORKFLOW_REF" '. == {vars: {ALPHA: "first", BETA: "second"}, workflow_ref: $ref}' "$TEST_DIR/body" > /dev/null
[[ $(<"$TEST_DIR/requests") == https://example.invalid/api/codesmith/runner/env-vars ]]
[[ $(<"$GITHUB_OUTPUT") == $'created=["ALPHA"]\nupdated=["BETA"]' ]]
SECRETS=$'ALPHA=first\nBETA=  '
run_action 1
[[ ! -s "$TEST_DIR/requests" && $(<"$TEST_DIR/log") == *'BETA has an empty value'* ]]

SET_SECRETS_MODE=proof-secrets-v1
export PROOF_SYNC_SECRET_ALPHA='  proof%alpha  ' PROOF_SYNC_SECRET_BETA='proof-beta'
run_action 0 200
receipt '{"ALPHA":"  proof%alpha  ","BETA":"proof-beta"}' '[]'
[[ $(<"$TEST_DIR/log") == *'::add-mask::  proof%25alpha  '* && $(<"$TEST_DIR/log") != *'proof%alpha'* ]]
if grep -v '^::add-mask::' "$TEST_DIR/log" | grep -Eq 'proof%25alpha|proof-beta'; then
  echo 'Proof mode logged a secret outside a mask command' >&2
  exit 1
fi

unset PROOF_SYNC_SECRET_BETA
run_action 0 200
receipt '{"ALPHA":"  proof%alpha  "}' '["BETA"]'

unset PROOF_SYNC_SECRET_ALPHA
run_action 0 200
receipt '{}' '["ALPHA","BETA"]'

export PROOF_SYNC_SECRET_ALPHA=$' \t\v\r\n' PROOF_SYNC_SECRET_BETA='proof-beta'
run_action 0 200
receipt '{"BETA":"proof-beta"}' '["ALPHA"]'

report_contains() {
  grep -Fxq "$1" "$GITHUB_STEP_SUMMARY"
  grep -Fxq "$1" "$TEST_DIR/log"
}

PROOF_RESPONSE='{"not_found":["ALPHA"],"unusable":["BETA"],"unexpected":"never-display-this-body"}'
run_action 0 200
receipt '{"BETA":"proof-beta"}' '["ALPHA"]'
report_contains 'Not found (absent or blank): ["ALPHA"]'
report_contains 'Unusable (rejected by the backend): ["BETA"]'
if grep -q 'never-display-this-body' "$TEST_DIR/log" "$GITHUB_STEP_SUMMARY"; then
  echo 'Proof mode displayed the response body' >&2
  exit 1
fi

for PROOF_RESPONSE in '{}' 'not-json' '{"unusable":null}' '{"unusable":"BETA"}' \
  '{"unusable":["BETA",42]}' '{"unusable":["BETA","proof-beta"]}'; do
  run_action 0 200
  report_contains 'Unusable (rejected by the backend): []'
done

export PROOF_SYNC_SECRET_ALPHA=$'  first%line\r\nsecond line\n'
PROOF_RESPONSE='{"present":["ALPHA","BETA"],"unusable":[]}'
run_action 0 200
receipt '{"ALPHA":"  first%line\r\nsecond line\n","BETA":"proof-beta"}' '[]'
grep -Fxq '::add-mask::  first%25line%0D%0Asecond line%0A' "$TEST_DIR/log"
report_contains 'Unusable (rejected by the backend): []'

unset PROOF_SYNC_SECRET_ALPHA
PROOF_RESPONSE='{}'
run_action 0 503 200
receipt '{"BETA":"proof-beta"}' '["ALPHA"]' 2
[[ $(<"$TEST_DIR/delays") == 10 ]]

run_action 1 503 503 503 503
[[ $(wc -l < "$TEST_DIR/requests") == 4 && $(<"$TEST_DIR/delays") == $'10\n20\n40' ]]
[[ ! -s "$GITHUB_OUTPUT" ]]

for status in 403 409 422; do
  run_action 1 "$status"
  [[ $(<"$TEST_DIR/requests") == https://example.invalid/api/codesmith/runner/proof-secrets/v1 ]]
  [[ ! -s "$TEST_DIR/delays" && ! -s "$GITHUB_OUTPUT" ]]
  [[ $(<"$TEST_DIR/log") == *"HTTP $status"* && $(<"$TEST_DIR/log") != *'never-display-this-body'* ]]
done

printf 'set-secrets action tests passed\n'
