#!/usr/bin/env bash
# Tests the tenant Proxy. Requires:
#   kubectl -n responses-poc port-forward svc/tenant 18085:8080
# shellcheck disable=SC2016 # $names in single quotes are jq variables
set -euo pipefail
base=http://127.0.0.1:18085/v1

# request STATUS SUBJECT PATH [CURL_ARGS...]: call PATH as SUBJECT, require STATUS, print the body.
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

# check FILTER [JQ_ARGS...]: fail unless the JSON on stdin matches FILTER.
check() {
    jq -e "$@" >/dev/null
}

# turn [FILTER] [JQ_ARGS...]: print a stored Responses request body, edited by FILTER.
turn() {
    local filter=${1:-.}
    shift $(($# > 0))
    jq -nc "{model: \"test-model\", input: \"Hello\", store: true} | $filter" "$@"
}

# streamed_id: print the response id from the SSE stream on stdin.
streamed_id() {
    sed -n 's/^data: //p' |
        jq -ser 'map(select(.type == "response.completed")) | select(length == 1) | .[0].response.id'
}

request 200 alice chat/completions --json \
    '{"model":"test-model","messages":[{"role":"user","content":"Hello"}],"max_tokens":8}' |
    check '.object == "chat.completion" and (.choices | length > 0)'
echo "PASS direct Chat Completions"

request 401 "" responses --json "$(turn)" | check '.error.code == "missing_state_owner"'

first=$(request 200 alice responses --json "$(turn)")
id=$(jq -er 'select(.object == "response" and .status == "completed") | .id' <<<"$first")
request 200 alice "responses/$id" | check '.id == $id' --arg id "$id"
request 404 bob "responses/$id" >/dev/null

next=$(turn '.previous_response_id = $id' --arg id "$id")
request 400 bob responses --json "$next" | check '.error.message | contains("not found")'
# The continuation includes the first turn, so it uses more input tokens
request 200 alice responses --json "$next" |
    check '.usage.input_tokens > $first.usage.input_tokens' --argjson first "$first"
echo "PASS translated Responses, retrieval, continuation and subject isolation"

sid=$(request 200 alice responses --json "$(turn '.stream = true')" | streamed_id)
request 200 alice "responses/$sid" | check '.id == $id' --arg id "$sid"
echo "PASS streamed response stored and retrieved"

cid=$(request 200 alice conversations --json '{}' | jq -er '.id')
for input in first second; do
    body=$(turn '.conversation = $cid | .input = $input' --arg cid "$cid" --arg input "$input")
    request 200 alice responses --json "$body" | check '.status == "completed"'
done
# Two turns: each adds a user message and an assistant message
request 200 alice "conversations/$cid/items" | check '(.data | length) == 4'
request 404 bob "conversations/$cid/items" >/dev/null

request 404 bob "responses/$id" -X DELETE >/dev/null
request 200 alice "responses/$id" -X DELETE >/dev/null
request 404 alice "responses/$id" >/dev/null
echo "PASS two-turn conversation, item isolation and owner-only deletion"
