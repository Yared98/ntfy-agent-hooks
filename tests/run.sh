#!/bin/sh
set -u

SCRIPT_DIR=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
REPO_ROOT=$(CDPATH= cd -- "${SCRIPT_DIR}/.." && pwd)
HOOK_SCRIPT="${REPO_ROOT}/ntfy-hook.sh"
FIXTURES_DIR="${SCRIPT_DIR}/fixtures"

TEST_TEMP=$(mktemp -d 2>/dev/null || mktemp -d -t ntfy-test-sh)
trap 'rm -rf "$TEST_TEMP"' EXIT

export TMPDIR="$TEST_TEMP"
export TMP="$TEST_TEMP"
export TEMP="$TEST_TEMP"
unset NTFY_AGENT_SERVER NTFY_AGENT_TOPIC NTFY_AGENT_TOKEN NTFY_AGENT_IDLE NTFY_AGENT_INCLUDE_TITLE 2>/dev/null || true

DRYRUN_FILE="${TEST_TEMP}/dryrun.jsonl"
CFG_DEFAULT="${TEST_TEMP}/config-default.json"
CFG_NO_TOPIC="${TEST_TEMP}/config-no-topic.json"
CFG_IDLE_ZERO="${TEST_TEMP}/config-idle-zero.json"
CFG_TOKEN_FILE="${TEST_TEMP}/config-token-file.json"
CFG_AGENTS_FILTER="${TEST_TEMP}/config-agents-filter.json"
TOKEN_SECRET_FILE="${TEST_TEMP}/secret.token"

printf '{"server":"https://ntfy.sh","topic":"my-agents","idle_seconds":120}\n' > "$CFG_DEFAULT"
printf '{"server":"https://ntfy.sh"}\n' > "$CFG_NO_TOPIC"
printf '{"server":"https://ntfy.sh","topic":"my-agents","idle_seconds":0}\n' > "$CFG_IDLE_ZERO"
printf '  tk_example  \n' > "$TOKEN_SECRET_FILE"
printf '{"server":"https://ntfy.sh","topic":"my-agents","token":"file:%s","idle_seconds":120}\n' "$TOKEN_SECRET_FILE" > "$CFG_TOKEN_FILE"
printf '{"server":"https://ntfy.sh","topic":"my-agents","idle_seconds":120,"agents":["claude"]}\n' > "$CFG_AGENTS_FILTER"

export NTFY_AGENT_DRYRUN="$DRYRUN_FILE"
export NTFY_AGENT_CONFIG="$CFG_DEFAULT"
export NTFY_AGENT_IDLE_SECONDS="200"

# Pick working JSON tool for assertions
ASSERT_TOOL=""
if command -v jq >/dev/null 2>&1 && printf '{}' | jq -e . >/dev/null 2>&1; then
    ASSERT_TOOL="jq"
else
    for py in python3 python; do
        if command -v "$py" >/dev/null 2>&1 && "$py" -c 'import json' </dev/null >/dev/null 2>&1; then
            ASSERT_TOOL="$py"
            break
        fi
    done
fi

if [ -z "$ASSERT_TOOL" ]; then
    echo "FAIL: no working jq, python3, or python for test assertions"
    exit 1
fi

PASSED=0
FAILED=0

assert_last_line() {
    line="$1"
    exp_title="$2"
    exp_prio="$3"
    exp_tags="$4"
    exp_body="$5"
    exp_auth="$6"

    if [ "$ASSERT_TOOL" = "jq" ]; then
        printf '%s' "$line" | jq -e \
            --arg title "$exp_title" \
            --argjson prio "$exp_prio" \
            --arg tags "$exp_tags" \
            --arg body "$exp_body" \
            --argjson auth "$exp_auth" \
            '.url == "https://ntfy.sh/my-agents" and .title == $title and .priority == $prio and .tags == $tags and .body == $body and .auth == $auth' >/dev/null 2>&1
    else
        printf '%s' "$line" | "$ASSERT_TOOL" -c '
import json, sys
d = json.load(sys.stdin)
ok = (
    d.get("url") == "https://ntfy.sh/my-agents"
    and d.get("title") == sys.argv[1]
    and d.get("priority") == int(sys.argv[2])
    and d.get("tags") == sys.argv[3]
    and d.get("body") == sys.argv[4]
    and d.get("auth") is (sys.argv[5] == "true")
)
sys.exit(0 if ok else 1)
' "$exp_title" "$exp_prio" "$exp_tags" "$exp_body" "$exp_auth"
    fi
}

run_test() {
    name="$1"
    agent="$2"
    fixture="$3"
    expect_send="$4"
    exp_title="${5:-}"
    exp_prio="${6:-0}"
    exp_tags="${7:-}"
    exp_body="${8:-}"
    exp_auth="${9:-false}"
    if [ $# -ge 9 ]; then shift 9; else shift $#; fi

    before=0
    if [ -f "$DRYRUN_FILE" ]; then
        before=$(wc -l < "$DRYRUN_FILE" | tr -d ' ')
    fi

    stdout_file="${TEST_TEMP}/stdout.tmp"
    if [ -n "$fixture" ]; then
        sh "$HOOK_SCRIPT" "$agent" "$@" < "$fixture" > "$stdout_file"
    else
        sh "$HOOK_SCRIPT" "$agent" "$@" < /dev/null > "$stdout_file"
    fi
    rc=$?

    if [ "$rc" -ne 0 ]; then
        echo "FAIL [$name]: exit code $rc (expected 0)"
        FAILED=$((FAILED + 1))
        return
    fi

    if [ -s "$stdout_file" ]; then
        echo "FAIL [$name]: stdout was not empty: $(cat "$stdout_file")"
        FAILED=$((FAILED + 1))
        return
    fi

    after=0
    if [ -f "$DRYRUN_FILE" ]; then
        after=$(wc -l < "$DRYRUN_FILE" | tr -d ' ')
    fi

    if [ "$expect_send" = "0" ]; then
        if [ "$after" -ne "$before" ]; then
            echo "FAIL [$name]: expected skip, got new line: $(tail -n 1 "$DRYRUN_FILE")"
            FAILED=$((FAILED + 1))
            return
        fi
        PASSED=$((PASSED + 1))
        return
    fi

    diff=$((after - before))
    if [ "$diff" -ne 1 ]; then
        echo "FAIL [$name]: expected 1 new dryrun line, got $diff"
        FAILED=$((FAILED + 1))
        return
    fi

    last_line=$(tail -n 1 "$DRYRUN_FILE")
    if ! assert_last_line "$last_line" "$exp_title" "$exp_prio" "$exp_tags" "$exp_body" "$exp_auth"; then
        echo "FAIL [$name]: unexpected dryrun entry: $last_line"
        FAILED=$((FAILED + 1))
        return
    fi

    PASSED=$((PASSED + 1))
}

# Mapping rows
run_test "claude Stop" "claude" "${FIXTURES_DIR}/claude-stop.json" 1 "Claude Code: Done" 3 "white_check_mark" "demo-claude" "false"
run_test "claude Notification permission_prompt" "claude" "${FIXTURES_DIR}/claude-notification-permission.json" 1 "Claude Code: Needs you" 4 "raising_hand" "demo-claude" "false"
run_test "claude Notification agent_needs_input" "claude" "${FIXTURES_DIR}/claude-notification-input.json" 1 "Claude Code: Needs you" 4 "raising_hand" "demo-claude" "false"
run_test "claude Notification elicitation_dialog" "claude" "${FIXTURES_DIR}/claude-notification-dialog.json" 1 "Claude Code: Needs you" 4 "raising_hand" "demo-claude" "false"
run_test "claude Notification idle_prompt skip" "claude" "${FIXTURES_DIR}/claude-notification-idle.json" 0
run_test "claude unknown event skip" "claude" "${FIXTURES_DIR}/claude-unknown.json" 0

run_test "cursor stop completed" "cursor" "${FIXTURES_DIR}/cursor-stop-completed.json" 1 "Cursor: Done" 3 "white_check_mark" "demo-cursor" "false"
run_test "cursor stop error" "cursor" "${FIXTURES_DIR}/cursor-stop-error.json" 1 "Cursor: Error" 4 "x" "win-cursor" "false"
run_test "cursor stop aborted skip" "cursor" "${FIXTURES_DIR}/cursor-stop-aborted.json" 0

run_test "grok Stop" "grok" "${FIXTURES_DIR}/grok-stop.json" 1 "Grok Build: Done" 3 "white_check_mark" "demo-grok" "false"
run_test "grok StopFailure" "grok" "${FIXTURES_DIR}/grok-stop-failure.json" 1 "Grok Build: Error" 4 "x" "win-grok" "false"
run_test "grok Notification" "grok" "${FIXTURES_DIR}/grok-notification.json" 1 "Grok Build: Needs you" 4 "raising_hand" "demo-grok" "false"

run_test "agy Stop done" "agy" "${FIXTURES_DIR}/agy-stop-done.json" 1 "Antigravity: Done" 3 "white_check_mark" "win-agy" "false"
run_test "agy Stop ERROR" "agy" "${FIXTURES_DIR}/agy-stop-error.json" 1 "Antigravity: Error" 4 "x" "demo-agy" "false"
run_test "agy Stop MAX_INVOCATIONS" "agy" "${FIXTURES_DIR}/agy-stop-max-invocations.json" 1 "Antigravity: Error" 4 "x" "demo-agy-max" "false"
run_test "agy Stop MAX_FORCED_INVOCATIONS" "agy" "${FIXTURES_DIR}/agy-stop-max-forced.json" 1 "Antigravity: Error" 4 "x" "demo-agy-forced" "false"
run_test "agy Stop MAX_TOKEN_BUDGET_EXCEEDED" "agy" "${FIXTURES_DIR}/agy-stop-token-budget.json" 1 "Antigravity: Error" 4 "x" "demo-agy-budget" "false"

run_test "gemini AfterAgent" "gemini" "${FIXTURES_DIR}/gemini-after-agent.json" 1 "Gemini CLI: Done" 3 "white_check_mark" "demo-gemini" "false"
run_test "gemini Notification" "gemini" "${FIXTURES_DIR}/gemini-notification.json" 1 "Gemini CLI: Needs you" 4 "raising_hand" "demo-gemini" "false"

run_test "codex Stop" "codex" "${FIXTURES_DIR}/codex-stop.json" 1 "Codex: Done" 3 "white_check_mark" "demo-codex" "false"
run_test "codex PermissionRequest" "codex" "${FIXTURES_DIR}/codex-permission.json" 1 "Codex: Needs you" 4 "raising_hand" "demo-codex" "false"

# Unknown agent
run_test "unknown agent skip" "unknown-bot" "${FIXTURES_DIR}/claude-stop.json" 0

# NTFY_AGENT_SKIP opt-out
export NTFY_AGENT_SKIP=1
run_test "NTFY_AGENT_SKIP=1 skip" "claude" "${FIXTURES_DIR}/claude-stop.json" 0
unset NTFY_AGENT_SKIP

# Missing topic
export NTFY_AGENT_CONFIG="$CFG_NO_TOPIC"
run_test "missing topic skip" "claude" "${FIXTURES_DIR}/claude-stop.json" 0
export NTFY_AGENT_CONFIG="$CFG_DEFAULT"

# Idle gate
export NTFY_AGENT_IDLE_SECONDS="10"
run_test "idle below threshold skip" "claude" "" 0 "" 0 "" "" "false" --kind done --text "idle-test"
export NTFY_AGENT_CONFIG="$CFG_IDLE_ZERO"
run_test "idle_seconds 0 sends" "claude" "" 1 "Claude Code: Done" 3 "white_check_mark" "idle-zero" "false" --kind done --text "idle-zero"
export NTFY_AGENT_CONFIG="$CFG_DEFAULT"
export NTFY_AGENT_IDLE_SECONDS="200"

# De-dup
run_test "dedup initial event sent" "agy" "${FIXTURES_DIR}/dedup-done.json" 1 "Antigravity: Done" 3 "white_check_mark" "demo-dedup" "false"
run_test "dedup identical event skip" "agy" "${FIXTURES_DIR}/dedup-done.json" 0
run_test "dedup different kind sent" "agy" "${FIXTURES_DIR}/dedup-error.json" 1 "Antigravity: Error" 4 "x" "demo-dedup" "false"

# Manual mode with and without text, plus 200-char truncation
run_test "manual with text" "gemini" "" 1 "Gemini CLI: Needs you" 4 "raising_hand" "hello world" "false" --kind attention --text "hello world"
run_test "manual without text" "gemini" "" 1 "Gemini CLI: Error" 4 "x" "(no project)" "false" --kind error
LONG_TEXT=$(awk 'BEGIN { for (i=0; i<250; i++) printf "a" }')
EXP_200=$(awk 'BEGIN { for (i=0; i<200; i++) printf "a" }')
run_test "manual text truncation 200" "agy" "" 1 "Antigravity: Done" 3 "white_check_mark" "$EXP_200" "false" --kind done --text "$LONG_TEXT"

# token: "file:..."
export NTFY_AGENT_CONFIG="$CFG_TOKEN_FILE"
run_test "token file reference" "cursor" "" 1 "Cursor: Done" 3 "white_check_mark" "with-auth" "true" --kind done --text "with-auth"
export NTFY_AGENT_CONFIG="$CFG_DEFAULT"

# agents filter
export NTFY_AGENT_CONFIG="$CFG_AGENTS_FILTER"
run_test "agents filter skip" "cursor" "" 0 "" 0 "" "" "false" --kind done --text "filtered"
run_test "agents filter allow" "claude" "" 1 "Claude Code: Done" 3 "white_check_mark" "allowed" "false" --kind done --text "allowed"

# include_title: conversation title appended to the body (opt-in)
CFG_TITLE="${TEST_TEMP}/config-title.json"
printf '{"server":"https://ntfy.sh","topic":"my-agents","idle_seconds":120,"include_title":true}\n' > "$CFG_TITLE"
TRANSCRIPT="${FIXTURES_DIR}/claude-transcript.jsonl"
mk_claude_payload() {
    printf '{"hook_event_name":"Stop","cwd":"/home/user/demo-claude","session_id":"%s","transcript_path":"%s"}\n' "$2" "$3" > "$1"
}
P_T="${TEST_TEMP}/payload-title.json"
export NTFY_AGENT_CONFIG="$CFG_TITLE"
mk_claude_payload "$P_T" "title-1" "$TRANSCRIPT"
run_test "title from transcript" "claude" "$P_T" 1 "Claude Code: Done" 3 "white_check_mark" "demo-claude · Ação no ntfy" "false"
mk_claude_payload "$P_T" "title-2" "${TEST_TEMP}/missing.jsonl"
run_test "title missing transcript" "claude" "$P_T" 1 "Claude Code: Done" 3 "white_check_mark" "demo-claude" "false"
LONG_TITLE="Fix   login $(awk 'BEGIN { for (i=0; i<100; i++) printf "b" }')"
EXP_TITLE="demo-cursor · Fix login $(awk 'BEGIN { for (i=0; i<70; i++) printf "b" }')"
printf '{"hook_event_name":"stop","status":"completed","workspace_roots":["/home/user/demo-cursor"],"conversation_id":"title-3","conversation_title":"%s"}\n' "$LONG_TITLE" > "$P_T"
run_test "title from payload truncated 80" "cursor" "$P_T" 1 "Cursor: Done" 3 "white_check_mark" "$EXP_TITLE" "false"
export NTFY_AGENT_INCLUDE_TITLE=0
mk_claude_payload "$P_T" "title-4" "$TRANSCRIPT"
run_test "title env 0 overrides config" "claude" "$P_T" 1 "Claude Code: Done" 3 "white_check_mark" "demo-claude" "false"
unset NTFY_AGENT_INCLUDE_TITLE
export NTFY_AGENT_CONFIG="$CFG_DEFAULT"
mk_claude_payload "$P_T" "title-5" "$TRANSCRIPT"
run_test "title off by default" "claude" "$P_T" 1 "Claude Code: Done" 3 "white_check_mark" "demo-claude" "false"
export NTFY_AGENT_INCLUDE_TITLE=1
mk_claude_payload "$P_T" "title-6" "$TRANSCRIPT"
run_test "title env 1 enables" "claude" "$P_T" 1 "Claude Code: Done" 3 "white_check_mark" "demo-claude · Ação no ntfy" "false"
run_test "title not used in manual mode" "claude" "" 1 "Claude Code: Done" 3 "white_check_mark" "manual-text" "false" --kind done --text "manual-text"
unset NTFY_AGENT_INCLUDE_TITLE

echo "POSIX sh tests: ${PASSED} passed, ${FAILED} failed"
if [ "$FAILED" -gt 0 ]; then
    exit 1
fi
exit 0
