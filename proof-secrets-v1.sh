set +x
set -euo pipefail

if ! [[ "$PROOF_SYNC_INTENT_ID" =~ ^[0-9a-fA-F]{8}(-[0-9a-fA-F]{4}){3}-[0-9a-fA-F]{12}$ ]]; then
  echo '::error::intent-id must be the approved Proof sync UUID'
  exit 1
fi
if ! [[ "$PROOF_SYNC_NAMES" =~ ^[A-Z_][A-Z0-9_]*(,[A-Z_][A-Z0-9_]*){0,9}$ ]]; then
  echo '::error::names must be 1 to 10 comma-separated uppercase secret names'
  exit 1
fi
IFS=, read -r -a names <<< "$PROOF_SYNC_NAMES"
declare -A seen=()
for name in "${names[@]}"; do
  if [[ -n "${seen[$name]:-}" ]]; then
    echo '::error::names must not contain duplicates'
    exit 1
  fi
  seen[$name]=1
done

token=${BLACKSMITH_MONITORING_TOKEN:-}
if [ -z "$token" ] || [ "$token" = unset ]; then
  echo '::error::useblacksmith/set-secrets only works on Blacksmith runners (runs-on: blacksmith-*)'
  exit 1
fi
if ! command -v jq >/dev/null; then
  echo '::error::jq is required on the runner'
  exit 1
fi

values=()
# Match PHP trim() for blank detection only. Environment variables cannot contain NUL.
blank=$' \t\n\r\v'
for name in "${names[@]}"; do
  var="PROOF_SYNC_SECRET_$name"
  value=${!var-}
  if [[ "$value" != *[!$blank]* ]]; then
    values+=('')
    continue
  fi
  masked=${value//%/%25}
  masked=${masked//$'\r'/%0D}
  masked=${masked//$'\n'/%0A}
  printf '::add-mask::%s\n' "$masked"
  values+=("$value")
done

backend=${BLACKSMITH_BACKEND_URL:-https://api.blacksmith.sh}
umask 077
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
printf 'Authorization: Bearer %s\n' "$token" > "$tmp/headers"
for i in "${!names[@]}"; do
  printf '%s\0%s\0' "${names[$i]}" "${values[$i]}"
done | jq -Rsc --arg intent_id "$PROOF_SYNC_INTENT_ID" '
  split("\u0000") as $fields
  | reduce range(0; $fields | length - 1; 2) as $i (
      {intent_id: $intent_id, values: {}, not_found: []};
      $fields[$i] as $name | $fields[$i + 1] as $value
      | if $value == "" then .not_found += [$name] else .values[$name] = $value end
    )' > "$tmp/body"

# The verification endpoint asks for 10 seconds on a 503. Retry only that status.
for delay in 10 20 40 0; do
  if ! status=$(curl -q -s --max-time 30 -o "$tmp/response" -w '%{http_code}' \
    -X PUT -H @"$tmp/headers" -H 'Content-Type: application/json' -H 'Accept: application/json' \
    --data-binary @"$tmp/body" "${backend%/}/api/codesmith/runner/proof-secrets/v1"); then
    echo '::error::Could not deliver Proof secret receipt'
    exit 1
  fi
  case "$status" in
    200) break ;;
    503) if [ "$delay" -gt 0 ]; then sleep "$delay"; continue; fi ;;
  esac
  printf '::error::Proof secret receipt was not accepted (HTTP %s)\n' "$status"
  exit 1
done

not_found=$(jq -c '.not_found' "$tmp/body")
# Only report names actually submitted in values, never arbitrary response strings.
unusable=$(jq -ces --slurpfile request "$tmp/body" '
  if length == 1 and (.[0] | type == "object") then
    .[0].unusable | select(type == "array")
    | select(all(.[]; type == "string" and (. as $name | $request[0].values | has($name))))
  else empty end' "$tmp/response" 2>/dev/null) || unusable='[]'
printf 'not_found=%s\n' "$not_found" >> "$GITHUB_OUTPUT"
report=$(printf 'Not found (absent or blank): %s\nUnusable (rejected by the backend): %s' "$not_found" "$unusable")
printf 'Proof secret receipt accepted.\n%s\n' "$report"
if [[ -n "${GITHUB_STEP_SUMMARY:-}" ]]; then
  printf '### Proof secret sync\n\n%s\n' "$report" >> "$GITHUB_STEP_SUMMARY"
fi
