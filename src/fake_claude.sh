#!/bin/sh
# Stands in for Claude Code in the tests. What it is told goes to `heard`.
if [ "$1" = auth ]; then echo '{"loggedIn": true}'; exit; fi
echo "start $*" >> heard

begin() { echo '{"type":"stream_event","event":{"type":"message_start","message":{"usage":{"input_tokens":2,"cache_read_input_tokens":98}}}}'; }
says() { begin; echo '{"type":"stream_event","event":{"type":"content_block_delta","delta":{"type":"text_delta","text":"'"$1"'"}}}'; }
thinks() { begin; echo '{"type":"stream_event","event":{"type":"content_block_delta","delta":{"type":"thinking_delta","thinking":"'"$1"'"}}}'; }
calls() { echo '{"type":"assistant","message":{"content":[{"type":"tool_use","id":"'"$1"'","name":"'"$2"'","input":'"$3"'}]}}'; }
asks() { echo '{"type":"control_request","request_id":"r-'"$1"'","request":{"subtype":"can_use_tool","tool_name":"'"$2"'","input":'"$3"',"tool_use_id":"'"$1"'"}}'; }
gives() { echo '{"type":"user","message":{"content":[{"type":"tool_result","tool_use_id":"'"$1"'","content":"'"$2"'","is_error":false}]}}'; }
ends() { echo '{"type":"result","subtype":"success","is_error":false,"result":"","modelUsage":{"m":{"contextWindow":1000}}}'; }

while IFS= read -r line; do
    printf '%s\n' "$line" >> heard
    case $line in
        *control_request*) continue ;;
        *control_response*'"deny"'*'"interrupt":true'*) echo '{"type":"result","subtype":"error_during_execution","is_error":true}'; continue ;;
        *control_response*'"deny"'*) says 'Not now.'; ends; continue ;;
        *control_response*'"r-two-1"'*) continue ;;
        *control_response*'"r-two-2"'*) gives two-1 one; gives two-2 two; says 'Both done.'; ends; continue ;;
        *control_response*) gives c1 hi; says 'Done.'; ends; continue ;;
    esac
    echo '{"type":"system","subtype":"init","session_id":"s-1"}'
    # After what was said before, if it is told that too.
    case ${line##*Now I say} in
        *'do run'*) thinks 'I should run it.'; calls c1 Bash '{"command":"echo hi","description":"x"}'; asks c1 Bash '{"command":"echo hi","description":"x"}' ;;
        *'do edit'*) calls c1 Edit '{"file_path":"'"$PWD"'/a.txt","old_string":"one","new_string":"1"}'; asks c1 Edit '{"file_path":"'"$PWD"'/a.txt","old_string":"one","new_string":"1"}' ;;
        *'do two'*) calls two-1 Bash '{"command":"echo one"}'; calls two-2 Bash '{"command":"echo two"}'; asks two-1 Bash '{"command":"echo one"}'; asks two-2 Bash '{"command":"echo two"}' ;;
        *'do plan'*) calls c1 ExitPlanMode '{"plan":"First this."}'; asks c1 ExitPlanMode '{"plan":"First this."}' ;;
        *'do hang'*) says 'Wait'; read -r _ ;;
        *'do die'*) echo 'out of luck' >&2; exit 1 ;;
        *'do lose'*) echo '{"type":"result","subtype":"error_during_execution","is_error":true,"errors":["No conversation found"]}'; exit 1 ;;
        *) says 'It is **fine**.'; ends ;;
    esac
done
