#!/bin/sh
# Agentic loop and compaction checks; runs in-cluster: kubectl -n responses-poc run t --rm -i --restart=Never --image=curlimages/curl --command -- sh -s < test-agentic.sh
B=http://responses:8080
j() { curl -s -w ' HTTP %{http_code}' -H 'content-type: application/json' "$@"; echo; }

echo '== MCP loop'
j $B/v1/responses -d '{"model":"test-model","input":"Weather in Paris?","max_output_tokens":10,
  "tools":[{"type":"mcp","server_label":"poc","connector_id":"poc-mcp","require_approval":"never"}]}'
echo '== MCP loop, streaming (event types)'
curl -sN -H 'content-type: application/json' $B/v1/responses -d '{"model":"test-model","input":"Weather in Rome?","stream":true,"max_output_tokens":10,
  "tools":[{"type":"mcp","server_label":"poc","connector_id":"poc-mcp","require_approval":"never"}]}' | grep '^event:' | sort | uniq -c
echo '== web search loop'
j $B/v1/responses -d '{"model":"test-model","input":"Search for praxis proxy","max_output_tokens":10,"tools":[{"type":"web_search"}]}'
echo '== compact'
R=$(j $B/v1/responses -d '{"model":"test-model","input":"Remember the number 42.","max_output_tokens":10}')
ID=$(echo "$R" | sed -n 's/^{"id":"\([^"]*\)".*/\1/p')
j $B/v1/responses/compact -d "{\"model\":\"test-model\",\"previous_response_id\":\"$ID\"}"
