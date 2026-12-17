#!/usr/bin/env bash
# Tests the responses Proxy. Requires:
#   kubectl -n responses-poc port-forward svc/responses 18084:8080
# shellcheck disable=SC2016 # $names in single quotes are jq variables
set -euo pipefail
base=http://127.0.0.1:18084/v1

# request STATUS PATH [CURL_ARGS...]: call PATH, require STATUS, print the body.
request() {
    local expected=$1 path=$2 result
    shift 2
    result=$(curl -sS --max-time 60 -w $'\n%{http_code}' "$base/$path" "$@")
    if [[ ${result##*$'\n'} != "$expected" ]]; then
        echo "$path: expected $expected, got $result" >&2
        exit 1
    fi
    printf '%s\n' "${result%$'\n'*}"
}

# check FILTER [JQ_ARGS...]: fail unless the JSON on stdin matches FILTER.
check() {
    jq -e "$@" >/dev/null
}

# turn [FILTER] [JQ_ARGS...]: print a Responses request body, edited by FILTER.
turn() {
    local filter=${1:-.}
    shift $(($# > 0))
    jq -nc "{model: \"test-model\", input: \"Hello\"} | $filter" "$@"
}

# streamed_id: print the response id from the SSE stream on stdin.
streamed_id() {
    sed -n 's/^data: //p' |
        jq -ser 'map(select(.type == "response.completed")) | select(length == 1) | .[0].response.id'
}

first=$(request 200 responses --json "$(turn)")
id=$(jq -er 'select(.object == "response" and .status == "completed") | .id' <<<"$first")
request 200 "responses/$id" | check '.id == $id' --arg id "$id"
request 200 "responses/$id/input_items" | check '(.data | length) > 0'
# The continuation includes the first turn, so it uses more input tokens
request 200 responses --json "$(turn '.previous_response_id = $id' --arg id "$id")" |
    check '.usage.input_tokens > $first.usage.input_tokens' --argjson first "$first"
echo "PASS stored Responses, retrieval and continuation"

sid=$(request 200 responses --json "$(turn '.stream = true')" | streamed_id)
request 200 "responses/$sid" | check '.id == $id' --arg id "$sid"
echo "PASS streamed response stored and retrieved"

cid=$(request 200 conversations --json '{}' | jq -er '.id')
for input in first second; do
    body=$(turn '.conversation = $cid | .input = $input' --arg cid "$cid" --arg input "$input")
    request 200 responses --json "$body" | check '.status == "completed"'
done
# Two turns: each adds a user message and an assistant message
request 200 "conversations/$cid/items" | check '(.data | length) == 4'
echo "PASS two-turn conversation"

mcp=$(turn '.input = "Weather in Paris?" |
    .tools = [{type: "mcp", server_label: "poc", connector_id: "poc-mcp", require_approval: "never"}]')
request 200 responses --json "$mcp" |
    check '[.output[].type] | contains(["mcp_list_tools", "mcp_call", "message"])'
sid=$(request 200 responses --json "$(jq -c '.stream = true' <<<"$mcp")" | streamed_id)
request 200 "responses/$sid" | check '[.output[].type] | contains(["mcp_call", "message"])'
echo "PASS MCP loop, buffered and streamed"

search=$(turn '.input = "Search for praxis proxy" | .tools = [{type: "web_search"}]')
request 200 responses --json "$search" | check '[.output[].type] == ["web_search_call", "message"]'
echo "PASS web search loop"

compact=$(jq -nc '{model: "test-model", previous_response_id: $id}' --arg id "$id")
request 200 responses/compact --json "$compact" | check '.object == "response.compaction"'
echo "PASS compaction"

request 200 "responses/$id" -X DELETE | check '.deleted'
request 404 "responses/$id" >/dev/null
echo "PASS deletion"
