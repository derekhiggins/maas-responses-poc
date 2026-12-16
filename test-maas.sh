#!/usr/bin/env bash
# Run with kubectl -n maas-target port-forward svc/tenant 18085:8080
set -euo pipefail
base=http://127.0.0.1:18085/v1

request() {
    local expected=$1 subject=$2 path=$3 result
    shift 3
    result=$(curl -sS --max-time 30 -w $'\n%{http_code}' \
        -H "x-poc-subject: $subject" "$base/$path" "$@")
    if [[ ${result##*$'\n'} != "$expected" ]]; then
        echo "$subject $path: expected $expected, got $result" >&2
        exit 1
    fi
    printf '%s\n' "${result%$'\n'*}"
}

request 200 alice chat/completions --json \
    '{"model":"test-model","messages":[{"role":"user","content":"Hello"}],"max_tokens":8}' |
    jq -e '.object == "chat.completion" and (.choices | length > 0)' >/dev/null
echo "PASS direct Chat Completions"

turn='{"model":"test-model","input":"Hello","max_output_tokens":8,"store":true}'
request 401 "" responses --json "$turn" | jq -e '.error.code == "missing_state_owner"' >/dev/null
first=$(request 200 alice responses --json "$turn")
id=$(jq -er 'select(.object == "response" and .status == "completed") | .id' <<<"$first")
request 200 alice "responses/$id" | jq -e --arg id "$id" '.id == $id' >/dev/null
request 404 bob "responses/$id" >/dev/null
next=$(jq -c --arg id "$id" '.previous_response_id = $id' <<<"$turn")
request 400 bob responses --json "$next" | jq -e '.error.message | contains("not found")' >/dev/null
request 200 alice responses --json "$next" |
    jq -e --argjson first "$first" '.usage.input_tokens > $first.usage.input_tokens' >/dev/null
echo "PASS translated Responses, retrieval, continuation and subject isolation"

stream=$(request 200 alice responses --json "$(jq -c '.stream = true' <<<"$turn")")
sid=$(sed -n 's/^data: //p' <<<"$stream" |
    jq -ser 'map(select(.type == "response.completed")) | select(length == 1) | .[0].response.id')
request 200 alice "responses/$sid" | jq -e --arg id "$sid" '.id == $id' >/dev/null
echo "PASS streamed response stored and retrieved"

cid=$(request 200 alice conversations --json '{}' | jq -er '.id')
for input in first second; do
    body=$(jq -c --arg cid "$cid" --arg input "$input" '.conversation = $cid | .input = $input' <<<"$turn")
    request 200 alice responses --json "$body" | jq -e '.status == "completed"' >/dev/null
done
request 200 alice "conversations/$cid/items" | jq -e '(.data | length) == 4' >/dev/null
request 404 bob "conversations/$cid/items" >/dev/null
request 404 bob "responses/$id" -X DELETE >/dev/null
request 200 alice "responses/$id" -X DELETE >/dev/null
request 404 alice "responses/$id" >/dev/null
echo "PASS two-turn conversation, item isolation and owner-only deletion"
