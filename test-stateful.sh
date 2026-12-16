#!/bin/sh
# Stateful Responses and Conversations checks; runs in-cluster: kubectl -n responses-poc run t --rm -i --restart=Never --image=curlimages/curl --command -- sh -s < test-stateful.sh
B=http://responses:8080
j() { curl -s -H 'content-type: application/json' "$@"; echo; }
field() { sed -n "s/.*\"$1\":\"\([^\"]*\)\".*/\1/p" | head -1; }

echo '== create (store default true)'
R1=$(j $B/v1/responses -d '{"model":"test-model","input":"My name is Derek.","max_output_tokens":8}')
echo "$R1"
ID1=$(echo "$R1" | sed -n 's/^{"id":"\([^"]*\)".*/\1/p')
echo '== get'
j $B/v1/responses/$ID1
echo '== input_items'
j $B/v1/responses/$ID1/input_items
echo '== previous_response_id'
j $B/v1/responses -d "{\"model\":\"test-model\",\"input\":\"What is my name?\",\"previous_response_id\":\"$ID1\",\"max_output_tokens\":8}"
echo '== streaming, stored'
S=$(curl -sN -H 'content-type: application/json' $B/v1/responses -d '{"model":"test-model","input":"stream me","stream":true,"max_output_tokens":3}')
SID=$(echo "$S" | grep -o '"id":"resp_[^"]*"' | head -1 | cut -d'"' -f4)
echo "stream id $SID"
j $B/v1/responses/$SID
echo '== conversation'
C=$(j $B/v1/conversations -d '{"metadata":{"poc":"phase3"}}')
echo "$C"
CID=$(echo "$C" | field id)
j $B/v1/responses -d "{\"model\":\"test-model\",\"input\":\"first turn\",\"conversation\":\"$CID\",\"max_output_tokens\":5}"
j $B/v1/responses -d "{\"model\":\"test-model\",\"input\":\"second turn\",\"conversation\":\"$CID\",\"max_output_tokens\":5}"
echo '== conversation items'
j $B/v1/conversations/$CID/items
echo '== delete'
j -X DELETE $B/v1/responses/$ID1
curl -s -o /dev/null -w 'get after delete: %{http_code}\n' $B/v1/responses/$ID1
echo "IDS stream=$SID conversation=$CID"
