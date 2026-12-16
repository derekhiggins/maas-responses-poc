#!/usr/bin/env bash
# Run with kubectl -n responses-poc port-forward svc/responses 18084:8080
set -euo pipefail
base=http://127.0.0.1:18084/v1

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

turn='{"model":"test-model","input":"Hello","max_output_tokens":8}'
first=$(request 200 responses --json "$turn")
id=$(jq -er 'select(.object == "response" and .status == "completed") | .id' <<<"$first")
request 200 "responses/$id" | jq -e --arg id "$id" '.id == $id' >/dev/null
request 200 "responses/$id/input_items" | jq -e '(.data | length) > 0' >/dev/null
next=$(jq -c --arg id "$id" '.previous_response_id = $id' <<<"$turn")
request 200 responses --json "$next" |
    jq -e --argjson first "$first" '.usage.input_tokens > $first.usage.input_tokens' >/dev/null
echo "PASS stored Responses, retrieval and continuation"

stream=$(request 200 responses --json "$(jq -c '.stream = true' <<<"$turn")")
sid=$(sed -n 's/^data: //p' <<<"$stream" |
    jq -ser 'map(select(.type == "response.completed")) | select(length == 1) | .[0].response.id')
request 200 "responses/$sid" | jq -e --arg id "$sid" '.id == $id' >/dev/null
echo "PASS streamed response stored and retrieved"

cid=$(request 200 conversations --json '{}' | jq -er '.id')
for input in first second; do
    body=$(jq -c --arg cid "$cid" --arg input "$input" '.conversation = $cid | .input = $input' <<<"$turn")
    request 200 responses --json "$body" | jq -e '.status == "completed"' >/dev/null
done
request 200 "conversations/$cid/items" | jq -e '(.data | length) == 4' >/dev/null
echo "PASS two-turn conversation"

mcp=$(jq -c '.input = "Weather in Paris?" |
    .tools = [{"type":"mcp","server_label":"poc","connector_id":"poc-mcp","require_approval":"never"}]' <<<"$turn")
request 200 responses --json "$mcp" |
    jq -e '[.output[].type] | contains(["mcp_list_tools","mcp_call","message"])' >/dev/null
stream=$(request 200 responses --json "$(jq -c '.stream = true' <<<"$mcp")")
sid=$(sed -n 's/^data: //p' <<<"$stream" |
    jq -ser 'map(select(.type == "response.completed")) | select(length == 1) | .[0].response.id')
request 200 "responses/$sid" | jq -e '[.output[].type] | contains(["mcp_call","message"])' >/dev/null
echo "PASS MCP loop, buffered and streamed"

search=$(jq -c '.input = "Search for praxis proxy" | .tools = [{"type":"web_search"}]' <<<"$turn")
request 200 responses --json "$search" |
    jq -e '[.output[].type] == ["web_search_call","message"]' >/dev/null
echo "PASS web search loop"

request 200 responses/compact --json "{\"model\":\"test-model\",\"previous_response_id\":\"$id\"}" |
    jq -e '.object == "response.compaction"' >/dev/null
echo "PASS compaction"

request 200 "responses/$id" -X DELETE | jq -e '.deleted' >/dev/null
request 404 "responses/$id" >/dev/null
echo "PASS deletion"
